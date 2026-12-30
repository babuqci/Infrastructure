import asyncio
import json

import httpx
import pytest

from qci_access.firewall import SERVERS, Firewall, FirewallError, parse_ip

ME, OTHER = "ann.lee@quickcustomintelligence.com", "bob@quickcustomintelligence.com"
IP = "68.8.85.179"


class FakeArm:
    """In-memory NSGs behind the ARM REST paths the client uses."""

    def __init__(self):
        self.rules = {s: {} for s in SERVERS}
        self.fail = {}  # (method, server) -> list of (status, code) to answer first
        self.writes = []

    def seed(self, server, name, priority, **props):
        self.rules[server][name] = {"name": name, "properties": {
            "priority": priority, "direction": "Inbound", "access": "Allow", "provisioningState": "Succeeded", **props}}

    def __call__(self, request):
        if request.url.host == "169.254.169.254":
            assert request.headers["metadata"] == "true"
            return httpx.Response(200, json={"access_token": "tok", "expires_on": "99999999999"})
        assert request.headers["authorization"] == "Bearer tok"
        parts = request.url.path.split("/")
        server = parts[parts.index("networkSecurityGroups") + 1].removesuffix("-nsg")
        rules, name = self.rules[server], parts[-1]
        if queued := self.fail.get((request.method, server)):
            status, code = queued.pop(0)
            return httpx.Response(status, json={"error": {"code": code, "message": code}}, headers={"Retry-After": "0"})
        if "securityRules" not in parts:
            return httpx.Response(200, json={"properties": {"securityRules": list(rules.values())}})
        if request.method == "GET":
            return httpx.Response(200, json=rules[name]) if name in rules else httpx.Response(404, json={})
        self.writes.append((request.method, server, name))
        if request.method == "DELETE":
            rules.pop(name, None)
            return httpx.Response(202)
        body = json.loads(request.content)["properties"]
        rules[name] = {"name": name, "properties": {**body, "provisioningState": "Succeeded"}}
        return httpx.Response(201, json=rules[name])


@pytest.fixture
def arm():
    return FakeArm()


def run(arm, fn):
    async def go():
        async with httpx.AsyncClient(transport=httpx.MockTransport(arm)) as http:
            return await fn(Firewall(http, poll_seconds=0))
    return asyncio.run(go())


def test_server_allow_list():
    assert set(SERVERS) == {"NewDevelopApp", "NewDevelopSQL", "NewDevelop2SQL", "qcihotfixapp", "qcihotfixsql"}


@pytest.mark.parametrize("text", ["68.8.85.179", "  68.8.85.179 "])
def test_parse_ip_accepts_public_ipv4(text):
    assert parse_ip(text) == IP


@pytest.mark.parametrize("text", ["", "*", "Internet", "0.0.0.0", "0.0.0.0/0", "68.8.85.0/24", "68.8.85.179/32", "10.0.0.4",
                                  "172.16.0.4", "192.168.1.1", "127.0.0.1", "169.254.169.254", "100.64.0.1", "224.0.0.1",
                                  "240.0.0.1", "255.255.255.255", "2001:4860:4860::8888", "068.8.85.179", "68.8.85", "a.b.c.d"])
def test_parse_ip_rejects_everything_else(text):
    with pytest.raises(ValueError):
        parse_ip(text)


def test_add_creates_one_narrow_rule(arm):
    run(arm, lambda fw: fw.add(ME, "NewDevelopApp", IP, {"RDP", "HTTP"}))
    (name, rule), = arm.rules["NewDevelopApp"].items()
    p = rule["properties"]
    assert name.startswith("portal-ann-lee-")
    assert p["sourceAddressPrefix"] == IP
    assert p["destinationPortRanges"] == ["80", "443", "3389"]
    assert (p["protocol"], p["access"], p["direction"], p["priority"]) == ("Tcp", "Allow", "Inbound", 2000)
    assert p["description"].startswith(f"portal v1 | {ME} | ")
    assert all(not arm.rules[s] for s in SERVERS if s != "NewDevelopApp")


def test_added_entry_is_listed_for_its_owner_only(arm):
    run(arm, lambda fw: fw.add(ME, "qcihotfixsql", IP, {"SQL"}))
    entry, = run(arm, lambda fw: fw.entries(ME))
    assert (entry.server, entry.ip, entry.services) == ("qcihotfixsql", IP, ("SQL",))
    assert run(arm, lambda fw: fw.entries(OTHER)) == []


def test_same_ip_again_merges_services(arm):
    run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", IP, {"SQL"}))
    run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", IP, {"RDP"}))
    entry, = run(arm, lambda fw: fw.entries(ME))
    assert entry.services == ("SQL", "RDP")
    assert next(iter(arm.rules["NewDevelopSQL"].values()))["properties"]["priority"] == 2000


def test_priority_skips_used_ones(arm):
    arm.seed("NewDevelopSQL", "Rick_RDP", 2000)
    run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", IP, {"SQL"}))
    run(arm, lambda fw: fw.add(OTHER, "NewDevelopSQL", IP, {"SQL"}))
    assert sorted(r["properties"]["priority"] for r in arm.rules["NewDevelopSQL"].values()) == [2000, 2001, 2002]


def test_priority_conflict_is_retried(arm):
    arm.fail["PUT", "NewDevelopSQL"] = [(400, "SecurityRuleConflict")]
    run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", IP, {"SQL"}))
    assert len(arm.rules["NewDevelopSQL"]) == 1


def test_busy_nsg_is_retried(arm):
    arm.fail["PUT", "NewDevelopSQL"] = [(429, "TooManyRequests"), (409, "AnotherOperationInProgress")]
    run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", IP, {"SQL"}))
    assert len(arm.rules["NewDevelopSQL"]) == 1


def test_ten_addresses_per_person_and_server(arm):
    for n in range(10):
        run(arm, lambda fw, n=n: fw.add(ME, "NewDevelopSQL", f"68.8.85.{n}", {"SQL"}))
    with pytest.raises(FirewallError, match="10 IP addresses"):
        run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", IP, {"SQL"}))
    run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", "68.8.85.0", {"RDP"}))  # more services on a known address
    run(arm, lambda fw: fw.add(ME, "qcihotfixsql", IP, {"SQL"}))
    run(arm, lambda fw: fw.add(OTHER, "NewDevelopSQL", IP, {"SQL"}))
    assert len(arm.rules["NewDevelopSQL"]) == 11


def test_azure_refusal_is_reported(arm):
    arm.fail["PUT", "NewDevelopSQL"] = [(403, "AuthorizationFailed")]
    with pytest.raises(FirewallError, match="AuthorizationFailed"):
        run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", IP, {"SQL"}))


@pytest.mark.parametrize("server, services", [("APISQL", {"SQL"}), ("NewDevelopSQL", {"SMB"}), ("NewDevelopSQL", set())])
def test_add_refuses_unknown_server_or_service(arm, server, services):
    with pytest.raises(ValueError):
        run(arm, lambda fw: fw.add(ME, server, IP, services))
    assert arm.writes == []


def test_remove_own_entry_then_again(arm):
    run(arm, lambda fw: fw.add(ME, "NewDevelopSQL", IP, {"SQL"}))
    name = next(iter(arm.rules["NewDevelopSQL"]))
    assert run(arm, lambda fw: fw.remove(ME, "NewDevelopSQL", name)).ip == IP
    assert arm.rules["NewDevelopSQL"] == {}
    assert run(arm, lambda fw: fw.remove(ME, "NewDevelopSQL", name)) is None  # already gone is fine


def test_remove_refuses_other_peoples_and_hand_made_rules(arm):
    arm.seed("NewDevelopSQL", "Rick_RDP", 390, description=f"portal v1 | {ME} | 2026-12-30")
    arm.seed("NewDevelopSQL", "portal-manual", 400, description="made by hand")
    run(arm, lambda fw: fw.add(OTHER, "NewDevelopSQL", IP, {"SQL"}))
    arm.writes.clear()
    for name in [*arm.rules["NewDevelopSQL"], "../../NewDevelopApp-nsg", ""]:
        with pytest.raises(ValueError):
            run(arm, lambda fw, name=name: fw.remove(ME, "NewDevelopSQL", name))
    with pytest.raises(ValueError):
        run(arm, lambda fw: fw.remove(ME, "APISQL", "portal-x"))
    assert arm.writes == [] and len(arm.rules["NewDevelopSQL"]) == 3
