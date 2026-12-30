import base64
import json
import time

import pytest
from fastapi.testclient import TestClient
from itsdangerous import TimestampSigner

from qci_access.firewall import Entry, FirewallError
from qci_access.web import Settings, create_app, is_allowed

DOMAIN = "quickcustomintelligence.com"
ME = "ann@" + DOMAIN
SECRET = "test-session-secret"
BASE = "https://internal.qcicloud.com"
IP = "68.8.85.179"


class FakeFirewall:
    def __init__(self):
        self.rows, self.added, self.removed, self.broken = [], [], [], set()

    async def entries(self, email):
        if "read" in self.broken:
            raise FirewallError("Azure is unreachable")
        return [e for e in self.rows if e.email == email]

    async def add(self, email, server, ip, services):
        if server in self.broken:
            raise FirewallError("Azure refused the change (Busy)")
        self.added.append((email, server, ip, services))

    async def remove(self, email, server, rule):
        if rule != "portal-ann-1":
            raise ValueError("Not your entry")
        self.removed.append((email, server, rule))
        return Entry(server, rule, email, IP, ("SQL",), "2026-12-30")


@pytest.fixture
def fw():
    return FakeFirewall()


@pytest.fixture
def client(fw):
    app = create_app(Settings(BASE, DOMAIN, "cid"), fw, client_secret="x", session_secret=SECRET)
    return TestClient(app, base_url=BASE, follow_redirects=False, headers={"Origin": BASE})


def sign_in(client, email=ME, secret=SECRET, hours_ago=0.0):
    user = {"email": email, "at": time.time() - hours_ago * 3600}
    data = base64.b64encode(json.dumps({"user": user}).encode())
    client.cookies.set("__Host-qci_access", TimestampSigner(secret).sign(data).decode())


@pytest.mark.parametrize("info, ok", [
    ({"email": ME, "email_verified": True, "hd": DOMAIN}, True),
    ({"email": ME, "email_verified": False, "hd": DOMAIN}, False),
    ({"email": "a@gmail.com", "email_verified": True}, False),
    ({"email": "a@evil.com", "email_verified": True, "hd": DOMAIN}, False),
    ({"email": ME, "email_verified": True}, False),
    ({"email": "a@x." + DOMAIN, "email_verified": True, "hd": "x." + DOMAIN}, False),
])
def test_only_verified_workspace_accounts(info, ok):
    assert is_allowed(info, DOMAIN) is ok


@pytest.mark.parametrize("method, path", [("GET", "/"), ("POST", "/add"), ("POST", "/remove")])
def test_login_required(client, fw, method, path):
    r = client.request(method, path, data={"ip": IP, "open": "NewDevelopSQL:SQL"} if method == "POST" else None)
    assert r.status_code == 303 and r.headers["location"] == "/login"
    assert fw.added == fw.removed == []


def test_forged_cookie_rejected(client):
    sign_in(client, secret="wrong")
    assert client.get("/").headers["location"] == "/login"


def test_sign_in_ends_after_eight_hours_even_if_active(client):
    sign_in(client, hours_ago=7.9)
    assert client.get("/").status_code == 200
    sign_in(client, hours_ago=8.1)  # a freshly signed cookie, as an active session would have
    assert client.get("/").headers["location"] == "/login"


def test_session_without_sign_in_time_rejected(client):
    data = base64.b64encode(json.dumps({"user": {"email": ME}}).encode())
    client.cookies.set("__Host-qci_access", TimestampSigner(SECRET).sign(data).decode())
    assert client.get("/").headers["location"] == "/login"


def test_login_goes_to_google_with_fixed_redirect(client, monkeypatch):
    async def metadata(self):
        return {"authorization_endpoint": "https://accounts.google.com/o/oauth2/v2/auth"}
    monkeypatch.setattr("authlib.integrations.starlette_client.StarletteOAuth2App.load_server_metadata", metadata)
    loc = client.get("/login", headers={"Host": "evil.example"}).headers["location"]
    assert loc.startswith("https://accounts.google.com/") and "hd=" + DOMAIN in loc
    assert "redirect_uri=https%3A%2F%2Finternal.qcicloud.com%2Fauth" in loc


def test_page_lists_servers_and_own_entries(client, fw):
    fw.rows = [Entry("NewDevelopSQL", "portal-ann-1", ME, IP, ("SQL", "RDP"), "2026-12-30"),
               Entry("NewDevelopSQL", "portal-bob-1", "bob@" + DOMAIN, "1.1.1.1", ("SQL",), "2026-12-30")]
    sign_in(client)
    r = client.get("/", headers={"X-Real-IP": "8.8.4.4"})
    assert r.status_code == 200 and r.headers["x-frame-options"] == "DENY"
    for text in ["NewDevelopApp", "NewDevelop2SQL", "qcihotfixapp", "qcihotfixsql", "20.83.212.10", IP, 'value="8.8.4.4"']:
        assert text in r.text
    assert "portal-ann-1" in r.text and "portal-bob-1" not in r.text


def test_forwarded_address_is_not_trusted_as_html(client):
    sign_in(client)
    assert "<script>" not in client.get("/", headers={"X-Real-IP": '"><script>'}).text


def test_page_survives_azure_outage(client, fw):
    fw.broken.add("read")
    sign_in(client)
    r = client.get("/")
    assert r.status_code == 503 and "Azure is unreachable" in r.text


@pytest.mark.parametrize("origin", ["https://customer.qcicloud.com", "null", ""])
@pytest.mark.parametrize("path", ["/add", "/remove"])
def test_posts_from_other_sites_refused(client, fw, origin, path):
    sign_in(client)
    r = client.post(path, data={"ip": IP, "open": "NewDevelopSQL:SQL", "server": "NewDevelopSQL", "rule": "portal-ann-1"},
                    headers={"Origin": origin})
    assert r.status_code == 403 and fw.added == fw.removed == []


def test_add_groups_services_by_server(client, fw):
    sign_in(client)
    r = client.post("/add", data={"ip": IP, "open": ["NewDevelopSQL:SQL", "NewDevelopSQL:RDP", "qcihotfixapp:HTTP"]})
    assert r.status_code == 303 and r.headers["location"] == "/"
    assert sorted(fw.added) == [(ME, "NewDevelopSQL", IP, {"SQL", "RDP"}), (ME, "qcihotfixapp", IP, {"HTTP"})]
    assert "NewDevelopSQL" in client.get("/").text


def test_partial_failure_names_the_server(client, fw):
    fw.broken.add("qcihotfixsql")
    sign_in(client)
    client.post("/add", data={"ip": IP, "open": ["NewDevelopSQL:SQL", "qcihotfixsql:SQL"]})
    text = client.get("/").text
    assert "NewDevelopSQL: opened SQL" in text and "qcihotfixsql: Azure refused the change (Busy)" in text


@pytest.mark.parametrize("form", [{"ip": "0.0.0.0/0", "open": "NewDevelopSQL:SQL"}, {"ip": IP},
                                  {"ip": IP, "open": "APISQL:SQL"}, {"ip": IP, "open": "NewDevelopSQL:SMB"},
                                  {"ip": IP, "open": "NewDevelopSQL"}, {}])
def test_bad_input_changes_nothing(client, fw, form):
    sign_in(client)
    assert client.post("/add", data=form).status_code == 303
    assert fw.added == [] and 'class="bad"' in client.get("/").text


def test_remove(client, fw):
    sign_in(client)
    client.post("/remove", data={"server": "NewDevelopSQL", "rule": "portal-ann-1"})
    assert fw.removed == [(ME, "NewDevelopSQL", "portal-ann-1")]
    client.post("/remove", data={"server": "NewDevelopSQL", "rule": "portal-bob-1"})
    assert len(fw.removed) == 1 and "Not your entry" in client.get("/").text


def test_changes_are_logged(client, caplog):
    sign_in(client)
    with caplog.at_level("INFO", logger="qci_access.audit"):
        client.post("/add", data={"ip": IP, "open": "NewDevelopSQL:SQL"})
    rec = json.loads(caplog.records[0].getMessage())
    assert rec == {"action": "add", "user": ME, "server": "NewDevelopSQL", "ip": IP, "services": ["SQL"], "result": "ok"}


def test_healthz_is_public(client):
    assert client.get("/healthz").text == "ok"
