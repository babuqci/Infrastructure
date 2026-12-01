# Extraction eval

Measures how accurately a model pulls fields out of documents, using Hugging Face
Inference Providers. Default model: NVIDIA Nemotron 3.5 Super VL 120B-A12B, pinned
to DeepInfra (zero data retention). Automatic provider routing is refused on purpose.

## Add samples

Put documents in `samples/` (gitignored, never committed). Supported: `.txt`, `.md`,
`.pdf` (text PDFs are sent as text, scanned PDFs as page images), `.png`, `.jpg`.

Next to each document, add the correct answer as `<name>.expected.json`:

```
samples/
  smith-v-acme-complaint.pdf
  smith-v-acme-complaint.expected.json
```

```json
{
  "case_number": "2026-CV-01234",
  "court": "District Court of Clark County, Nevada",
  "document_type": "complaint",
  "filing_date": "2026-03-14",
  "plaintiffs": ["Jane Doe"],
  "defendants": ["Acme Inc."],
  "claim_amount": 50000,
  "plaintiff_attorney": "John Roe"
}
```

Only fields present in the expected file are scored. Strings are compared ignoring
case and spacing, numbers ignoring `$` and commas, lists ignoring order; `null`
means the document does not state it.

## Fields

`schema.json` defines what to extract. Edit it for your documents. Each field's
`description` is shown to the model, so state the exact format you want there
(name only, YYYY-MM-DD, no titles). Use `enum` for fixed categories.

## Run

```bash
uv run llm/extract-eval/extract_eval.py
```

```bash
uv run llm/extract-eval/extract_eval.py --reasoning-effort none
```

`--reasoning-effort none` turns off the model's hidden reasoning: about 3x faster
and cheaper. Compare both on your samples before choosing.

Other options: `--samples DIR`, `--schema FILE`, `--model id:provider`. Only
providers in `ALLOWED_PROVIDERS` (currently `deepinfra`) are accepted; add one there
only after checking its data-retention terms.

The token comes from `HF_TOKEN` if set, else `~/.cache/huggingface/token`. It needs
the "Make calls to Inference Providers" permission.

## Output

The summary prints per-field accuracy, latency and the actual billed cost
(reported by Hugging Face), plus cost per 1,000 documents. Per-document detail,
including what the model returned, is written to `results/<timestamp>.jsonl`
(gitignored).
