"""Portal entries stored as Azure NSG rules, one rule per employee, IP address and server.

Only rules named portal-* whose description names the owner are ever changed; hand-made rules are left alone.
"""

import asyncio
import hashlib
import ipaddress
import re
import time
from dataclasses import dataclass
from datetime import date

import httpx

SUBSCRIPTION = "b7e90e29-6cd5-4df4-bdbd-1bf574510709"
RESOURCE_GROUP = "QCIDevelopment"
SERVERS = {  # VM name -> public address; the VM's NSG is "<name>-nsg"
    "NewDevelopApp": "40.90.204.30",
    "NewDevelopSQL": "20.83.212.10",
    "NewDevelop2SQL": "20.163.10.113",
    "qcihotfixapp": "20.120.171.223",
    "qcihotfixsql": "20.9.134.217",
}
SERVICES = {"SQL": (1433,), "RDP": (3389,), "SSH": (22,), "HTTP": (80, 443)}

ARM = "https://management.azure.com"
API_VERSION = "2024-05-01"
IMDS_TOKEN = "http://169.254.169.254/metadata/identity/oauth2/token"
PRIORITIES = range(2000, 4000)  # hand-made rules sit below 2000
RULE_NAME = re.compile(r"portal-[a-z0-9-]+")
DESCRIPTION = re.compile(r"portal v1 \| (\S+) \| (\d{4}-\d\d-\d\d)")
ATTEMPTS = 6
MAX_ADDRESSES = 10  # per employee and server, so one person cannot use up an NSG's 1000 rules


class FirewallError(Exception):
    """Azure refused or did not finish a request."""

    def __init__(self, message: str, code: str = ""):
        super().__init__(message)
        self.code = code


@dataclass(frozen=True)
class Entry:
    server: str
    rule: str
    email: str
    ip: str
    services: tuple[str, ...]
    added: str


def parse_ip(text: str) -> str:
    """A single public IPv4 address; ranges, tags, private and special addresses raise ValueError."""
    ip = ipaddress.IPv4Address(text.strip())
    if not ip.is_global or ip.is_multicast or ip.is_reserved:
        raise ValueError(f"{ip} is not a public address")
    return str(ip)


def rule_name(email: str, ip: str) -> str:
    user = re.sub(r"[^a-z0-9]+", "-", email.split("@")[0].lower()).strip("-")[:40]
    return f"portal-{user}-{hashlib.sha256(f'{email}|{ip}'.encode()).hexdigest()[:12]}"


def to_entry(server: str, rule: dict) -> Entry | None:
    """The portal entry behind an NSG rule, or None for a rule the portal did not create."""
    p = rule["properties"]
    m = DESCRIPTION.fullmatch(p.get("description") or "")
    if not m or not RULE_NAME.fullmatch(rule["name"]):
        return None
    ports = set(p.get("destinationPortRanges") or [p.get("destinationPortRange")])
    services = tuple(s for s, needed in SERVICES.items() if {str(n) for n in needed} <= ports)
    return Entry(server, rule["name"], m[1], p.get("sourceAddressPrefix") or "", services, m[2])


class Firewall:
    def __init__(self, http: httpx.AsyncClient, poll_seconds: float = 1):
        self.http = http
        self.poll_seconds = poll_seconds
        self.locks = {s: asyncio.Lock() for s in SERVERS}
        self.token, self.token_expires = "", 0.0

    async def entries(self, email: str) -> list[Entry]:
        found = await asyncio.gather(*(self._rules(s) for s in SERVERS))
        return [e for server, rules in zip(SERVERS, found) for r in rules
                if (e := to_entry(server, r)) and e.email == email]

    async def add(self, email: str, server: str, ip: str, services: set[str]) -> None:
        if server not in SERVERS or not services or not services <= set(SERVICES):
            raise ValueError("Unknown server or service")
        ip, name = parse_ip(ip), rule_name(email, ip)
        async with self.locks[server]:
            for attempt in range(ATTEMPTS):
                rules = await self._rules(server)
                mine = next((r for r in rules if r["name"] == name), None)
                entry = mine and to_entry(server, mine)
                if mine and (not entry or entry.email != email):
                    raise FirewallError(f"Rule {name} was changed by hand")
                owned = sum(1 for r in rules if (e := to_entry(server, r)) and e.email == email)
                if not mine and owned >= MAX_ADDRESSES:
                    raise FirewallError(f"You already have {MAX_ADDRESSES} IP addresses here; remove one first")
                wanted = services | set(entry.services if entry else ())
                used = {r["properties"]["priority"] for r in rules}
                priority = mine["properties"]["priority"] if mine else next((p for p in PRIORITIES if p not in used), None)
                if priority is None:
                    raise FirewallError("No free rule priority left")
                body = {"properties": {
                    "description": f"portal v1 | {email} | {date.today().isoformat()}",
                    "protocol": "Tcp", "access": "Allow", "direction": "Inbound", "priority": priority,
                    "sourceAddressPrefix": ip, "sourcePortRange": "*", "destinationAddressPrefix": "*",
                    "destinationPortRanges": [str(p) for p in sorted(n for s in wanted for n in SERVICES[s])]}}
                try:
                    await self._call("PUT", server, name, json=body)
                    break
                except FirewallError as e:  # someone took the priority since we read the rules
                    if e.code != "SecurityRuleConflict" or attempt == ATTEMPTS - 1:
                        raise
            await self._wait(server, name, present=True)

    async def remove(self, email: str, server: str, rule: str) -> Entry | None:
        """Delete the caller's own entry; None if it is already gone."""
        if server not in SERVERS or not RULE_NAME.fullmatch(rule):
            raise ValueError("Not a portal entry")
        async with self.locks[server]:
            found = await self._call("GET", server, rule)
            if found is None:
                return None
            entry = to_entry(server, found)
            if not entry or entry.email != email:
                raise ValueError("Not your entry")
            await self._call("DELETE", server, rule)
            await self._wait(server, rule, present=False)
            return entry

    async def _rules(self, server: str) -> list[dict]:
        nsg = await self._call("GET", server)
        if nsg is None:
            raise FirewallError(f"{server}-nsg not found")
        return nsg["properties"]["securityRules"]

    async def _wait(self, server: str, rule: str, present: bool) -> None:
        for _ in range(60):
            found = await self._call("GET", server, rule)
            state = found and found["properties"].get("provisioningState")
            if state == "Failed":
                raise FirewallError("Azure could not apply the change")
            if (state == "Succeeded") if present else (found is None):
                return
            await asyncio.sleep(self.poll_seconds)
        raise FirewallError("Azure is still applying the change; check again in a minute")

    async def _call(self, method: str, server: str, rule: str = "", **kw) -> dict | None:
        """One ARM request, retried while Azure is busy. None for 404."""
        url = (f"{ARM}/subscriptions/{SUBSCRIPTION}/resourceGroups/{RESOURCE_GROUP}/providers/Microsoft.Network"
               f"/networkSecurityGroups/{server}-nsg" + (f"/securityRules/{rule}" if rule else ""))
        for attempt in range(ATTEMPTS):
            try:
                resp = await self.http.request(method, url, params={"api-version": API_VERSION},
                                               headers={"Authorization": f"Bearer {await self._token()}"}, **kw)
            except httpx.HTTPError as e:
                raise FirewallError(f"Azure is unreachable ({type(e).__name__})") from e
            if resp.status_code not in (409, 429, 500, 502, 503, 504) or attempt == ATTEMPTS - 1:
                break
            after = resp.headers.get("Retry-After", "")
            await asyncio.sleep(min(int(after) if after.isdigit() else 2 ** attempt, 10))
        if resp.status_code == 404:
            return None
        if resp.is_error:
            try:
                code = resp.json()["error"]["code"]
            except (ValueError, KeyError, TypeError):
                code = str(resp.status_code)
            raise FirewallError(f"Azure refused the change ({code})", code)
        return resp.json() if resp.content else {}

    async def _token(self) -> str:
        if time.time() > self.token_expires - 300:
            resp = await self.http.get(IMDS_TOKEN, headers={"Metadata": "true"},
                                       params={"api-version": "2018-02-01", "resource": ARM + "/"})
            resp.raise_for_status()
            data = resp.json()
            self.token, self.token_expires = data["access_token"], float(data["expires_on"])
        return self.token
