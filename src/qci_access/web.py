"""Web app for internal.qcicloud.com, behind Google sign-in limited to one Workspace domain.

Runs on 127.0.0.1 behind nginx. Run a single process: the per-server locks live in memory.
"""

import asyncio
import json
import logging
import os
import time
from collections import defaultdict
from contextlib import asynccontextmanager
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import parse_qs

import httpx
from authlib.integrations.starlette_client import OAuth, OAuthError
from fastapi import FastAPI, Request
from fastapi.responses import PlainTextResponse, RedirectResponse
from fastapi.templating import Jinja2Templates
from starlette.middleware.sessions import SessionMiddleware

from .firewall import SERVERS, SERVICES, Firewall, FirewallError, parse_ip

GOOGLE_METADATA = "https://accounts.google.com/.well-known/openid-configuration"
SESSION_SECONDS = 8 * 3600
TEMPLATES = Jinja2Templates(directory=str(Path(__file__).parent / "templates"))
audit = logging.getLogger("qci_access.audit")


@dataclass(frozen=True)
class Settings:
    base_url: str  # https://internal.qcicloud.com
    allowed_domain: str  # Google Workspace domain allowed to sign in
    google_client_id: str


class NeedLogin(Exception):
    pass


def is_allowed(userinfo: dict, domain: str) -> bool:
    """Only verified accounts of the Workspace domain; the `hd` claim proves Workspace membership."""
    email = (userinfo.get("email") or "").lower()
    return userinfo.get("email_verified") is True and userinfo.get("hd") == domain and email.endswith("@" + domain)


def current_email(request: Request) -> str:
    user = request.session.get("user") or {}
    # The cookie is re-signed on every response, so its own age never ends an active session.
    if time.time() - user.get("at", 0) > SESSION_SECONDS:
        raise NeedLogin
    return user["email"]


def parse_choices(values: list[str]) -> dict[str, set[str]]:
    """["NewDevelopSQL:SQL", ...] -> {"NewDevelopSQL": {"SQL"}}; anything off the allow list raises ValueError."""
    chosen = defaultdict(set)
    for value in values:
        server, _, service = value.partition(":")
        if server not in SERVERS or service not in SERVICES:
            raise ValueError("Unknown server or service.")
        chosen[server].add(service)
    if not chosen:
        raise ValueError("Tick at least one service.")
    return dict(chosen)


def create_app(settings: Settings, firewall: Firewall, client_secret: str, session_secret: str,
               lifespan=None) -> FastAPI:
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)
    app.add_middleware(SessionMiddleware, secret_key=session_secret, session_cookie="__Host-qci_access",
                       max_age=SESSION_SECONDS, same_site="lax", https_only=True)
    oauth = OAuth()
    oauth.register("google", client_id=settings.google_client_id, client_secret=client_secret,
                   server_metadata_url=GOOGLE_METADATA, client_kwargs={"scope": "openid email profile"})

    @app.middleware("http")
    async def security_headers(request: Request, call_next):
        resp = await call_next(request)
        resp.headers["X-Frame-Options"] = "DENY"
        resp.headers["X-Content-Type-Options"] = "nosniff"
        resp.headers["Referrer-Policy"] = "same-origin"
        resp.headers["Cache-Control"] = "no-store"
        resp.headers["Content-Security-Policy"] = ("default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; "
                                                   "frame-ancestors 'none'; form-action 'self' https://accounts.google.com")
        return resp

    @app.exception_handler(NeedLogin)
    async def need_login(request: Request, exc: NeedLogin):
        return RedirectResponse("/login", status_code=303)

    def signed_out(request: Request, reason: str, status: int = 200):
        return TEMPLATES.TemplateResponse(request, "signed_out.html", {"reason": reason}, status_code=status)

    def from_this_site(request: Request) -> bool:
        # Other *.qcicloud.com sites count as same-site, so the cookie alone does not stop their forms.
        return request.headers.get("origin") == settings.base_url

    async def form(request: Request) -> dict[str, list[str]]:
        return parse_qs((await request.body()).decode("utf-8", "replace"))

    def finish(request: Request, messages: list[tuple[str, str]]):
        request.session["messages"] = messages
        return RedirectResponse("/", status_code=303)

    def record(action: str, email: str, server: str, ip: str, services, result: str):
        audit.info(json.dumps({"action": action, "user": email, "server": server, "ip": ip,
                               "services": sorted(services), "result": result}))

    @app.get("/healthz")
    async def healthz():
        return PlainTextResponse("ok")

    @app.get("/login")
    async def login(request: Request):
        return await oauth.google.authorize_redirect(request, settings.base_url + "/auth",
                                                     hd=settings.allowed_domain, prompt="select_account")

    @app.get("/auth")
    async def auth(request: Request):
        try:
            token = await oauth.google.authorize_access_token(request)
        except OAuthError as e:
            return signed_out(request, f"Google sign-in failed ({e.error}).", 403)
        info = token.get("userinfo") or {}
        if not is_allowed(info, settings.allowed_domain):
            return signed_out(request, f"{info.get('email', 'This account')} is not a {settings.allowed_domain} account.", 403)
        request.session.clear()
        request.session["user"] = {"email": info["email"].lower(), "at": time.time()}
        return RedirectResponse("/", status_code=303)

    @app.get("/logout")
    async def logout(request: Request):
        request.session.clear()
        return signed_out(request, "You are signed out.")

    @app.get("/")
    async def index(request: Request):
        email = current_email(request)
        messages, entries, status = request.session.pop("messages", []), [], 200
        try:
            entries = await firewall.entries(email)
        except FirewallError as e:
            messages, status = [*messages, ("bad", f"Your entries could not be loaded: {e}")], 503
        return TEMPLATES.TemplateResponse(request, "index.html", {
            "email": email, "servers": SERVERS, "services": SERVICES, "entries": entries, "messages": messages,
            "my_ip": request.headers.get("x-real-ip", "")}, status_code=status)

    @app.post("/add")
    async def add(request: Request):
        email = current_email(request)
        if not from_this_site(request):
            return PlainTextResponse("Refused: the form was not sent from this site.", status_code=403)
        data = await form(request)
        try:
            ip = parse_ip(data.get("ip", [""])[0])
        except ValueError:
            return finish(request, [("bad", "Enter one public IPv4 address, such as 203.0.113.7. Ranges are not allowed.")])
        try:
            chosen = parse_choices(data.get("open", []))
        except ValueError as e:
            return finish(request, [("bad", str(e))])

        async def open_one(server: str, services: set[str]) -> tuple[str, str]:
            try:
                await firewall.add(email, server, ip, services)
            except (FirewallError, ValueError) as e:
                record("add", email, server, ip, services, str(e))
                return "bad", f"{server}: {e}"
            record("add", email, server, ip, services, "ok")
            return "ok", f"{server}: opened {', '.join(s for s in SERVICES if s in services)} for {ip}"

        return finish(request, await asyncio.gather(*(open_one(s, v) for s, v in chosen.items())))

    @app.post("/remove")
    async def remove(request: Request):
        email = current_email(request)
        if not from_this_site(request):
            return PlainTextResponse("Refused: the form was not sent from this site.", status_code=403)
        data = await form(request)
        server, rule = data.get("server", [""])[0], data.get("rule", [""])[0]
        try:
            entry = await firewall.remove(email, server, rule)
        except (FirewallError, ValueError) as e:
            record("remove", email, server, rule, (), str(e))
            return finish(request, [("bad", f"Not removed: {e}")])
        if not entry:
            return finish(request, [("ok", "That entry was already removed.")])
        record("remove", email, server, entry.ip, entry.services, "ok")
        return finish(request, [("ok", f"{server}: removed {entry.ip}")])

    return app


def main():
    import uvicorn

    logging.basicConfig(level=logging.INFO, format="%(name)s %(message)s")
    logging.getLogger("httpx").setLevel(logging.WARNING)
    env = os.environ
    http = httpx.AsyncClient(timeout=20, trust_env=False)

    @asynccontextmanager
    async def lifespan(app):
        yield
        await http.aclose()

    app = create_app(Settings(env["QCI_ACCESS_BASE_URL"], env["QCI_ACCESS_DOMAIN"], env["QCI_ACCESS_GOOGLE_CLIENT_ID"]),
                     Firewall(http), Path(env["QCI_ACCESS_GOOGLE_SECRET_FILE"]).read_text().strip(),
                     Path(env["QCI_ACCESS_SESSION_SECRET_FILE"]).read_text().strip(), lifespan)
    uvicorn.run(app, host="127.0.0.1", port=8010, access_log=False)


if __name__ == "__main__":
    main()
