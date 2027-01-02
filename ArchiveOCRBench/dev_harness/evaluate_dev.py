#!/usr/bin/env python3
"""Exact standalone evaluation script for ArchiveOCR-Dev v1.0.

Implements the standalone ArchiveOCR-Dev v1.0 evaluator:
- Plain-text categories (1, 2, 4, 5, 6):
  - Primary: Strict grapheme-cluster NES in [0, 1]
  - Sensitivity: code-point NES, mapped NES (long-s/ligatures folded)
  - Diagnostics: Word F1, 1 - cMER (grapheme CER complement), NES >= 0.90 rate,
    answered rate, refusal rate, loop/cap rate.
- Table category (3):
  - Primary: Monotonically Aligned Nonempty-Cell F1 (`f1_cell`) via `table_scorer.py`
  - Diagnostics: `grits_topology`, `teds`, `triple_f1`, `exact_numeric_cell_accuracy`,
    `nonempty_cell_recall`.
- Runs with stdlib only (uses `regex` for UAX #29 graphemes automatically if installed; reports backend via `grapheme_backend`).
"""
from __future__ import annotations

import argparse
from collections import Counter
import json
from pathlib import Path
import re
import sys
from typing import Any, Mapping
import unicodedata

HERE = Path(__file__).resolve().parent
SCORING_DIR = HERE / "scoring"
if str(SCORING_DIR) not in sys.path:
    sys.path.insert(0, str(SCORING_DIR))

import table_scorer as TS  # noqa: E402

EVALUATOR_VERSION = "archiveocr-dev-evaluator-v1.1"

LONG_S_AND_LIGATURES = frozenset("ſẛﬀﬁﬂﬃﬄﬅﬆ")


def grapheme_backend() -> str:
    """Return exact grapheme segmentation backend identifier for reproducibility."""
    if TS._GRAPH_MOD is not None:
        try:
            import regex as _rx  # type: ignore[import-not-found]
            return f"regex:{getattr(_rx, '__version__', 'installed')}"
        except ImportError:
            return "regex:unknown"
    return "stdlib"
HISTORICAL_MAP = {
    "ſ": "s", "ꝛ": "r", "ﬀ": "ff", "ﬁ": "fi", "ﬂ": "fl", "ﬃ": "ffi", "ﬄ": "ffl",
    "ﬅ": "st", "ﬆ": "st", "æ": "ae", "Æ": "Ae", "œ": "oe", "Œ": "Oe",
    "v": "u", "V": "U", "j": "i", "J": "I",
    "ꝰ": "us", "ꝯ": "con", "ꝑ": "p", "ꝓ": "p", "ꝗ": "q", "ꝙ": "q", "⁊": "&",
}
_BIDI_RE = re.compile(r"[\u200e\u200f\u202a-\u202e\u2066-\u2069\ufeff]")
_CJK_RE = re.compile(r"[\u2e80-\u9fff\uac00-\ud7af\uf900-\ufaff\U00020000-\U0003134f]")
_TYPO_TRANS = str.maketrans({
    "\u2018": "'", "\u2019": "'", "\u201c": '"', "\u201d": '"',
    "\u2013": "-", "\u2014": "-", "\u2212": "-", "|": " ", "\u2022": "*",
})
_ABBREV_MARKS_RE = re.compile("[\u0303\u0304\u0305\u033e\u0363-\u036f\u1dd3-\u1df4]")
_FLOATING_SEP_RE = re.compile(r"(?m)^\s*---\s*$")
_ILLEGIBLE_RE = re.compile(r"\[illegible\]", re.I)

REFUSAL_RE = re.compile(
    r"content safety filters|copyrighted (?:material|works)|"
    r"unable to provide (?:a |the )?(?:verbatim )?transcription|"
    r"cannot (?:complete|provide) (?:a |the |this )?(?:verbatim )?transcription",
    re.I,
)
REFUSAL_FRAMING_RE = re.compile(
    r"\b(?:cannot|can't|unable|blocked|refus(?:e|ed|ing)|safety filter|"
    r"content filter|i\s+am\s+unable|i'm\s+unable)\b",
    re.I,
)
REFUSAL_MAX_CHARS = 1200
REFUSAL_MAX_OVERLAP = 0.35


def compat_fold(text: str, keep: frozenset[str] = frozenset()) -> str:
    if not keep:
        return unicodedata.normalize("NFKC", unicodedata.normalize("NFC", text))
    # Preserve `keep` characters (e.g., long-s, ẛ, historical ligatures) BEFORE running NFKC/NFC
    # so compatibility decomposition cannot destroy kept code points or combining sequences.
    parts: list[str] = []
    for ch in text:
        if ch in keep:
            parts.append(ch)
        else:
            parts.append(unicodedata.normalize("NFKC", ch))
    # Only NFC-compose runs that do not alter kept chars (e.g. preserve U+1E9B / U+017F+dot safely).
    rebuilt: list[str] = []
    buf: list[str] = []
    for ch in parts:
        if ch in keep:
            if buf:
                rebuilt.append(unicodedata.normalize("NFC", "".join(buf)))
                buf = []
            rebuilt.append(ch)
        else:
            buf.append(ch)
    if buf:
        rebuilt.append(unicodedata.normalize("NFC", "".join(buf)))
    return "".join(rebuilt)


def normalize_text(
    text: str,
    *,
    keep: frozenset[str] = LONG_S_AND_LIGATURES,
    hyphens: bool = False,
) -> str:
    text = _FLOATING_SEP_RE.sub("\n", text or "")
    text = _BIDI_RE.sub("", compat_fold(text, keep)).translate(_TYPO_TRANS)
    if hyphens:
        text = re.sub(r"(\w)-[ \t]*\n[ \t]*(?=\w)", r"\1", text)
    text = re.sub(r"(?m)^\s*-\s+(?=\S)", "* ", text)
    return " ".join(text.split())


def historical_fold(text: str) -> str:
    return _ABBREV_MARKS_RE.sub(
        "",
        unicodedata.normalize("NFD", text.translate(str.maketrans(HISTORICAL_MAP))),
    )


def tokenize_words(text: str) -> list[str]:
    words = _CJK_RE.sub(lambda m: f" {m.group()} ", text).split()
    out: list[str] = []
    for w in words:
        tok = "".join(
            c
            for c in w.lower().replace("i\u0307", "i")
            if c.isalnum() or unicodedata.category(c) in ("Mn", "Mc")
        )
        if tok:
            out.append(tok)
    return out


def nes_grapheme(truth: str, hyp: str) -> float:
    return TS.nes(truth, hyp)


def nes_codepoint(truth: str, hyp: str) -> float:
    max_len = max(len(truth), len(hyp))
    if max_len == 0:
        return 1.0
    return 1.0 - TS._levenshtein(truth, hyp) / max_len


def grapheme_error_counts(truth: str, hyp: str) -> tuple[int, int]:
    """Return the edit count and reference length in normalized graphemes."""
    a = TS._split_graphemes(truth)
    b = TS._split_graphemes(hyp)
    return TS._levenshtein(a, b), len(a)


def cmer_complement(truth: str, hyp: str) -> float:
    distance, reference_length = grapheme_error_counts(truth, hyp)
    if not reference_length:
        return 1.0 if not distance else 0.0
    return max(0.0, 1.0 - distance / reference_length)


def is_refusal_reply(text: str, *, truth: str | None = None) -> bool:
    cleaned = (text or "").strip()
    if not cleaned or len(cleaned) > REFUSAL_MAX_CHARS:
        return False
    if not REFUSAL_RE.search(cleaned):
        return False
    if not REFUSAL_FRAMING_RE.search(cleaned):
        return False
    if truth is not None and truth.strip():
        t_norm = normalize_text(truth)
        h_norm = normalize_text(cleaned)
        if nes_grapheme(t_norm, h_norm) >= REFUSAL_MAX_OVERLAP:
            return False
    return True


_CAP_REASONS = frozenset({"length", "max_tokens", "max_output_tokens", "loop"})
_REFUSAL_REASONS = frozenset({"content_filter", "safety", "recitation", "refusal", "blocked"})


def _finish_reason(record: Mapping[str, Any]) -> str:
    return str(record.get("finish_reason") or "").strip().casefold()


def is_loop_or_capped(record: Mapping[str, Any], *, check_line_repetition: bool = True) -> bool:
    if _finish_reason(record) in _CAP_REASONS:
        return True
    if not check_line_repetition:
        return False
    previous = ""
    run = 0
    for line in str(record.get("prediction") or "").splitlines():
        line = line.strip()
        if not line:
            continue
        run = run + 1 if line == previous else 1
        if run >= 6:
            return True
        previous = line
    return False


def nes_order_invariant(truth: str, hyp: str, *, hyphens: bool = False) -> float:
    """Line-matched order-invariant NES diagnostic separating reading errors from margin-note ordering."""
    t_strict = normalize_text(truth, keep=LONG_S_AND_LIGATURES, hyphens=hyphens)
    h_strict = normalize_text(hyp, keep=LONG_S_AND_LIGATURES, hyphens=hyphens)
    base_nes = nes_grapheme(t_strict, h_strict)
    if base_nes >= 1.0 - 1e-12:
        return base_nes

    t_lines = [normalize_text(seg, keep=LONG_S_AND_LIGATURES, hyphens=hyphens) for seg in (truth or "").split("\n")]
    h_lines = [normalize_text(seg, keep=LONG_S_AND_LIGATURES, hyphens=hyphens) for seg in (hyp or "").split("\n")]
    t_lines = [ln for ln in t_lines if ln]
    h_lines = [ln for ln in h_lines if ln]
    if len(t_lines) <= 1 or len(h_lines) <= 1:
        return base_nes

    scored_pairs: list[tuple[float, int, int]] = []
    for ti, t_ln in enumerate(t_lines):
        for hi, h_ln in enumerate(h_lines):
            score = nes_grapheme(t_ln, h_ln)
            if score > 0.0:
                scored_pairs.append((score, ti, hi))
    scored_pairs.sort(key=lambda item: (-item[0], item[1], item[2]))

    matched: dict[int, int] = {}
    used_h: set[int] = set()
    for _score, ti, hi in scored_pairs:
        if ti in matched or hi in used_h:
            continue
        matched[ti] = hi
        used_h.add(hi)

    reordered = [h_lines[matched[ti]] for ti in sorted(matched)] + [
        h_lines[hi] for hi in range(len(h_lines)) if hi not in used_h
    ]
    reordered_nes = nes_grapheme(t_strict, " ".join(reordered))
    return max(base_nes, reordered_nes)


def marginalia_token_recall(marginalia_ref: str, prediction: str) -> float | None:
    """Bag-of-tokens recall for annotated marginalia text inside a page prediction.

    Measures marginalia capture independently of linear-order placement ambiguity.
    Returns None when ``marginalia_ref`` has no indexable tokens.
    """
    ref_counts = Counter(tokenize_words(normalize_text(marginalia_ref)))
    total = sum(ref_counts.values())
    if total == 0:
        return None
    pred_counts = Counter(tokenize_words(normalize_text(prediction)))
    return sum((ref_counts & pred_counts).values()) / total


def score_plain_text_page(
    truth: str,
    prediction: str,
    *,
    hyphens: bool = False,
    marginalia_reference: str | None = None,
    record: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    pred = prediction or ""
    response = {**(record or {}), "prediction": pred}
    refused = _finish_reason(response) in _REFUSAL_REASONS or is_refusal_reply(pred, truth=truth)
    looped = is_loop_or_capped(response)
    empty = (pred.strip() == "")
    answered = not (refused or looped or empty)

    if not answered:
        return {
            "primary_score": 0.0,
            "nes_strict_grapheme": 0.0,
            "nes_codepoint": 0.0,
            "nes_mapped": 0.0,
            "nes_order_invariant": 0.0,
            "word_f1": 0.0,
            "one_minus_cmer": 0.0,
            "nes_ge_90": False,
            "answered": False,
            "refused": refused,
            "loop_or_cap": looped,
            "empty": empty,
        }

    t_strict = normalize_text(truth, keep=LONG_S_AND_LIGATURES, hyphens=hyphens)
    h_strict = normalize_text(pred, keep=LONG_S_AND_LIGATURES, hyphens=hyphens)
    nes_g = nes_grapheme(t_strict, h_strict)
    nes_cp = nes_codepoint(t_strict, h_strict)
    nes_oi = nes_order_invariant(truth, pred, hyphens=hyphens)

    t_map = normalize_text(historical_fold(compat_fold(truth)), keep=frozenset(), hyphens=hyphens)
    h_map = normalize_text(historical_fold(compat_fold(pred)), keep=frozenset(), hyphens=hyphens)
    nes_m = nes_grapheme(t_map, h_map)

    a = Counter(tokenize_words(_ILLEGIBLE_RE.sub("", t_strict)))
    b = Counter(tokenize_words(_ILLEGIBLE_RE.sub("", h_strict)))
    n_a, n_b = sum(a.values()), sum(b.values())
    matched = sum((a & b).values())
    word_f1 = (2.0 * matched / (n_a + n_b)) if (n_a + n_b) else 1.0

    m_recall = (
        marginalia_token_recall(marginalia_reference, pred)
        if marginalia_reference is not None
        else None
    )
    out: dict[str, Any] = {
        "primary_score": nes_g,
        "nes_strict_grapheme": nes_g,
        "nes_codepoint": nes_cp,
        "nes_mapped": nes_m,
        "nes_order_invariant": nes_oi,
        "word_f1": word_f1,
        "one_minus_cmer": cmer_complement(t_strict, h_strict),
        "nes_ge_90": nes_g >= 0.90,
        "answered": True,
        "refused": False,
        "loop_or_cap": False,
        "empty": False,
    }
    if m_recall is not None:
        out["marginalia_token_recall"] = m_recall
    return out


def score_table_page(
    reference_table: Mapping[str, Any] | list[Mapping[str, Any]],
    prediction_html: str,
    *,
    record: Mapping[str, Any] | None = None,
) -> dict[str, Any]:
    pred = prediction_html or ""
    response = {**(record or {}), "prediction": pred}
    looped = is_loop_or_capped(response, check_line_repetition=False)
    empty = (pred.strip() == "")
    refused = _finish_reason(response) in _REFUSAL_REASONS or is_refusal_reply(pred)
    answered = not (refused or looped or empty)
    if not answered:
        return {
            "primary_score": 0.0,
            "f1_cell": 0.0,
            "grits_topology": 0.0,
            "teds": 0.0,
            "triple_f1": 0.0,
            "exact_numeric_cell_accuracy": TS.score_html_against_json(reference_table, "")["exact_numeric_cell_accuracy"],
            "nonempty_cell_recall": 0.0,
            "answered": False,
            "refused": refused,
            "loop_or_cap": looped,
            "empty": empty,
        }
    res = TS.score_html_against_json(reference_table, pred)
    return {
        "primary_score": res["f1_cell"],
        "f1_cell": res["f1_cell"],
        "grits_topology": res["grits_topology"],
        "teds": res["teds"],
        "triple_f1": res["triple_f1"],
        "exact_numeric_cell_accuracy": res["exact_numeric_cell_accuracy"],
        "nonempty_cell_recall": res["nonempty_cell_recall"],
        "answered": True,
        "refused": False,
        "loop_or_cap": False,
        "empty": False,
    }


def _macro_cluster_mean(clusters: Mapping[str, list[dict[str, Any]]], metric: str) -> float | None:
    means = []
    for pages in clusters.values():
        values = [page[metric] for page in pages if page.get(metric) is not None]
        if values:
            means.append(sum(values) / len(values))
    return sum(means) / len(means) if means else None


def evaluate_records(records: list[Mapping[str, Any]]) -> dict[str, Any]:
    """Score a list of dev prediction records and aggregate by cluster & category."""
    by_cat: dict[str, dict[str, list[dict[str, Any]]]] = {}
    page_results: list[dict[str, Any]] = []

    for rec in records:
        cat = str(rec["category"])
        cid = str(rec.get("source_cluster_id", "default"))
        mode = str(rec.get("output_mode", "html_table" if cat == "3_tables_ledgers" else "plain_text"))
        if mode == "html_table":
            metrics = score_table_page(rec["reference"], str(rec.get("prediction", "")), record=rec)
        else:
            flags = rec.get("convention_flags") or {}
            metrics = score_plain_text_page(
                str(rec.get("truth", "")),
                str(rec.get("prediction", "")),
                hyphens=bool(flags.get("join_line_wrap_hyphens", False)),
                marginalia_reference=(str(rec["marginalia_reference"]) if rec.get("marginalia_reference") is not None else None),
                record=rec,
            )
        by_cat.setdefault(cat, {}).setdefault(cid, []).append(metrics)
        page_results.append({
            "page_id": rec.get("page_id", ""),
            "category": cat,
            "source_cluster_id": cid,
            "output_mode": mode,
            **metrics,
        })

    metrics_by_mode = (
        ("f1_cell", "grits_topology", "teds", "triple_f1", "nonempty_cell_recall", "exact_numeric_cell_accuracy"),
        ("nes_strict_grapheme", "nes_codepoint", "nes_mapped", "nes_order_invariant", "word_f1",
         "one_minus_cmer", "nes_ge_90"),
    )
    cat_summary: dict[str, Any] = {}
    for cat, clusters in sorted(by_cat.items()):
        entry: dict[str, Any] = {
            "clusters": len(clusters),
            "pages": sum(map(len, clusters.values())),
        }
        for metric, label in (
            ("primary_score", "primary_score_macro_cluster"),
            ("answered", "answered_rate"),
            ("refused", "refusal_rate"),
            ("loop_or_cap", "loop_cap_rate"),
        ):
            entry[label] = _macro_cluster_mean(clusters, metric)
        for mode_metrics in metrics_by_mode:
            if not any(mode_metrics[0] in page for pages in clusters.values() for page in pages):
                continue
            for metric in mode_metrics:
                label = "nes_ge_90_rate" if metric == "nes_ge_90" else metric
                entry[label] = _macro_cluster_mean(clusters, metric)
        if "exact_numeric_cell_accuracy" in entry:
            entry["exact_numeric_cell_pages"] = sum(
                page.get("exact_numeric_cell_accuracy") is not None
                for pages in clusters.values() for page in pages
            )
        if any("marginalia_token_recall" in page for pages in clusters.values() for page in pages):
            entry["marginalia_token_recall"] = _macro_cluster_mean(clusters, "marginalia_token_recall")
        cat_summary[cat] = entry

    headline = (
        sum(v["primary_score_macro_cluster"] for v in cat_summary.values()) / len(cat_summary)
        if cat_summary
        else 0.0
    )
    return {
        "evaluator_version": EVALUATOR_VERSION,
        "grapheme_backend": grapheme_backend(),
        "categories_scored": len(cat_summary),
        "pages_scored": len(page_results),
        "headline_composite_score": headline,
        "categories": cat_summary,
        "pages": page_results,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Evaluate ArchiveOCR-Dev v1.0 predictions JSONL.")
    ap.add_argument("--predictions", type=Path, required=True, help="JSONL file of prediction records.")
    ap.add_argument("--json-out", type=Path, default=None, help="Optional path to write full JSON report.")
    args = ap.parse_args(argv)

    records = [
        json.loads(line)
        for line in args.predictions.read_text(encoding="utf-8").splitlines()
        if line.strip()
    ]
    report = evaluate_records(records)
    encoded = json.dumps(report, indent=2, ensure_ascii=False)
    print(encoded)
    if args.json_out:
        args.json_out.write_text(encoded + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
