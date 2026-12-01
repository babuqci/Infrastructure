# /// script
# requires-python = ">=3.12"
# dependencies = ["httpx>=0.27", "pypdf>=5", "pypdfium2>=4", "pillow>=10"]
# ///
"""Measure how accurately a model extracts fields from sample documents.

Each document in the samples folder (.txt, .md, .pdf, .png, .jpg, .jpeg) needs a
sibling <name>.expected.json holding the correct field values. The model is
called through Hugging Face Inference Providers, pinned to one provider, and
asked for JSON matching the schema. Results go to the results folder, which is
gitignored because it contains document content.
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import os
import re
import sys
import time
from datetime import datetime
from pathlib import Path

import httpx

ROUTER_URL = "https://router.huggingface.co/v1/chat/completions"
DEFAULT_MODEL = "nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-BF16:deepinfra"
# Providers vetted for zero data retention. Routing policies such as :fastest
# or :cheapest pick a provider automatically and are therefore not allowed.
ALLOWED_PROVIDERS = {"deepinfra"}
DOC_SUFFIXES = {".txt", ".md", ".pdf", ".png", ".jpg", ".jpeg"}
IMAGE_MIME = {".png": "image/png", ".jpg": "image/jpeg", ".jpeg": "image/jpeg"}
# A PDF with less extractable text per page than this is treated as scanned.
MIN_TEXT_CHARS_PER_PAGE = 50
MAX_PDF_IMAGE_PAGES = 20

SYSTEM_PROMPT = (
    "You extract fields from documents. Return only JSON matching the schema. "
    "Use null for a field the document does not state; never guess. "
    "Write dates as YYYY-MM-DD and amounts as plain numbers without currency symbols."
)


# ---------- scoring ----------

def normalize(value):
    """Canonical form for comparing an extracted value with the expected one."""
    if value is None or isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str):
        text = re.sub(r"\s+", " ", value).strip().casefold()
        if text in ("", "null", "none", "n/a"):
            return None
        try:
            return float(text.replace(",", "").lstrip("$"))
        except ValueError:
            return text
    if isinstance(value, list):
        items = [normalize(v) for v in value]
        return sorted((i for i in items if i is not None), key=repr)
    if isinstance(value, dict):
        return {k: normalize(v) for k, v in value.items()}
    return value


def score(expected: dict, predicted: dict) -> dict[str, bool]:
    """Per-field match for every field in the expected answer."""
    return {
        field: normalize(want) == normalize(predicted.get(field))
        for field, want in expected.items()
    }


# ---------- documents ----------

def document_content(path: Path) -> list[dict]:
    """Chat message content parts (text and/or images) for one document."""
    suffix = path.suffix.lower()
    if suffix in (".txt", ".md"):
        return [{"type": "text", "text": path.read_text(errors="replace")}]
    if suffix in IMAGE_MIME:
        return [_image_part(path.read_bytes(), IMAGE_MIME[suffix])]
    if suffix == ".pdf":
        return _pdf_content(path)
    raise ValueError(f"unsupported document type: {path.name}")


def _image_part(data: bytes, mime: str) -> dict:
    url = f"data:{mime};base64,{base64.b64encode(data).decode()}"
    return {"type": "image_url", "image_url": {"url": url}}


def _pdf_content(path: Path) -> list[dict]:
    from pypdf import PdfReader

    pages = [p.extract_text() or "" for p in PdfReader(path).pages]
    if sum(len(t.strip()) for t in pages) >= MIN_TEXT_CHARS_PER_PAGE * len(pages):
        text = "\n\n".join(f"--- page {i} ---\n{t}" for i, t in enumerate(pages, 1))
        return [{"type": "text", "text": text}]

    # Scanned PDF: send page images instead.
    import pypdfium2

    pdf = pypdfium2.PdfDocument(path)
    if len(pdf) > MAX_PDF_IMAGE_PAGES:
        print(f"  {path.name}: only the first {MAX_PDF_IMAGE_PAGES} of {len(pdf)} scanned pages are sent")
    parts = []
    for i in range(min(len(pdf), MAX_PDF_IMAGE_PAGES)):
        buf = io.BytesIO()
        pdf[i].render(scale=2).to_pil().save(buf, format="PNG")
        parts.append(_image_part(buf.getvalue(), "image/png"))
    return parts


# ---------- model call ----------

def model_allowed(model: str) -> bool:
    """True only for exactly <org>/<name>:<vetted provider>; no extra suffixes."""
    m = re.fullmatch(r"[\w.\-]+/[\w.\-]+:([\w\-]+)", model)
    return bool(m) and m.group(1) in ALLOWED_PROVIDERS


def hf_token() -> str:
    token = os.environ.get("HF_TOKEN")
    if token:
        return token.strip()
    path = Path(os.environ.get("HF_HOME", Path.home() / ".cache/huggingface")) / "token"
    return path.read_text().strip()


def extract(
    client: httpx.Client, model: str, schema: dict, content: list[dict], reasoning_effort: str | None
) -> tuple[dict, dict, float]:
    """Return (fields, usage, seconds) for one document."""
    body = {
        "model": model,
        "temperature": 0,
        "messages": [
            # Providers use the schema only to constrain output, so the field
            # descriptions must also be in the prompt for the model to see them.
            {"role": "system", "content": f"{SYSTEM_PROMPT}\n\nSchema:\n{json.dumps(schema, indent=2)}"},
            {"role": "user", "content": content},
        ],
        "response_format": {
            "type": "json_schema",
            "json_schema": {"name": "extraction", "schema": schema, "strict": True},
        },
    }
    if reasoning_effort:
        body["reasoning_effort"] = reasoning_effort
    for attempt in range(3):
        start = time.monotonic()
        resp = client.post(ROUTER_URL, json=body)
        elapsed = time.monotonic() - start
        if resp.status_code in (429, 500, 502, 503, 504) and attempt < 2:
            time.sleep(5 * (attempt + 1))
            continue
        resp.raise_for_status()
        data = resp.json()
        return json.loads(data["choices"][0]["message"]["content"] or ""), data.get("usage", {}), elapsed
    raise RuntimeError("unreachable")


# ---------- main ----------

def main() -> int:
    here = Path(__file__).parent
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--samples", type=Path, default=here / "samples")
    ap.add_argument("--schema", type=Path, default=here / "schema.json")
    ap.add_argument("--results", type=Path, default=here / "results")
    ap.add_argument("--model", default=DEFAULT_MODEL, help="model id with :provider suffix")
    ap.add_argument(
        "--reasoning-effort",
        choices=["none", "low", "medium", "high"],
        help="'none' turns off hidden reasoning tokens (cheaper); omit for the model default",
    )
    args = ap.parse_args()

    if not model_allowed(args.model):
        sys.exit(f"--model must be <org>/<name>:<provider> with provider one of {sorted(ALLOWED_PROVIDERS)}")
    schema = json.loads(args.schema.read_text())
    docs = sorted(p for p in args.samples.iterdir() if p.suffix.lower() in DOC_SUFFIXES)
    if not docs:
        sys.exit(f"no documents in {args.samples}")

    args.results.mkdir(parents=True, exist_ok=True)
    out_path = args.results / f"{datetime.now():%Y%m%d-%H%M%S}.jsonl"
    field_hits: dict[str, list[bool]] = {}
    total_in = total_out = total_reasoning = 0
    total_cost = 0.0
    latencies = []

    headers = {"Authorization": f"Bearer {hf_token()}"}
    with httpx.Client(headers=headers, timeout=300) as client, out_path.open("w") as out:
        for doc in docs:
            expected_path = doc.with_name(doc.stem + ".expected.json")
            if not expected_path.exists():
                print(f"skip {doc.name}: no {expected_path.name}")
                continue
            expected = json.loads(expected_path.read_text())
            record = {"document": doc.name, "expected": expected}
            try:
                predicted, usage, secs = extract(
                    client, args.model, schema, document_content(doc), args.reasoning_effort
                )
            except (httpx.HTTPError, json.JSONDecodeError, KeyError, ValueError) as exc:
                # Provider error bodies can echo document content, so they go only
                # to the gitignored results file; the console gets the status.
                if isinstance(exc, httpx.HTTPStatusError):
                    summary = f"HTTP {exc.response.status_code}"
                    record["error"] = f"{summary}: {exc.response.text[:300]}"
                else:
                    summary = type(exc).__name__
                    record["error"] = summary
                print(f"FAIL {doc.name}: {summary}")
                for field in expected:
                    field_hits.setdefault(field, []).append(False)
                out.write(json.dumps(record) + "\n")
                continue

            matches = score(expected, predicted)
            for field, ok in matches.items():
                field_hits.setdefault(field, []).append(ok)
            total_in += usage.get("prompt_tokens", 0)
            total_out += usage.get("completion_tokens", 0)
            total_reasoning += (usage.get("completion_tokens_details") or {}).get("reasoning_tokens") or 0
            total_cost += usage.get("cost") or 0.0  # billed amount reported by the router
            latencies.append(secs)
            record.update(predicted=predicted, matches=matches, usage=usage, seconds=round(secs, 2))
            out.write(json.dumps(record) + "\n")
            print(f"{doc.name}: {sum(matches.values())}/{len(matches)} fields correct, {secs:.1f}s")

    hits = [ok for oks in field_hits.values() for ok in oks]
    print(f"\nModel: {args.model}  reasoning effort: {args.reasoning_effort or 'model default'}")
    print("Per-field accuracy:")
    for field, oks in field_hits.items():
        print(f"  {field:<28} {sum(oks)}/{len(oks)}  {100 * sum(oks) / len(oks):.0f}%")
    if hits:
        print(f"Overall: {sum(hits)}/{len(hits)} fields  {100 * sum(hits) / len(hits):.1f}%")
    if latencies:
        print(f"Latency: mean {sum(latencies) / len(latencies):.1f}s, max {max(latencies):.1f}s")
    print(f"Tokens: {total_in} in, {total_out} out ({total_reasoning} reasoning)  cost ${total_cost:.4f}")
    if latencies:
        print(f"Cost per 1,000 documents at this mix: ${1000 * total_cost / len(latencies):.2f}")
    print(f"Details: {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
