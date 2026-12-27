# ArchiveOCR-Dev v1.0 — Public Validation Harness

Standalone, stdlib-only validation harness for **`ArchiveOCR-Index v1.0`** using CC0, CC-BY, and public-domain sources.

## Contents

- `dev_manifest.json` — 120-page dev manifest (2 independent openly licensed sources × 10 pages per category across all 6 document categories).
  - **POPP** (`constum-thomas-m/POPP-datasets`, CC-BY 4.0) is reserved strictly for **Category 3 (`3_tables_ledgers`) Public Dev only**.
  - Each source includes a SHA-256 pin for its curated archive and ten selected page IDs. Works, archives, and hashes are strictly disjoint from the private `ArchiveOCR-Index v1.0` evaluation manifest and offline validation/rotation bank.
- `canonical_prompts.json` — Frozen snapshot of `plain_text` and `html_table` canonical prompts and SHA-256 hashes verified against `scoring/prompt_contract.py`.
- `unicode_fixtures.json` — Portable Unicode conformance suite (NFC/NFD, stacked diacritics, Greek polytonic, Hebrew nikud, bidi control stripping, long-`ſ`/ligatures, quote/dash folding, line-wrap hyphens, CJK tokenization, Turkish `İ`, `[illegible]`, and refusal edge cases).
- `table_fixtures.json` — All 6 mandatory numerical table fixtures (`empty_grid = 0.000`, `row_omitted = 38/39`, `adjacent_columns_swapped = 0.875`, `equivalent_html = 1.000`, `hallucinated_blanks` penalized, `spans_ditto_multitable` deterministic).
- `scoring/` — Standalone stdlib-only scoring modules:
  - `prompt_contract.py` — Canonical neutral prompt renderer and forbidden-hint guard.
  - `table_scorer.py` — Canonical HTML table parser, `f1_cell`, `grits_topology`, `teds`, `triple_f1`, and numeric-cell accuracy scorer.
  - `test_table_scorer.py` — Unit tests verifying all 6 table fixtures and HTML parsing edge cases.
- `fetch_dev.py` — Deterministic fetch plan, offline SHA-256 verifier, and optional disjointness checker accepting caller-supplied holdout files (`--holdout-ids-file`, `--ext-manifest`, `--strata-meta`).
- `evaluate_dev.py` — Standalone evaluator for both plain-text categories (`nes_strict_grapheme`, `nes_codepoint`, `word_f1`, `one_minus_cmer`, `nes_ge_90_rate`, `answered_rate`, `loop_cap_rate`) and Category 3 HTML tables (`f1_cell`, `grits_topology`, `teds`, `triple_f1`, `exact_numeric_cell_accuracy`, `nonempty_cell_recall`).
- `test_dev_harness.py` — End-to-end offline test suite verifying manifest integrity, synthetic disjointness checks, prompt hash parity, Unicode conformance, all 6 table fixtures, `fetch_dev.py`, and `evaluate_dev.py`.

## Source archives

Each curated `<source_id>.tar.gz` archive contains ten paired page images and transcriptions. Its `source.json` records the upstream paths, selection rule, licence, and individual file hashes. The manifest's `download_url` identifies the upstream release; the SHA-256 pins identify the **curated** archives. Upstream downloads require the recorded selection and transforms to reproduce those archives. Place curated archives in any local directory and pass `--dest <dir>` to `fetch_dev.py --verify-only`.

| Category | Sources and reference conventions |
| --- | --- |
| 1. Historical print | Mannheim's 1507 *Bambergensis* and 1688 French *La Morale de Confucius*, with [Mannheim ground truth](https://github.com/UB-Mannheim/digi-gt). The reference follows printed text and can omit manuscript additions, facing-page fragments, some folio numbers, and initials. [Image reuse terms](https://digi.bib.uni-mannheim.de/service/) |
| 2. Degraded print and microfilm | Mannheim's 1870s *Reichsanzeiger* microfilm and the Austrian National Library's degraded *Neue Freie Presse* pages from 5 July 1873. The first pack supplies the text for one cropped leaf per frame. The second supplies PAGE XML for the whole image, including small ads and tables on applicable pages. Check column and table reading order before flattening it for scoring. Page 009 has one duplicated line polygon with identical text. [Mannheim ground truth](https://github.com/UB-Mannheim/reichsanzeiger-gt) · [NewsEye release](https://zenodo.org/records/3387369) |
| 3. Tables and ledgers | POPP's Belleville and Chaussée-d'Antin census pages. The slash-delimited row labels start at the surname and omit the address columns. Before scoring, crop to matching columns and convert the labels to HTML. Check the specified left or right leaf for each spread. [POPP dataset](https://github.com/constum-thomas-m/POPP-datasets) |
| 4. Historical handwriting | Bentham and the Greifswald university council minutes. The retained Bentham reference omits a sideways note on `096_098_002`. Use each PAGE file with its paired leaf. The Greifswald reference covers the manuscript body and can omit folio numbers and catchwords. [READ Greifswald release](https://zenodo.org/records/215383) |
| 5. Pre-modern paleography | The scholarly *Flos unde Blankeflos* diplomatic edition (Vu 73) and manually transcribed Notre-Dame chapter register (LL 123). *Flos* uses MUFI characters and omits folio and verse numbering. Establish their scoring representation first. Four images are cropped and the archive records the offset to apply to PAGE coordinates. The upstream PAGE status is `IN_PROGRESS`. LL 123 expands abbreviations, uses `$` for struck text, and supplies some gutter letters. Check the intended order of marginal text. [Flos edition](https://zenodo.org/records/14869908) · [Swedish image rights](https://www.manuscripta.se/ms/101037) · [e-NDP manual reference](https://endp.chartes.psl.eu/endp/ressources) · [Archives nationales reuse terms](https://www.archives-nationales.culture.gouv.fr/quelles-sont-les-modalites-de-reproduction-et-de-reutilisation) |
| 6. Underrepresented languages and scripts | *Sjudub*, a Tundra Nenets epic recorded by Castrén, includes Russian and Swedish glosses. The *Qimin yaoshu* agricultural treatise pairs each right-hand leaf with text extracted from the human-annotated PAGE. Use the supplied leaf-level text for scoring. The original XML spans the spread. The annotations retain some partial fold headings and omit red marks. The pinned FineWeb-2 policy classifies both `yrk_Latn` and `lzh_Hani` below 100 million words. [Samoiedica release](https://zenodo.org/records/5759599) · [CHI-KNOW-PO release](https://zenodo.org/records/14452717) · [Transcriber and review credits](https://github.com/HTR-United/htr-united/blob/master/htr-united.yml) |

## Quickstart

```bash
# 1. Inspect the deterministic fetch plan (no network)
python3 ArchiveOCRBench/dev_harness/fetch_dev.py --dry-run

# 2. Verify strict disjointness against optional caller-supplied holdout files
python3 ArchiveOCRBench/dev_harness/fetch_dev.py --check-disjoint \
  --holdout-ids-file /path/to/holdout_ids.txt \
  --ext-manifest /path/to/holdout_manifest.jsonl \
  --strata-meta /path/to/holdout_clusters.json

# 3. Verify downloaded archive SHA-256 pins (offline)
python3 ArchiveOCRBench/dev_harness/fetch_dev.py --verify-only --strict --dest /path/to/archiveocr-dev-v1.0

# 4. Run evaluation on predictions JSONL
python3 ArchiveOCRBench/dev_harness/evaluate_dev.py --predictions preds.jsonl --json-out report.json

# 5. Run the complete offline harness and scorer test suite
python3 -m unittest discover -s ArchiveOCRBench/dev_harness -p "test_*.py" -v
```
