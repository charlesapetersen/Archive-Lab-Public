"""Standalone stdlib-only scoring modules for ArchiveOCR-Dev v1.0."""
from .prompt_contract import (
    DEFAULT_CONVENTION_FLAGS,
    PRESET_ALL_VISIBLE,
    PROMPT_CONTRACT_VERSION,
    find_forbidden_hints,
    prompt_bundle,
    render_prompt,
)
from .table_scorer import (
    TABLE_SCORER_VERSION,
    parse_html_tables,
    score_html_against_json,
    score_table,
)

__all__ = [
    "DEFAULT_CONVENTION_FLAGS",
    "PRESET_ALL_VISIBLE",
    "PROMPT_CONTRACT_VERSION",
    "TABLE_SCORER_VERSION",
    "find_forbidden_hints",
    "parse_html_tables",
    "prompt_bundle",
    "render_prompt",
    "score_html_against_json",
    "score_table",
]
