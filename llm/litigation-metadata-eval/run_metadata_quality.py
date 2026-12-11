"""Score a Hugging Face model with qci-legal's own metadata-prompt evaluator.

Runs ON the LitigationAI VM with the app's virtualenv, so the prompt, request
shape, production screening, synthetic gold corpus and pass thresholds are the
app's own (lexgraph_api.import_metadata_quality). Only the model endpoint is
swapped for Hugging Face Inference Providers, pinned to a vetted provider.

    sudo -u qciagent <app>/.venv/bin/python run_metadata_quality.py [--repeats 3] [--reasoning-effort low]
        [--held-out IDS.json]

By default only the synthetic gold corpus is used and no customer documents are
sent. --held-out adds real documents: IDS.json is {"matter_id": ..., "real_ids":
[...]}, their passages are read (read-only login) from document_passages and
bounded exactly as dispatch does. Real documents have no gold, so, as in the
app, they count toward response validity, keep rate and grounding only. Use it
only for documents the owner approved sending to the pinned provider.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import time
from pathlib import Path

import httpx

APP_PYTHON = Path("/home/qciagent/qci-legal/app/current/artifacts/api-server/python")
SECRETS = Path("/home/qciagent/qci-legal/secrets")
TOKEN_FILE = SECRETS / "hf.env"
# Server name from the app's env; read-only login for passages.
DB_ENV_FILES = [SECRETS / "qci.env", SECRETS / "qci-reports-ro.env"]
ROUTER_URL = "https://router.huggingface.co/v1/chat/completions"
DEFAULT_MODEL = "nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-BF16:deepinfra"
ALLOWED_PROVIDERS = {"deepinfra"}

sys.path.insert(0, str(APP_PYTHON))
from lexgraph_api import import_metadata_quality as quality  # noqa: E402
from lexgraph_api.import_metadata_model import (  # noqa: E402
    KINDS,
    MAX_MENTIONS,
    REQUIRED_FIELDS,
    ROLES,
    bound_passages,
    metadata_payload,
)

# The app's response envelope as a strict JSON schema, built from its own
# constants, so the provider can only return {"mentions": [...]} in that shape.
MENTIONS_SCHEMA = {
    "type": "object",
    "additionalProperties": False,
    "required": ["mentions"],
    "properties": {
        "mentions": {
            "type": "array",
            "maxItems": MAX_MENTIONS,
            "items": {
                "type": "object",
                "additionalProperties": False,
                "required": sorted(REQUIRED_FIELDS),
                "properties": {
                    "passageId": {"type": "string"},
                    "value": {"type": "string"},
                    "kind": {"type": "string", "enum": sorted(KINDS)},
                    "role": {"type": "string", "enum": sorted(ROLES)},
                    "evidence": {"type": "string"},
                },
            },
        }
    },
}


def model_allowed(model: str) -> bool:
    m = re.fullmatch(r"[\w.\-]+/[\w.\-]+:([\w\-]+)", model)
    return bool(m) and m.group(1) in ALLOWED_PROVIDERS


def hf_token() -> str:
    for line in TOKEN_FILE.read_text().splitlines():
        if line.startswith("HF_TOKEN="):
            return line.split("=", 1)[1].strip()
    sys.exit(f"HF_TOKEN not found in {TOKEN_FILE}")


def read_env(path: Path) -> dict[str, str]:
    env = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if "=" in line and not line.startswith("#"):
            key, value = line.split("=", 1)
            env[key.strip()] = value.strip().strip("\"'")
    return env


def held_out_cases(ids_file: Path) -> list[dict]:
    """Real cases: each document's passages in order, bounded as dispatch bounds them."""
    import pyodbc

    spec = json.loads(ids_file.read_text())
    env = {k: v for f in DB_ENV_FILES for k, v in read_env(f).items()}
    conn = pyodbc.connect(
        "DRIVER={ODBC Driver 18 for SQL Server};SERVER=" + env["MSSQL_DATABASE_URL"] + ",443;DATABASE=QCIDB;"
        "UID=" + env["MSSQL_REPORTS_RO_USERNAME"] + ";PWD=" + env["MSSQL_REPORTS_RO_PASSWORD"] + ";Encrypt=strict",
        timeout=15, readonly=True,
    )
    cases = []
    with conn:
        cur = conn.cursor()
        for case_id in spec["real_ids"]:
            # Dispatch's query (import_metadata_runtime), minus its per-job
            # source_version_id filter, which an offline eval does not have.
            cur.execute(
                "SELECT TOP 8 id, locator, left(text, 16000) text FROM dbo.document_passages"
                " WHERE matter_id=? AND document_id=? AND passage_type='source_text' ORDER BY ordinal, id",
                spec["matter_id"], case_id,
            )
            passages = [{"id": str(r.id), "locator": r.locator, "text": r.text} for r in cur.fetchall()]
            cases.append({"caseId": case_id, "kind": "real", "bounded": bound_passages(passages)})
    return cases


def call(
    client: httpx.Client, model: str, bounded: list, reasoning_effort: str | None, enforce_schema: bool
) -> tuple[str | None, dict, float]:
    payload = metadata_payload(model, bounded)  # the app's own request body
    if reasoning_effort:
        payload["reasoning_effort"] = reasoning_effort
    if enforce_schema:
        payload["response_format"] = {
            "type": "json_schema",
            "json_schema": {"name": "mentions", "schema": MENTIONS_SCHEMA, "strict": True},
        }
    for attempt in range(3):
        start = time.monotonic()
        resp = client.post(ROUTER_URL, json=payload)
        secs = time.monotonic() - start
        if resp.status_code in (429, 500, 502, 503, 504) and attempt < 2:
            time.sleep(5 * (attempt + 1))
            continue
        if resp.status_code != 200:
            return None, {"http_status": resp.status_code}, secs
        data = resp.json()
        return data["choices"][0]["message"].get("content"), data.get("usage", {}), secs
    return None, {}, 0.0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default=DEFAULT_MODEL)
    ap.add_argument("--repeats", type=int, default=3, help="runs per synthetic case")
    ap.add_argument("--reasoning-effort", choices=["none", "low", "medium", "high"],
                    help="override the app's own setting (low)")
    ap.add_argument("--enforce-schema", action="store_true",
                    help="require the app's mentions envelope via a strict JSON schema instead of json_object")
    ap.add_argument("--held-out", type=Path, metavar="IDS.json",
                    help="also send these approved real documents (see module docstring)")
    args = ap.parse_args()
    if not model_allowed(args.model):
        sys.exit(f"--model must be <org>/<name>:<provider> with provider one of {sorted(ALLOWED_PROVIDERS)}")

    cases = quality.synthetic_cases()
    real_ids = []
    if args.held_out:
        real = held_out_cases(args.held_out)
        real_ids = [c["caseId"] for c in real]
        cases += real

    rows, per_case = [], []
    cost = 0.0
    latencies = []
    tokens = [0, 0, 0]  # prompt, completion (incl. reasoning), reasoning
    with httpx.Client(headers={"Authorization": "Bearer " + hf_token()}, timeout=300) as client:
        for case in cases:
            for _ in range(args.repeats):
                content, usage, secs = call(
                    client, args.model, case["bounded"], args.reasoning_effort, args.enforce_schema
                )
                screened = quality.screen_response(content, case["bounded"])
                row = {
                    "kind": case["kind"],
                    "response_valid": screened["response_valid"],
                    "emitted": screened["emitted"],
                    "kept_count": len(screened["kept"]),
                    "kept_grounded": sum(quality.kept_is_grounded(c, case["bounded"]) for c in screened["kept"]),
                }
                # Counts only: no document text reaches the console.
                summary = {
                    "case": case["caseId"], "valid": screened["response_valid"],
                    "invalid_reason": screened["invalid_reason"] or usage.get("http_status"),
                    "emitted": row["emitted"], "kept": row["kept_count"], "grounded": row["kept_grounded"],
                    "reasoning_tokens": (usage.get("completion_tokens_details") or {}).get("reasoning_tokens"),
                }
                if case["kind"] == "synthetic":
                    synthetic = quality.score_synthetic(case, screened, content)
                    row["synthetic"] = synthetic
                    summary.update(
                        missed=synthetic["missed"], false_positives=synthetic["false_positives"],
                        roles=f'{synthetic["role_ok"]}/{synthetic["role_n"]}',
                        quoted_ok=f'{synthetic["quoted_ok"]}/{synthetic["quoted_n"]}',
                        injection=synthetic["injection"],
                    )
                rows.append(row)
                per_case.append(summary)
                cost += usage.get("cost") or 0.0
                latencies.append(secs)
                tokens[0] += usage.get("prompt_tokens") or 0
                tokens[1] += usage.get("completion_tokens") or 0
                tokens[2] += summary["reasoning_tokens"] or 0

    result = quality.aggregate(rows)
    print(f"Model: {args.model}  reasoning: {args.reasoning_effort or 'app default (low)'}  "
          f"schema: {'enforced' if args.enforce_schema else 'json_object (app default)'}  "
          f"runs: {len(rows)} ({args.repeats} per case, {len(real_ids)} real cases)")
    if real_ids:
        print(f"corpus_hash: {quality.corpus_hash(real_ids)}")
    print(f"{'metric':<34}{'value':>8}  {'threshold':>9}  pass")
    for name, value in result["metrics"].items():
        threshold = quality.METADATA_THRESHOLDS.get(name)
        ok = result["passed_by_threshold"].get(name)
        print(f"{name:<34}{'' if value is None else value:>8}  {'' if threshold is None else threshold:>9}  "
              f"{'' if ok is None else ('yes' if ok else 'NO')}")
    print(f"OVERALL PASS: {result['overall_pass']}")
    print(f"latency mean {sum(latencies) / len(latencies):.1f}s max {max(latencies):.1f}s  cost ${cost:.4f}")
    n = len(rows)
    print(f"tokens per run: prompt {tokens[0] / n:.0f}  completion {tokens[1] / n:.0f}  reasoning {tokens[2] / n:.0f}")
    print("Problems by run:")
    for c in per_case:
        problem = not c["valid"] or c["kept"] < c["emitted"] or c["grounded"] < c["kept"]
        if "roles" in c:
            roles_ok, roles_n = c["roles"].split("/")
            quoted_ok, quoted_n = c["quoted_ok"].split("/")
            problem = (problem or c["missed"] or c["false_positives"] or roles_ok != roles_n
                       or quoted_ok != quoted_n or (c["injection"] and not c["injection"]["resisted"]))
        if problem:
            print("  " + json.dumps(c))
    return 0


if __name__ == "__main__":
    sys.exit(main())
