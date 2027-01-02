#!/usr/bin/env python3
"""Canonical ArchiveOCR-Index v1.0 prompt contract.

Implements the standalone ArchiveOCR-Dev v1.0 neutral prompt contract:
- One neutral prompt template sent identically to every evaluated model.
- Parameterized strictly by explicit boolean `convention_flags`.
- Strictly forbids "US archive" wording and any language, date, place, script,
  or work-title hints.

"""
from __future__ import annotations

import hashlib
import json
from pathlib import Path
import re
from typing import Iterable, Mapping

PROMPT_CONTRACT_VERSION = "archiveocr-index-prompt-v2"
ATLAS_PROMPT_CONTRACT_VERSION = "atlas-wizard-lang-v1"
AUDITED_CONVENTION_FLAGS_PATH: Path | None = None
OUTPUT_MODES: tuple[str, ...] = ("plain_text", "plain_text_ledger", "html_table")
DEFAULT_OUTPUT_MODE = "plain_text"
MARGINALIA_PLACEMENTS: tuple[str, ...] = ("natural", "before_body", "after_body", "inline")
DEFAULT_MARGINALIA_PLACEMENT = "natural"
ALLOWED_HTML_TABLE_TAGS: tuple[str, ...] = (
    "table",
    "thead",
    "tbody",
    "tfoot",
    "tr",
    "th",
    "td",
)
ALLOWED_HTML_TABLE_ATTRS: tuple[str, ...] = ("rowspan", "colspan")

CONVENTION_FLAG_KEYS: tuple[str, ...] = (
    "include_running_heads",
    "include_folios",
    "include_marginalia",
    "include_footnotes",
    "join_line_wrap_hyphens",
    "expand_abbreviations",
    "include_deletions",
)

# Canonical baseline with all optional paratext/normalization flags explicitly False.
# Callers attach per-cluster flags explicitly when overriding defaults.
DEFAULT_CONVENTION_FLAGS: dict[str, bool] = {k: False for k in CONVENTION_FLAG_KEYS}

# Presets for convenience / smoke testing.
PRESET_ALL_VISIBLE: dict[str, bool] = {
    "include_running_heads": True,
    "include_folios": True,
    "include_marginalia": True,
    "include_footnotes": True,
    "join_line_wrap_hyphens": False,
    "expand_abbreviations": False,
    "include_deletions": False,
}

# Forbidden-hint patterns enforced on rendered canonical prompts (and testable
# against legacy stratum prompts to verify the anti-drift guard actually fires).
_FORBIDDEN_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("us_archive", re.compile(r"\b(?:u\.?s\.?|united states|american)\s+archive\b", re.I)),
    ("year_hint", re.compile(r"\b(?:1[0-9]{3}|20[0-2][0-9])\b")),
    (
        "century_hint",
        re.compile(
            r"\b(?:\d+(?:st|nd|rd|th)|first|second|third|fourth|fifth|sixth|seventh|"
            r"eighth|ninth|tenth|eleventh|twelfth|thirteenth|fourteenth|fifteenth|"
            r"sixteenth|seventeenth|eighteenth|nineteenth|twentieth|twenty-first)"
            r"[- ]century\b",
            re.I,
        ),
    ),
    (
        "language_or_script_hint",
        re.compile(
            r"\b(?:english|french|german|spanish|portuguese|italian|dutch|danish|"
            r"norwegian|swedish|icelandic|welsh|latin|greek|coptic|gothic|slavonic|"
            r"russian|ukrainian|polish|romanian|arabic|maghrebi|hebrew|yiddish|"
            r"aramaic|syriac|persian|farsi|ottoman|turkish|armenian|georgian|"
            r"sanskrit|hindi|bengali|tamil|telugu|kannada|malayalam|odia|gurmukhi|"
            r"punjabi|sinhala|tibetan|chinese|japanese|korean|vietnamese|thai|"
            r"javanese|balinese|tagalog|hawaiian|maori|wolof|swahili|amharic|"
            r"geez|cyrillic|devanagari|ajami|quoc ngu|quốc ngữ|fraktur|kurrent|"
            r"sütterlin|naskh|nastaliq)\b",
            re.I,
        ),
    ),
    (
        "place_hint",
        re.compile(
            r"\b(?:london|paris|lahore|cairo|baghdad|istanbul|beijing|tokyo|"
            r"sri lanka|india|china|japan|korea|egypt|england|scotland|ireland|"
            r"wales|france|germany|russia|ukraine|italy|spain|portugal|australia|"
            r"new zealand|united states|america|africa|asia|europe)\b",
            re.I,
        ),
    ),
    (
        "work_title_hint",
        re.compile(
            r"\b(?:fornander collection|pentagon papers|gospel manuscript|"
            r"wikisource|wikisumber|by the people|hassall letterbook)\b",
            re.I,
        ),
    ),
)


def validate_convention_flags(flags: Mapping[str, object]) -> dict[str, bool]:
    """Validate that `flags` has exactly `CONVENTION_FLAG_KEYS`, each a real bool."""
    if not isinstance(flags, Mapping):
        raise TypeError(f"convention_flags must be a mapping, got {type(flags).__name__}")
    actual = set(flags.keys())
    expected = set(CONVENTION_FLAG_KEYS)
    missing = sorted(expected - actual)
    extra = sorted(actual - expected)
    if missing or extra:
        parts = []
        if missing:
            parts.append(f"missing={missing}")
        if extra:
            parts.append(f"unexpected={extra}")
        raise ValueError("Invalid convention_flags keys: " + ", ".join(parts))
    out: dict[str, bool] = {}
    for key in CONVENTION_FLAG_KEYS:
        val = flags[key]
        if type(val) is not bool:
            raise TypeError(f"convention_flags[{key!r}] must be bool, got {type(val).__name__}")
        out[key] = val
    return out


def validate_marginalia_placement(placement: object, *, include_marginalia: bool) -> str:
    """Validate optional marginalia placement directive."""
    if not isinstance(placement, str):
        raise TypeError(f"marginalia_placement must be str, got {type(placement).__name__}")
    if placement not in MARGINALIA_PLACEMENTS:
        raise ValueError(
            f"Invalid marginalia_placement {placement!r}; expected one of {MARGINALIA_PLACEMENTS}"
        )
    if placement != DEFAULT_MARGINALIA_PLACEMENT and not include_marginalia:
        raise ValueError(
            f"marginalia_placement={placement!r} requires include_marginalia=True"
        )
    return placement


def _flag_line(
    key: str,
    value: bool,
    *,
    marginalia_placement: str = DEFAULT_MARGINALIA_PLACEMENT,
) -> str:
    if key == "include_running_heads":
        return (
            "Include running heads (repeated top headers)."
            if value
            else "Omit running heads (repeated top headers)."
        )
    if key == "include_folios":
        return (
            "Include page numbers and folio numbers."
            if value
            else "Omit page numbers and folio numbers."
        )
    if key == "include_marginalia":
        if not value:
            return "Omit marginalia and side notes."
        if marginalia_placement == "before_body":
            return "Include marginalia and side notes, placed before the main body text in reading order."
        if marginalia_placement == "after_body":
            return "Include marginalia and side notes, placed after the main body text in reading order."
        if marginalia_placement == "inline":
            return "Include marginalia and side notes inline immediately beside or after the paragraph they annotate."
        return "Include marginalia and side notes, placed in natural reading order."
    if key == "include_footnotes":
        return (
            "Include footnotes after the main text they belong to."
            if value
            else "Omit footnotes."
        )
    if key == "join_line_wrap_hyphens":
        return (
            "Join words split by a line-wrap hyphen at the end of a line."
            if value
            else "Keep original line-wrap hyphens and line breaks as printed or written."
        )
    if key == "expand_abbreviations":
        return (
            "Expand standard scribal or typographic abbreviations into full words."
            if value
            else "Keep abbreviations exactly as written; do not expand them."
        )
    if key == "include_deletions":
        return (
            "Include crossed-out or deleted text where legible."
            if value
            else "Omit crossed-out or deleted text."
        )
    raise AssertionError(f"Unhandled convention flag: {key}")


def validate_output_mode(output_mode: object) -> str:
    """Validate that `output_mode` is a supported canonical output mode."""
    if not isinstance(output_mode, str):
        raise TypeError(f"output_mode must be str, got {type(output_mode).__name__}")
    if output_mode not in OUTPUT_MODES:
        raise ValueError(
            f"Invalid output_mode {output_mode!r}; expected one of {OUTPUT_MODES}"
        )
    return output_mode


_TABLE_PARATEXT_FLAGS = ("include_running_heads", "include_folios", "include_marginalia", "include_footnotes")


def _prompt_flags(convention_flags: Mapping[str, object], mode: str) -> dict[str, bool]:
    flags = validate_convention_flags(convention_flags)
    if mode == "html_table":
        # Page-level editions may include paratext, but table truth contains only cells.
        flags.update(dict.fromkeys(_TABLE_PARATEXT_FLAGS, False))
    return flags


def render_prompt(
    convention_flags: Mapping[str, object],
    *,
    output_mode: str = DEFAULT_OUTPUT_MODE,
    marginalia_placement: str = DEFAULT_MARGINALIA_PLACEMENT,
) -> str:
    """Render the canonical neutral prompt for `convention_flags` and `output_mode`."""
    mode = validate_output_mode(output_mode)
    flags = _prompt_flags(convention_flags, mode)
    placement = validate_marginalia_placement(
        marginalia_placement,
        include_marginalia=flags["include_marginalia"],
    )
    if mode in ("plain_text", "plain_text_ledger"):
        reading_order_rule = (
            "- Transcribe row by row in natural reading direction (one ledger entry or row per line, keeping each entry together with its associated amounts or values on the same line)."
            if mode == "plain_text_ledger"
            else "- Follow natural reading order (for multi-column pages, read column by column)."
        )
        lines = [
            "Transcribe all visible text on this historical document page accurately.",
            "",
            "Rules:",
            reading_order_rule,
            "- Keep the original spelling, capitalization, and punctuation. Do not correct, modernize, translate, or summarize.",
        ]
        for key in CONVENTION_FLAG_KEYS:
            lines.append(f"- {_flag_line(key, flags[key], marginalia_placement=placement)}")
        lines.extend(
            [
                "- For a word you cannot read, or one hidden or cut off, write [illegible].",
                "- Omit text from any neighboring page visible at the edge of the image, and omit modern rulers, color bars, or labels not belonging to the document itself.",
                "- Output only the plain-text transcription, with no commentary and no Markdown formatting.",
            ]
        )
        return "\n".join(lines)

    tags_list = ", ".join(f"<{tag}>" for tag in ALLOWED_HTML_TABLE_TAGS)
    attrs_list = " and ".join(ALLOWED_HTML_TABLE_ATTRS)
    lines = [
        "Transcribe all visible tables and ledger grids on this historical document page accurately as restricted HTML.",
        "",
        "Rules:",
        "- Follow natural reading order; if the page contains multiple tables, output each as a separate <table>...</table> element in order. Do not nest tables.",
        f"- Use only these HTML tags: {tags_list}. Use only {attrs_list} integer attributes on <th> or <td> for merged cells.",
        "- Preserve exact row and column structure, including empty cells as empty <td></td> or <th></th> elements.",
        "- Keep the original spelling, capitalization, punctuation, numbers, symbols, and units. Do not correct, modernize, translate, calculate, or summarize.",
        '- Keep ditto marks (such as ", \'\', 〃, do., or idem) literally as written; do not expand them.',
    ]
    lines.append(
        "- Include every cell belonging to the table or ledger grid (including repeated column headers, marginal totals, and folio/reference columns); omit only text outside the table grid."
    )
    for key in CONVENTION_FLAG_KEYS:
        if key in _TABLE_PARATEXT_FLAGS:
            continue
        lines.append(f"- {_flag_line(key, flags[key], marginalia_placement=placement)}")
    lines.extend(
        [
            "- For a word or value you cannot read, or one hidden or cut off, write [illegible].",
            "- Omit text from any neighboring page visible at the edge of the image, and omit modern rulers, color bars, or labels not belonging to the document itself.",
            "- Output only the restricted HTML table markup, with no commentary and no Markdown code fences or formatting.",
        ]
    )
    return "\n".join(lines)


def find_forbidden_hints(prompt_text: str) -> list[tuple[str, str]]:
    """Return list of `(rule_name, matched_text)` hints found in `prompt_text`."""
    hits: list[tuple[str, str]] = []
    for name, pattern in _FORBIDDEN_PATTERNS:
        for match in pattern.finditer(prompt_text or ""):
            hits.append((name, match.group(0)))
    return hits


def prompt_sha256(prompt_text: str) -> str:
    return hashlib.sha256(prompt_text.encode("utf-8")).hexdigest()


def prompt_bundle(
    convention_flags: Mapping[str, object],
    *,
    output_mode: str = DEFAULT_OUTPUT_MODE,
    marginalia_placement: str = DEFAULT_MARGINALIA_PLACEMENT,
) -> dict[str, object]:
    """Return the complete immutable prompt record suitable for run manifests."""
    mode = validate_output_mode(output_mode)
    flags = _prompt_flags(convention_flags, mode)
    placement = validate_marginalia_placement(
        marginalia_placement,
        include_marginalia=flags["include_marginalia"],
    )
    text = render_prompt(flags, output_mode=mode, marginalia_placement=placement)
    hints = find_forbidden_hints(text)
    if hints:
        raise ValueError(f"Canonical prompt triggered forbidden-hint guard: {hints}")
    bundle: dict[str, object] = {
        "version": PROMPT_CONTRACT_VERSION,
        "output_mode": mode,
        "convention_flags": flags,
        "text": text,
        "sha256": prompt_sha256(text),
    }
    if placement != DEFAULT_MARGINALIA_PLACEMENT:
        bundle["marginalia_placement"] = placement
    return bundle


def normalize_language_hints(languages: Iterable[str] | str | None) -> list[str]:
    """Normalize language display names into a deduplicated, clean list (matching Archive Processor wizard)."""
    if languages is None:
        return []
    raw_items = [languages] if isinstance(languages, str) else list(languages)
    out: list[str] = []
    seen: set[str] = set()
    for item in raw_items:
        text = str(item or "").strip()
        if not text:
            continue
        # Split comma/semicolon-separated language lists while keeping parenthetical notes intact.
        for part in re.split(r"\s*;\s*", text):
            cleaned = re.sub(r"\s+", " ", part).strip()
            if not cleaned:
                continue
            key = cleaned.casefold()
            if key not in seen:
                seen.add(key)
                out.append(cleaned)
    return out


def languages_from_manifest_rows(rows: Iterable[Mapping[str, object]]) -> list[str]:
    """Extract ordered unique language names from a stratum's manifest rows."""
    raw = [str(r.get("language") or "").strip() for r in rows if r.get("language")]
    return normalize_language_hints(raw)


def load_audited_flags_entry(
    stratum: str,
    *,
    cluster_id: str | None = None,
    audited_path: Path | None = AUDITED_CONVENTION_FLAGS_PATH,
) -> tuple[dict[str, bool], bool, str | None, str | None]:
    """Return `(flags, is_verified, matched_key, source)` for a cluster or stratum.

    Lookup order:
      1. Exact `cluster_id` (when provided) in `entries`.
      2. Exact `stratum` key in `entries` (applies to the whole stratum).
      3. Only when `cluster_id` is omitted (`None`), cluster-keyed entries matching
         `f"{stratum}:"`: if exactly one exists, or all matching entries agree on
         `flags`, return that verified entry. Ambiguous multi-cluster strata with
         differing flags fall back to DEFAULT_CONVENTION_FLAGS with
         `is_verified=False`. An explicitly requested `cluster_id` never inherits
         another sibling cluster's `f"{stratum}:{other}"` entry.
    """
    if audited_path is not None and audited_path.is_file():
        doc = json.loads(audited_path.read_text(encoding="utf-8"))
        entries = doc.get("entries") or {}

        def _extract(key: str) -> tuple[dict[str, bool], bool, str, str | None]:
            raw = entries[key]
            flags = raw["flags"] if isinstance(raw, dict) and "flags" in raw else raw
            source = raw.get("source") if isinstance(raw, dict) else None
            return validate_convention_flags(flags), True, key, source

        if cluster_id and cluster_id in entries:
            return _extract(cluster_id)
        if stratum in entries:
            return _extract(stratum)
        if not cluster_id:
            prefix = f"{stratum}:"
            cluster_matches = sorted(k for k in entries if k.startswith(prefix))
            if cluster_matches:
                parsed = [_extract(k) for k in cluster_matches]
                first_flags = parsed[0][0]
                if all(item[0] == first_flags for item in parsed[1:]):
                    matched_key = cluster_matches[0] if len(cluster_matches) == 1 else f"{prefix}*"
                    return first_flags, True, matched_key, parsed[0][3]
    return dict(DEFAULT_CONVENTION_FLAGS), False, None, None


def load_audited_flags_for_stratum(
    stratum: str,
    *,
    cluster_id: str | None = None,
    audited_path: Path | None = AUDITED_CONVENTION_FLAGS_PATH,
) -> tuple[dict[str, bool], bool]:
    """Return `(flags, is_verified)` for `stratum` (or `cluster_id`), falling back to DEFAULT_CONVENTION_FLAGS."""
    flags, is_verified, _key, _source = load_audited_flags_entry(
        stratum,
        cluster_id=cluster_id,
        audited_path=audited_path,
    )
    return flags, is_verified


def _validate_atlas_language_hints(langs: list[str]) -> None:
    """Reject non-language hints (years, places, US archive, work titles, parenthetical metadata) in language hints."""
    for lang in langs:
        if "(" in lang or ")" in lang:
            raise ValueError(f"Atlas language hint must not contain parenthetical metadata: {lang!r}")
        for name, pat in _FORBIDDEN_PATTERNS:
            if name == "language_or_script_hint":
                continue
            m = pat.search(lang)
            if m:
                raise ValueError(f"Atlas language hint triggered forbidden-hint guard ({name}: {m.group(0)!r}): {lang!r}")


def render_atlas_prompt(
    convention_flags: Mapping[str, object],
    *,
    languages: Iterable[str] | str | None = None,
    output_mode: str = DEFAULT_OUTPUT_MODE,
    marginalia_placement: str | None = None,
) -> str:
    """Render the Historian Atlas / Archive Processor intro-wizard prompt (`atlas-wizard-lang-v1`).

    Uses the clean `prompt_contract.py` rules (zero "US archive" wording, zero KIND/TABLE wrapper)
    plus Archive Processor's exact wizard language line (`ReaderLanguageSettings.promptHint`):
        Expected document language(s): <Language(s)>.
    """
    kwargs: dict[str, object] = {"output_mode": output_mode}
    if marginalia_placement is not None:
        kwargs["marginalia_placement"] = marginalia_placement
    base = render_prompt(convention_flags, **kwargs)
    langs = normalize_language_hints(languages)
    _validate_atlas_language_hints(langs)
    if not langs:
        return base
    return f"{base}\n\nExpected document language(s): {', '.join(langs)}."


def atlas_prompt_bundle(
    convention_flags: Mapping[str, object],
    *,
    languages: Iterable[str] | str | None = None,
    output_mode: str = DEFAULT_OUTPUT_MODE,
    marginalia_placement: str | None = None,
) -> dict[str, object]:
    """Return immutable prompt bundle for Historian Atlas runs matching Archive Processor's wizard."""
    mode = validate_output_mode(output_mode)
    flags = _prompt_flags(convention_flags, mode)
    kwargs: dict[str, object] = {"output_mode": mode}
    if marginalia_placement is not None:
        kwargs["marginalia_placement"] = marginalia_placement
    base = render_prompt(flags, **kwargs)
    hints = find_forbidden_hints(base)
    if hints:
        raise ValueError(f"Atlas base prompt triggered forbidden-hint guard: {hints}")
    langs = normalize_language_hints(languages)
    _validate_atlas_language_hints(langs)
    text = render_atlas_prompt(flags, languages=langs, output_mode=mode, marginalia_placement=marginalia_placement)
    bundle: dict[str, object] = {
        "version": ATLAS_PROMPT_CONTRACT_VERSION,
        "output_mode": mode,
        "convention_flags": flags,
        "languages": langs,
        "text": text,
        "sha256": prompt_sha256(text),
    }
    if marginalia_placement is not None:
        bundle["marginalia_placement"] = marginalia_placement
    return bundle
