import importlib.util
from pathlib import Path

_path = Path(__file__).parents[1] / "llm" / "extract-eval" / "extract_eval.py"
_spec = importlib.util.spec_from_file_location("extract_eval", _path)
extract_eval = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(extract_eval)
score = extract_eval.score


def test_strings_ignore_case_and_whitespace():
    assert score({"court": "Superior Court  of Nevada"}, {"court": "superior court of nevada "}) == {"court": True}


def test_numbers_match_across_formats():
    assert score({"claim_amount": 50000}, {"claim_amount": "$50,000.00"}) == {"claim_amount": True}


def test_lists_ignore_order():
    assert score({"plaintiffs": ["B Corp", "A Inc"]}, {"plaintiffs": ["a inc", "b corp"]}) == {"plaintiffs": True}


def test_null_and_missing_are_equal():
    assert score({"filing_date": None}, {}) == {"filing_date": True}
    assert score({"filing_date": None}, {"filing_date": "N/A"}) == {"filing_date": True}


def test_only_pinned_vetted_provider_is_allowed():
    allowed = extract_eval.model_allowed
    assert allowed(extract_eval.DEFAULT_MODEL)
    assert allowed("org/model-1.5:deepinfra")
    for bad in ["org/model", "org/model:fastest", "org/model:cheapest", "org/model:fastest:deepinfra",
                "org/model:deepinfra:fastest", ":deepinfra", "model:deepinfra", "org/model:deepinfra "]:
        assert not allowed(bad), bad


def test_wrong_value_fails():
    assert score({"case_number": "2026-CV-01234"}, {"case_number": "2026-CV-01235"}) == {"case_number": False}
    assert score({"plaintiffs": ["A Inc"]}, {"plaintiffs": ["A Inc", "B Corp"]}) == {"plaintiffs": False}
