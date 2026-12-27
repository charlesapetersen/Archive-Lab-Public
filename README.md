# Archive Lab

Three native macOS apps for turning shelves of historical documents into a searchable, readable,
triageable archive you can take notes from — built for historians and archivists working through tens
of thousands of scanned pages.

| App | Role | Does |
|-----|------|------|
| **Archive Processor** | *Capture · OCR · Tag* | Import scans or capture with the Android and iPhone companions, or switch to **Scanned PDFs** mode for books and articles headed for Zotero. Read pages with Apple Vision, downloadable models on your Mac, or a cloud model using your own key. File searchable or image-plus-text PDFs with `.archivesuite.json` catalogue companions (or clean standalone searchable PDFs / extracted text in Scanned PDFs mode). |
| **Archive Reader** | *Find · Read · Triage* | Browse PDFs directly from your archive folder. Search OCR text, filter by subject or date, read the scan alongside its text, and update catalogue fields such as quality and read state. |
| **Archive Notebook** | *Note · Extract · Cite* | Provenance-first Markdown note-taking (`.archivenotes` libraries backed by a local SQLite FTS5 index) from the documents you read: notes and extracts keep **durable links** back to the exact source page (surviving moves), Zotero references, folders, smart folders, replication, and full-text search. |

Each app runs on its own or together as a suite. Processor files each archival PDF alongside a
`.archivesuite.json` catalogue companion holding its subjects, dates, and archive fields; Reader
edits those fields in the companion; Notebook cites exact source pages via Reader’s durable links
while storing note metadata in Markdown. Keep each PDF and its `.archivesuite.json` file together
when copying or backing up an archive.

## Install

The macOS apps require an **Apple silicon Mac (M1 or later)** with **macOS 14 Sonoma or later**.
Public downloads are distributed via the
[Releases page](https://github.com/charlesapetersen/Archive-Lab-Public/releases).

- **Mac.** Open the Apple-notarized Archive Lab DMG and drag **Archive Processor**, **Archive
  Reader**, and **Archive Notebook** to **Applications**. Each app’s third-party notices are under
  `Contents/Resources/ThirdParty` inside its package.
- **Android.** On an Android 8.0 or later phone, install the signed Archive Capture APK attached to
  the release.
- **iPhone.** On an iPhone running iOS 17 or later, install Archive Capture through the release’s
  TestFlight invitation.

In any macOS app, choose **Help ▸ Check for Updates…** to check on demand for a newer public release.
The check sends a plain public GitHub request with no account, cookies, or installed version.

## Documentation

- [Five-minute Quick Start](docs/QUICK_START.md) — uses a small Library of Congress sample
  ([`docs/sample-mini-archive.zip`](docs/sample-mini-archive.zip)) to create a searchable PDF, open
  it in Reader, and cite it in Notebook.
- [Reading Historical Sources with AI](docs/HISTORICAL_OCR_GUIDE.md) — guidance for choosing an OCR
  reader for historical print, handwriting, newspapers, tables, and non-Latin scripts.
- [Archive Processor Reference](ArchiveProcessor/REFERENCE.md) — settings handbook, advisor rules,
  reading figures, image correction, local model benchmarks, document-break figures, dates and names,
  and processing stages.

## ArchiveOCRBench

This public repository hosts three evaluation artifacts for **ArchiveOCRBench** and
**`ArchiveOCR-Index v1.0`**:

### 1. Public Aggregate Benchmark Site (`ArchiveOCRBench/public/`)

Static HTML site reporting aggregate measurements and selected openly licensed visual sample
previews (no private evaluation corpus images or transcripts):

- [Study I: Reading-Room Photographs](ArchiveOCRBench/public/index.html)
- [Study II: Global Scripts & Eras (Breadth Reading Study)](ArchiveOCRBench/public/global.html)
- [Study III: 15-Collection Model Comparison](ArchiveOCRBench/public/collections.html)
- [Appendix: Specialized Studies](ArchiveOCRBench/public/appendix.html)

### 2. Open Validation Harness (`ArchiveOCR-Dev v1.0`)

[`ArchiveOCRBench/dev_harness/`](ArchiveOCRBench/dev_harness/README.md) is a standalone,
stdlib-only public validation pack for **`ArchiveOCR-Index v1.0`**:

- **120-page dev manifest** (`dev_manifest.json`): 2 independent openly licensed sources × 10 pages
  across all 6 document categories (Historical Print & Complex Layout, Degraded & Microfilm Sources,
  Tables & Ledgers, Historical Handwriting & Cursive, Pre-Modern Paleography, and Underrepresented
  Languages & Scripts). Strictly CC0, CC-BY, or Public Domain sources with SHA-256 archive pins.
- **Frozen canonical prompts** (`canonical_prompts.json`): immutable plain-text and restricted-HTML
  table prompt bundles and SHA-256 hashes.
- **Conformance fixtures** (`unicode_fixtures.json`, `table_fixtures.json`): portable Unicode
  normalization / grapheme-cluster NES tests and all 6 mandatory numerical table-scoring fixtures.
- **Standalone fetch & evaluation tools** (`fetch_dev.py`, `evaluate_dev.py`, `scoring/`): zero
  external dependencies required (optional `regex` used automatically if installed).

Run the complete offline test suite from the repository root:

```bash
python3 -m unittest discover -s ArchiveOCRBench/dev_harness -p "test_*.py" -v
```

### 3. Contamination-Control Architecture (`ArchiveOCR-Index v1.0`)

To preserve evaluation integrity against training-data contamination and benchmark overfitting:

- **Offline evaluation & rotation bank.** The exact frozen `ArchiveOCR-Index v1.0` evaluation
  manifest and the private validation/rotation bank are stored strictly offline outside this public
  repository. Neither holds source overlaps with `ArchiveOCR-Dev v1.0`.
- **Published SHA-256 freeze digests.** Cryptographic SHA-256 digests of the frozen evaluation
  manifest, canonical prompt contract, and curated validation archives are recorded at freeze time
  for independent integrity verification without disclosing holdout identities.
- **Confidential reviewer access.** Full manifest details and evaluation artifacts are available
  under confidentiality to **Epoch Benchmark Reviews / ECI** reviewers for independent verification
  and audit.
- **Optional disjointness checks.** `ArchiveOCRBench/dev_harness/fetch_dev.py` accepts
  caller-supplied holdout lists (`--holdout-ids-file`, `--ext-manifest`, `--strata-meta`) so
  evaluators can verify strict work, URL, cluster, and SHA-256 disjointness locally without
  embedding private identifiers in the public harness.

## Repository layout

```
Archive-Lab-Public/
├── README.md                         ← you are here
├── docs/
│   ├── QUICK_START.md                ← five-minute walkthrough
│   ├── HISTORICAL_OCR_GUIDE.md       ← choosing a reader for historical sources
│   └── sample-mini-archive.zip       ← Library of Congress practice sample
├── ArchiveProcessor/
│   └── REFERENCE.md                  ← Archive Processor handbook & reference
└── ArchiveOCRBench/
    ├── public/                       ← static aggregate benchmark site
    └── dev_harness/                  ← standalone ArchiveOCR-Dev v1.0 harness
        ├── README.md
        ├── dev_manifest.json
        ├── canonical_prompts.json
        ├── unicode_fixtures.json
        ├── table_fixtures.json
        ├── fetch_dev.py
        ├── evaluate_dev.py
        ├── test_dev_harness.py
        └── scoring/                  ← stdlib-only prompt contract & table scorer
            ├── __init__.py
            ├── prompt_contract.py
            ├── table_scorer.py
            └── test_table_scorer.py
```

## Notes

This repository contains public documentation, release information, the aggregate benchmark site, and
the open `ArchiveOCR-Dev v1.0` validation harness. Keep working archives and Notes libraries on a
local disk and back them up together with their `.archivesuite.json` companion files.
