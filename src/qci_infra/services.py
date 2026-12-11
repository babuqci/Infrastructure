"""Service checks (`qci-infra service-check`): jobs on our servers that must succeed every day,
e.g. the daily hotfix.py update on the app servers.

Each `[[services]]` config entry names a `type`. A type knows how to probe one server (a read-only
Run Command script) and how to judge what the probe returned. Another service of a known type is
config only; a new kind of service is one more entry in TYPES.
"""

import json
import os
import tempfile
from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path

from .config import Service

SERVICE_KINDS = ("service-failed", "service-stale")
# Task Scheduler LastTaskResult values that are not failures: success, ready, running, not yet run, queued
TASK_OK = {0, 0x41300, 0x41301, 0x41303, 0x41325}


@dataclass(frozen=True)
class Status:
    """Judgement of one service on one server. `problems`: (finding kind, text) to alert on."""
    status: str  # ok | failed | stale | missing | running
    summary: str
    run_start: str | None = None
    run_end: str | None = None
    detail: str = ""
    problems: tuple[tuple[str, str], ...] = ()


@dataclass(frozen=True)
class ServiceType:
    os: str  # "Windows" (PowerShell) or "Linux" (bash): which Run Command to use
    required: tuple[str, ...]  # settings keys the config entry must have
    defaults: dict
    script: Callable[[Service], str]  # full script text to run on the server
    judge: Callable[[Service, dict, datetime], Status]  # (service, parsed probe output, now UTC)


def _ts(s: str) -> datetime:
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def _msg(line: str) -> str:
    """Probe lines are `LEVEL:message`; keep the message."""
    return line.split(":", 1)[-1].strip()


# --- windows-task: a Windows scheduled task that writes a log ---------------------------------
TASK_PS = Path(__file__).with_name("service_task.ps1")


def task_script(svc: Service) -> str:
    cfg = {**TYPES[svc.type].defaults, **svc.settings}
    return f"$cfg = @'\n{json.dumps(cfg)}\n'@ | ConvertFrom-Json\n" + TASK_PS.read_text()


def judge_task(svc: Service, p: dict, now: datetime) -> Status:
    """p: service_task.ps1 output {tasks: [{n, s, lr, r}], run: {start, end, done, fail, rep, last} | None}."""
    tasks, run = p.get("tasks") or [], p.get("run")
    span = dict(run_start=run["start"], run_end=run["end"]) if run else {}
    detail = "\n".join(dict.fromkeys((run or {}).get("rep", []) + (run or {}).get("fail", []) +
                                     (run or {}).get("last", [])))[:2000]
    if not tasks:
        text = f"no scheduled task runs {svc.settings.get('task')}"
        return Status("missing", text, detail=detail, problems=(("service-stale", text),), **span)

    running = any(t.get("s") == "Running" for t in tasks)
    if run and running and not run["done"]:
        age = (now - _ts(run["start"])).total_seconds() / 3600
        hung = (("service-stale", f"run started {age:.0f} h ago ({run['start'][:16]}Z) is still running"),) \
            if age > svc.max_age_hours else ()
        return Status("running", f"run started {run['start'][:16]}Z is still running", detail=detail,
                      problems=hung, **span)

    failed = []
    for t in tasks:
        r = t.get("r")
        if t.get("s") == "Disabled":
            failed.append(f"task {t['n']} is disabled")
        elif isinstance(r, int) and r not in TASK_OK:
            failed.append(f"task {t['n']} last run {(t.get('lr') or '?')[:16]} returned 0x{r & 0xFFFFFFFF:X}")
    if run is None:
        text = f"no run found in {', '.join(p.get('logs') or []) or 'any log file'}"
        return Status("stale", text, detail=detail,
                      problems=(("service-stale", text),) + ((("service-failed", "; ".join(failed)),) if failed else ()))
    if not run["done"]:
        last = next((m for m in map(_msg, reversed(run.get("last") or [])) if m), "?")
        failed.append(f"did not finish (last line: {last})")
    fails = [m for m in dict.fromkeys(map(_msg, run.get("fail") or [])) if m]
    failed += fails[:3] + ([f"and {len(fails) - 3} more errors"] if len(fails) > 3 else [])

    problems = []
    when = f"run {run['start'][:16].replace('T', ' ')}Z"
    if failed:
        problems.append(("service-failed", f"{when} failed: {'; '.join(failed)}"))
    age = (now - _ts(run["start"])).total_seconds() / 3600
    if age > svc.max_age_hours:
        problems.append(("service-stale", f"last run started {age:.0f} h ago ({run['start'][:16]}Z)"))
    status = "failed" if failed else "stale" if problems else "ok"
    summary = "; ".join(t for _, t in problems) or f"{when} succeeded"
    return Status(status, summary, detail=detail, problems=tuple(problems), **span)


TYPES: dict[str, ServiceType] = {
    "windows-task": ServiceType(
        os="Windows",
        required=("task", "logs", "line", "ts_format", "run_match", "done"),
        defaults={"task_exclude": "", "max_files": 3, "fail": [], "report": []},
        script=task_script, judge=judge_task),
}


def config_error(svc: Service) -> str | None:
    t = TYPES.get(svc.type)
    if not t:
        return f"[[services]] {svc.name}: unknown type {svc.type!r} (known: {', '.join(TYPES)})"
    missing = [k for k in t.required if k not in svc.settings]
    return f"[[services]] {svc.name}: missing {', '.join(missing)}" if missing else None


def probe(run: Callable, sub: str, vm: dict, svc: Service) -> tuple[str, str]:
    """Run the type's script on `vm` with `run` (azure.run_powershell / run_shell); returns (stdout, stderr)."""
    t = TYPES[svc.type]
    fd, path = tempfile.mkstemp(suffix=".ps1" if t.os == "Windows" else ".sh", prefix="qci-svc-")
    try:
        with os.fdopen(fd, "w") as f:
            f.write(t.script(svc))
        return run(sub, vm["resourceGroup"], vm["name"], path, svc.timeout_minutes * 60)
    finally:
        os.unlink(path)
