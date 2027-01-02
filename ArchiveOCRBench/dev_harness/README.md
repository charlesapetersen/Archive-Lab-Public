# ArchiveOCR-Dev v1.0 — Public Validation Harness

Validation harness for **`ArchiveOCR-Index v1.0`** using CC0, CC BY and public-domain sources.

All scoring modules live in [`scoring/`](scoring/prompt_contract.py) and require only the Python standard library.

## Contents

- `dev_manifest.json` — 120-page dev manifest (2 independent openly licensed sources × 10 pages per category across all 6 document categories).
  - **POPP** (`constum-thomas-m/POPP-datasets`, CC-BY 4.0) is reserved strictly for **Category 3 (`3_tables_ledgers`) Public Dev only**.
  - Each source has a SHA-256 pin for its curated archive and ten selected page IDs. Disjointness checks accept optional offline holdout lists (`--holdout-ids-file`, `--ext-manifest`, `--strata-meta`).
- `canonical_prompts.json` — Frozen snapshot of `plain_text` and `html_table` canonical prompts and SHA-256 hashes from `scoring/prompt_contract.py`.
- `unicode_fixtures.json` — Portable Unicode conformance suite (NFC/NFD, stacked diacritics, Greek polytonic, Hebrew nikud, bidi control stripping, long-`ſ`/ligatures, quote/dash folding, line-wrap hyphens, CJK tokenization, Turkish `İ`, `[illegible]`, and refusal edge cases).
- `table_fixtures.json` — All 6 mandatory numerical table fixtures for the table scorer specification (`empty_grid = 0.000`, `row_omitted = 38/39`, `adjacent_columns_swapped = 0.875`, `equivalent_html = 1.000`, `hallucinated_blanks` penalized, `spans_ditto_multitable` deterministic).
- `fetch_dev.py` — Deterministic upstream reconstruction (`--reconstruct`), offline SHA-256 verification (`--verify-only`, supporting both reconstructed page directories and curated archives), and fail-closed strict disjointness checker against the holdout manifests (`--check-disjoint`).
- `evaluate_dev.py` — Exact standalone evaluator for both plain-text categories (`nes_strict_grapheme`, `nes_codepoint`, `word_f1`, `one_minus_cmer`, `nes_ge_90_rate`, `answered_rate`, `loop_cap_rate`) and Category 3 HTML tables (`f1_cell`, `grits_topology`, `teds`, `triple_f1`, `exact_numeric_cell_accuracy`, `nonempty_cell_recall`). Category metrics give each source cluster equal weight after averaging its applicable pages. Table exports preserve annotated headers in Cell JSON. References produced before header flags were serialized retain the first-row default until their pinned originals are re-exported. Explicit provider caps and refusals score zero across output modes.
- `test_dev_harness.py` — End-to-end offline test suite verifying manifest integrity, disjointness, prompt hash parity, Unicode conformance, all 6 table fixtures, `fetch_dev.py`, and `evaluate_dev.py`.

## Source archives

By default, `fetch_dev.py` stages and verifies curated archives under `./archiveocr-dev-v1.0/` (override with `--dest <dir>`). Each source entry in `dev_manifest.json` now pins both its upstream archive digests (`upstream_archives`) and every promised page's individual output files (`pages`, including direct Mannheim `digi.bib.uni-mannheim.de` / `ub-backup.bib.uni-mannheim.de` scan URLs and commit-pinned GitHub raw XML URLs with exact SHA-256 hashes), so `fetch_dev.py --reconstruct` reproduces the exact pages directly from pinned upstream URLs without relying on pre-curated tarballs.

| Category | Sources and reference conventions |
| --- | --- |
| 1. Historical print | Mannheim's 1507 *Bambergensis* and 1688 French *La Morale de Confucius*, with [Mannheim ground truth](https://github.com/UB-Mannheim/digi-gt). The reference follows printed text and can omit manuscript additions, facing-page fragments, some folio numbers, and initials. [Image reuse terms](https://digi.bib.uni-mannheim.de/service/) |
| 2. Degraded print and microfilm | Mannheim's 1870s *Reichsanzeiger* microfilm and the Austrian National Library's degraded *Neue Freie Presse* pages from 5 July 1873. The first pack supplies the text for one cropped leaf per frame. The second supplies PAGE XML for the whole image, including small ads and tables on applicable pages. Check column and table reading order before flattening it for scoring. Page 009 has one duplicated line polygon with identical text. [Mannheim ground truth](https://github.com/UB-Mannheim/reichsanzeiger-gt) · [NewsEye release](https://zenodo.org/records/3387369) |
| 3. Tables and ledgers | POPP's Belleville and Chaussée-d'Antin census pages. The slash-delimited row labels start at the surname and omit the address columns. Before scoring, crop to matching columns and convert the labels to HTML. Check the specified left or right leaf for each spread. [POPP dataset](https://github.com/constum-thomas-m/POPP-datasets) |
| 4. Historical handwriting | Bentham and the Greifswald university council minutes. The retained Bentham reference omits a sideways note on `096_098_002`. Use each PAGE file with its paired leaf. The Greifswald reference covers the manuscript body and can omit folio numbers and catchwords. [READ Greifswald release](https://zenodo.org/records/215383) |
| 5. Pre-modern paleography | The scholarly *Flos unde Blankeflos* diplomatic edition (Vu 73) and manually transcribed Notre-Dame chapter register (LL 123). *Flos* uses MUFI characters and omits folio and verse numbering. Establish their scoring representation first. Four images are cropped and the archive records the offset to apply to PAGE coordinates. The upstream PAGE status is `IN_PROGRESS`. The LL 123 reference expands abbreviations, retains struck text delimited by `$`, and supplies some gutter letters. Keep the retained PAGE XML sequence. The regions have no audited marginalia types or placement, so the prompt omits freestanding side notes. [Flos edition](https://zenodo.org/records/14869908) · [Swedish image rights](https://www.manuscripta.se/ms/101037) · [e-NDP manual reference](https://endp.chartes.psl.eu/endp/ressources) · [Archives nationales reuse terms](https://www.archives-nationales.culture.gouv.fr/quelles-sont-les-modalites-de-reproduction-et-de-reutilisation) |
| 6. Underrepresented languages and scripts | *Sjudub*, a Tundra Nenets epic recorded by Castrén, includes Russian and Swedish glosses. The *Qimin yaoshu* agricultural treatise pairs each right-hand leaf with text extracted from the human-annotated PAGE. Use the supplied leaf-level text for scoring. The original XML spans the spread. The annotations retain some partial fold headings and omit red marks. The pinned FineWeb-2 policy classifies both `yrk_Latn` and `lzh_Hani` below 100 million words. [Samoiedica release](https://zenodo.org/records/5759599) · [CHI-KNOW-PO release](https://zenodo.org/records/14452717) · [Transcriber and review credits](https://github.com/HTR-United/htr-united/blob/master/htr-united.yml) |

## Quickstart

```bash
# 1. Inspect the deterministic upstream reconstruction plan (no network)
python3 ArchiveOCRBench/dev_harness/fetch_dev.py --dry-run

# 2. Verify strict disjointness against holdout manifests (fails closed if absent)
python3 ArchiveOCRBench/dev_harness/fetch_dev.py --check-disjoint

# 3. Reconstruct promised Dev pages directly from pinned upstream URLs & hashes
python3 ArchiveOCRBench/dev_harness/fetch_dev.py --reconstruct --dest ./archiveocr-dev-v1.0

# 4. Verify reconstructed page directories or curated archive SHA-256 pins (offline)
python3 ArchiveOCRBench/dev_harness/fetch_dev.py --verify-only --strict --dest ./archiveocr-dev-v1.0

# 4. Run evaluation on predictions JSONL
python3 ArchiveOCRBench/dev_harness/evaluate_dev.py --predictions preds.jsonl --json-out report.json

# 5. Run the complete offline harness test suite
python3 -m unittest ArchiveOCRBench/dev_harness/test_dev_harness.py -v
```

## Contamination control

Frozen evaluation manifests and private validation/rotation pools are stored strictly offline.
Only aggregate results and freeze SHA-256 digests are published in this repository, with
confidential evaluator access arranged separately for Epoch Benchmark Reviews.
