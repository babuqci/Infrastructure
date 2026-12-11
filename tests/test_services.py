import json
from dataclasses import replace
from datetime import datetime, timezone
from pathlib import Path

import pytest

from qci_infra import services
from qci_infra.config import Config, Email, Subscription, load_config, load_service

NOW = datetime(2026, 12, 11, 12, 0, tzinfo=timezone.utc)
HOTFIX = load_service({"name": "hotfix", "type": "windows-task", "servers": ["app1", "app2"], "task": r"hotfix\.py",
                       "logs": [r"C:\logs\hotfix.log*"], "line": "^(?<run>x)", "ts_format": "yyyy",
                       "run_match": "SQL", "done": "Script completed"})
TASK = {"n": "\\Daily update", "s": "Ready", "lr": "2026-12-11T10:30:00Z", "r": 0}


def run(**kw) -> dict:
    return {"file": "hotfix.log", "id": "42", "n": 100, "lv": {"INFO": 100}, "done": True, "fail": [], "rep": [],
            "last": ["INFO:Script completed"], "start": "2026-12-11T10:05:00Z", "end": "2026-12-11T10:30:00Z", **kw}


def test_example_config_has_a_valid_hotfix_service():
    cfg = load_config(str(Path(__file__).parents[1] / "config.example.toml"))
    svc = cfg.services[0]
    assert (svc.name, svc.type, svc.max_age_hours) == ("hotfix", "windows-task", 26)
    assert "NewDevelopApp" in svc.servers and isinstance(svc.servers, tuple)
    assert "max_age_hours" not in svc.settings and svc.settings["task"] == r"hotfix\.py"
    assert services.config_error(svc) is None


def test_config_errors():
    assert "unknown type" in services.config_error(replace(HOTFIX, type="nope"))
    assert "missing logs" in services.config_error(load_service({"name": "x", "type": "windows-task", "servers": [],
                                                                  **{k: "v" for k in services.TYPES["windows-task"].required
                                                                     if k != "logs"}}))


def test_task_script_prepends_settings_with_defaults():
    text = services.task_script(HOTFIX)
    head, rest = text.split("\n'@ | ConvertFrom-Json\n", 1)
    cfg = json.loads(head.removeprefix("$cfg = @'\n"))
    assert cfg["task"] == r"hotfix\.py" and cfg["max_files"] == 3 and cfg["fail"] == []
    assert rest == services.TASK_PS.read_text()


@pytest.mark.parametrize("probe, status, kinds, text", [
    ({"tasks": [TASK], "run": run()}, "ok", [], "run 2026-12-11 10:05Z succeeded"),
    ({"tasks": [TASK], "run": run(fail=["INFO:SQL installation completed with 5 failed scripts in 192 seconds"])},
     "failed", ["service-failed"], "failed: SQL installation completed with 5 failed scripts"),
    ({"tasks": [TASK], "run": run(done=False, last=["ERROR:pyodbc.ProgrammingError: no proc", "ERROR:"])},
     "failed", ["service-failed"], "did not finish (last line: pyodbc.ProgrammingError: no proc)"),
    ({"tasks": [{**TASK, "s": "Running"}], "run": run(done=False)}, "running", [], "still running"),
    ({"tasks": [{**TASK, "s": "Running"}], "run": run(done=False, start="2026-12-09T10:05:00Z")}, "running",
     ["service-stale"], "still running"),
    ({"tasks": [{**TASK, "r": 1}], "run": run()}, "failed", ["service-failed"], "returned 0x1"),
    ({"tasks": [{**TASK, "s": "Disabled"}], "run": run()}, "failed", ["service-failed"], "is disabled"),
    ({"tasks": [TASK], "run": run(start="2026-12-09T10:05:00Z")}, "stale", ["service-stale"], "50 h ago"),
    ({"tasks": [TASK], "run": run(start="2026-12-09T10:05:00Z", fail=["ERROR:boom"])}, "failed",
     ["service-failed", "service-stale"], "failed: boom"),
    ({"tasks": [TASK], "run": None, "logs": []}, "stale", ["service-stale"], "no run found"),
    ({"tasks": [], "run": None}, "missing", ["service-stale"], r"no scheduled task runs hotfix\.py"),
])
def test_judge_task(probe, status, kinds, text):
    st = services.judge_task(HOTFIX, probe, NOW)
    assert st.status == status and [k for k, _ in st.problems] == kinds and text in st.summary


def test_judge_task_caps_error_lines():
    st = services.judge_task(HOTFIX, {"tasks": [TASK], "run": run(fail=[f"ERROR:e{i}" for i in range(5)])}, NOW)
    assert "e0; e1; e2; and 2 more errors" in st.summary


def test_probe_runs_generated_script_and_removes_it():
    seen = {}

    def fake_run(sub, rg, vm, path, timeout):
        seen.update(text=Path(path).read_text(), path=path, args=(sub, rg, vm, timeout))
        return '{"tasks": []}', ""

    assert services.probe(fake_run, "S", {"resourceGroup": "RG", "name": "app1"}, HOTFIX) == ('{"tasks": []}', "")
    assert seen["args"] == ("S", "RG", "app1", 600) and seen["path"].endswith(".ps1")
    assert seen["text"] == services.task_script(HOTFIX) and not Path(seen["path"]).exists()


def test_service_check_alerts_resolves_and_holds(monkeypatch):
    from qci_infra import azure, cli
    from qci_infra.store import connect_sqlite, open_alerts

    db = connect_sqlite(":memory:")
    svc = replace(HOTFIX, servers=("app1", "app2", "app3", "app4", "gone"))
    cfg = Config(subscriptions=[Subscription("S", "QCI Internal")], email=Email("to@x", "from@x", "k"),
                 services=(svc,))
    vms = [{"id": f"/vm/{n}", "name": n, "resourceGroup": "RG", "power": "PowerState/running"} for n in ("app1", "app2", "app4")]
    vms.append({"id": "/vm/app3", "name": "app3", "resourceGroup": "RG", "power": "PowerState/deallocated"})
    probes = {"app1": {"tasks": [TASK], "run": run(fail=["INFO:completed with 2 failed scripts"]), "gaps": []},
              "app2": {"tasks": [], "run": None, "gaps": []}, "app4": {"tasks": [TASK], "run": {"done": True}}}
    sent = []

    def fake_run(sub, rg, vm, path, timeout):
        if vm not in probes:
            raise azure.AzureError("Run Command timed out after 10 min")
        return "noise\n" + json.dumps(probes[vm]), ""

    monkeypatch.setattr(cli, "open_db", lambda cfg, dry_run: db)
    monkeypatch.setattr(cli, "datetime", type("D", (), {"now": staticmethod(lambda tz=None: NOW)}))
    monkeypatch.setattr(azure, "Arm", lambda: None)
    monkeypatch.setattr(azure, "list_vms", lambda arm, sub: vms)
    monkeypatch.setattr(azure, "run_powershell", fake_run)
    monkeypatch.setattr(cli.notify, "send", lambda cfg, subject, body, dry_run=False: sent.append(subject))

    cli.service_check(cfg, dry_run=False)
    keys = {r["alert_key"] for r in open_alerts(db)}
    assert keys == {"service-failed:S:hotfix/app1", "service-stale:S:hotfix/app2", "service-collector:S:config",
                    "service-collector:S:hotfix/app4"}  # malformed probe of app4 alerts, others still judged
    rows = {r["server"]: r for r in db.query("select * from service_status")}
    assert rows["app1"]["status"] == "failed" and "2 failed scripts" in rows["app1"]["summary"]
    assert rows["app2"]["status"] == "missing" and rows["app3"]["status"] == "error"
    assert rows["gone"]["summary"] == "not probed: VM not found"
    assert [r["id"] for r in db.query("select id from service_runs")] == ["hotfix|app1|2026-12-11T10:05:00Z"]
    assert len(sent) == 1

    # app1 now succeeds; app2's probe fails (its alert is held); app3 is back and fine
    probes["app1"] = {"tasks": [TASK], "run": run(), "gaps": []}
    del probes["app2"]
    vms[2]["power"] = "PowerState/running"
    probes["app3"] = {"tasks": [TASK], "run": run(), "gaps": []}
    cli.service_check(cfg, dry_run=False)
    keys = {r["alert_key"] for r in open_alerts(db)}
    assert keys == {"service-stale:S:hotfix/app2", "service-collector:S:hotfix/app2", "service-collector:S:config",
                    "service-collector:S:hotfix/app4"}
    assert db.query("select status from service_runs where id = 'hotfix|app1|2026-12-11T10:05:00Z'")[0]["status"] == "ok"

    # the missing server is dropped from the config: config alert resolves
    cli.service_check(replace(cfg, services=(replace(svc, servers=("app1", "app2", "app3", "app4")),)), dry_run=False)
    assert "service-collector:S:config" not in {r["alert_key"] for r in open_alerts(db)}


def test_running_run_keeps_earlier_failure_open(monkeypatch):
    from qci_infra import azure, cli
    from qci_infra.store import connect_sqlite, open_alerts

    db = connect_sqlite(":memory:")
    cfg = Config(subscriptions=[Subscription("S", "QCI")], email=Email("to@x", "from@x", "k"),
                 services=(replace(HOTFIX, servers=("app1",)),))
    probe = {"tasks": [TASK], "run": run(fail=["ERROR:boom"]), "gaps": []}
    monkeypatch.setattr(cli, "open_db", lambda cfg, dry_run: db)
    monkeypatch.setattr(cli, "datetime", type("D", (), {"now": staticmethod(lambda tz=None: NOW)}))
    monkeypatch.setattr(azure, "Arm", lambda: None)
    monkeypatch.setattr(azure, "list_vms", lambda arm, sub: [{"id": "/vm/app1", "name": "app1", "resourceGroup": "RG",
                                                              "power": "PowerState/running"}])
    monkeypatch.setattr(azure, "run_powershell", lambda *a: (json.dumps(probe), ""))
    monkeypatch.setattr(cli.notify, "send", lambda *a, **k: None)
    cli.service_check(cfg, dry_run=False)
    # next probe: a new run hung for two days (still running) -> stale opens, the failure stays open
    probe.update(tasks=[{**TASK, "s": "Running"}], run=run(done=False, start="2026-12-09T10:05:00Z"))
    cli.service_check(cfg, dry_run=False)
    assert {r["alert_key"] for r in open_alerts(db)} == {"service-failed:S:hotfix/app1", "service-stale:S:hotfix/app1"}
