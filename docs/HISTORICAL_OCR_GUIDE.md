# Reading Historical Sources with AI

Optical character recognition (OCR) gives you searchable text from a scan.
For historical sources, treat that text as a working aid and keep the scan at
hand. How well a reader works depends on the script, date, condition and layout
of the page. A reader that does well on clear print can fail on a faint
letter or a dense register from the same collection.

[ArchiveOCRBench](../ArchiveOCRBench/public/index.html) compares readers across
historical materials. The Archive Processor catalog contained **980 benchmark
groups and 40 managed local reader options on December 29, 2026**; the
failure-mode and script routing guidance below synthesizes **977 active scored
groups** (962 sealed extension groups plus 15 groups from the 895-page public
baseline). The Atlas shows the current benchmark coverage.

## Six errors to look for

1. **Silent modernization.** A reader can turn *publick* into *public*, expand
   an abbreviation, or replace a rare surname with a familiar one. For a
   quotation, check the spelling, punctuation and abbreviations on the scan.
2. **Invented or unfinished text.** On faded ink, bleed-through or a blank
   page, an AI reader can invent a plausible sentence or repeat the same
   phrase until it hits its output limit (see [Local VLM repetition loops and
   reader-switching rescue](#local-vlm-repetition-loops-and-reader-switching-rescue)).
   Check the share of pages that return usable text and inspect suspiciously
   short or repetitive replies.
3. **Mixed-up reading order.** A reader can recognize words but join columns
   from different articles, drop marginal notes, or insert running headers
   into the body (see [Reading-order and convention
   diagnostics](#reading-order-and-convention-diagnostics)). Compare the order
   with the scan and try reading separate regions if the whole-page result
   merges them.
4. **Wrong script or writing direction.** A reader may substitute familiar
   letters or rearrange vertical lines. Look at the letters themselves before
   comparing accuracy across languages. One language can be written in
   several scripts.
5. **Misaligned tables.** A ledger can contain all the right numbers in the
   wrong rows. Follow a name across its entire row and check dates, units and
   amounts. For structured extraction, compare the extracted cells with the
   original table.
6. **Different transcription conventions.** A diplomatic transcription
   preserves the wording and spelling of the original. An edited or normalized
   transcription may expand abbreviations or modernize spelling. Decide which
   you need before judging a reader against an edition.

## Choose a reader in Archive Processor

Use the **Setup Wizard** to identify the language, script, dates and kinds of
pages in your collection. Try the suggested reader on representative pages
before applying it to the full collection.

| Material | What to try |
|---|---|
| Clear Latin-script print or typescript | Start with a built-in local reader such as Indra Tiny for printed Latin or Apple Vision. Check known words and names. |
| Degraded print or mixed handwriting | Pilot a downloaded general-purpose local reader. If local results miss important text and you can send the scans to a provider, compare a cloud reader on the same pages. |
| Newspapers, registers and forms | Try a reader that handles the page layout. Check column order and row alignment before relying on search or extracting data. |
| Historical handwriting or uncommon scripts | Look for a reader tested on the same script, period and kind of writing (see the script boundary table below). A specialist trained on similar material is worth a pilot. Check its licence and whether the reported evaluation used separate pages. |

Indra Tiny is bundled. LightOnOCR-3 4B, OvisOCR3, PaddleOCR-VL 1.8 and full
Indra OCR 1.2 are among the managed local options you can install in the app.
Availability depends on the Mac, the reader's memory needs and any licence terms
for the download. Readers listed in the Atlas as research experiments may
require separate software. Apple Vision is one built-in option among several.

If you choose Gemini, start with Low thinking effort. The Setup Wizard may
offer Medium for difficult historical Hebrew handwriting when you select
**Best accuracy**. Compare both settings on the same pages before using
Medium for the batch. Accuracy and processing limits at that setting are
less well established.

## Local VLM repetition loops and reader-switching rescue

Across 977 scored benchmark groups, **628 groups (64.3%)** fell below 60%
character similarity on at least one evaluated reader family. The reader families
were evaluated on different sets of groups. Among groups tested by frontier
cloud readers, 114 fell below 60% on every frontier family tested on that group.
These groups included pre-modern paleography and cursive hands, damaged or
non-paper supports, complex layouts and marginalia, ultra-low-resource scripts,
and dense multi-column tables.

For **local vision-language models (VLMs)**, the single largest failure mode is
not quiet omission—it is entering an **8,192-token repetition loop**, repeating
a line or phrase until output stops:

- **General local VLMs (hosted GPU extension runs):** LightOnOCR-3 hit the
  8,192-token limit on **17.8%** of pages (1,529 of 8,571; 9.3% in a separate
  1,844-page hosted GPU subset), PaddleOCR-VL-1.6 on **21.2%** (2,783 of
  13,147; Archive Processor ships the newer managed PaddleOCR-VL 1.8 download),
  and OvisOCR3 on **24.7%** (1,919 of 7,754; 16.4% in a separate 1,915-page
  subset).
- **Specialist local VLMs can loop too:** Indic-OCR 0.9B hit the limit on
  **13.0%** of pages (226 of 1,734), CHURRO-3B on **13.8%–19.8%**, and
  Qari-OCR v0.3 2B on **44.7%** (605 of 1,353).
- **Non-VLM local readers never loop (`0%` capped pages):** Indra Tiny, full
  Indra OCR 1.2, Kraken, Honkoku-OCR and Apple Vision (0 of 17,621 extension
  pages) do not enter autoregressive repetition loops. Non-VLM readers fail in
  other ways instead: returning blank text on faint or unsupported pages (4.7%
  of extension pages for Apple Vision) or hitting fixed line-ordering bounds on
  very dense broadsheets (Indra Tiny's 512-line limit).

Of local-VLM groups scoring below 60% character similarity, **78%–93%**
contained capped pages. In pure loop-collapse cases (16–26 groups per general
VLM family), the same model read uncapped pages of the same material at 60%
character similarity or higher—meaning the script itself was readable, and only
the decoding loop ruined the page.

**How to rescue looping pages:**

- **Switch readers rather than shrinking the image.** Rerunning the *same*
  local VLM at half resolution failed to break the loop on **57%–85%** of
  capped pages in rerun tests.
- **Try a second local VLM first on multi-model Macs.** On 259 overlapping
  extension groups, routing capped pages from PaddleOCR-VL or OvisOCR3 to
  LightOnOCR-3 recovered **+4.6 to +4.8 percentage points** overall while
  clearing repetition caps.
- **Use a non-VLM local reader on supported scripts when only one VLM is
  installed.** For printed Latin, Cyrillic, Arabic, Devanagari or Thai, falling
  back from a looping VLM to a non-VLM local reader (such as Indra Tiny or
  Apple Vision) recovers readable text with zero loop risk; if scans may leave
  your Mac, a cloud reader also clears local VLM loops.
- **Pilot on your own Mac.** Hosted GPU runs use 16-bit serving; Mac-local
  quantized models can show different (and sometimes higher) loop rates on
  dense layouts, so inspect output length and repeated lines during your
  five-page pilot.

## Non-Latin script guide: local vs. cloud boundaries

The routing table below summarizes extension-corpus averages across **977
scored groups** (mixing Tier 1 externally verified and Tier 2 unverified human
references; cloud averages include colleague command-line benchmark runs, and
per-family coverage varies because harder collections are routed to cloud
readers more often). Local VLM and specialist numbers come primarily from
hosted GPU runs, so treat them as a starting map and test on your own scans.
*(For Latin-script material—446 extension groups—general local VLMs average
71.7%–76.8% overall and much higher on clear print, while cloud readers average
88.5%–88.9% and help most on historical handwriting, Fraktur/blackletter and
forms.)*

| Routing tier | Scripts (extension groups) | Local reader performance | Cloud performance & practical guidance |
|---|---|---|---|
| **Local generalist or built-in strong** | Modern Cyrillic (56), Devanagari (31), Thai (9) | **Cyrillic:** LightOnOCR-3 81.8%, OvisOCR3 73.4%, Apple Vision 68.1%, PaddleOCR-VL-1.6 65.7%. **Devanagari:** Apple Vision 74.7% (leads Indic-OCR 0.9B 67.4% by +6.0 pp across 28 overlapping printed groups). **Thai:** Apple Vision 70.2%, LightOnOCR-3 62.2%. | Cloud reaches 89.6%–95.4% (Cyrillic), 76.6%–87.3% (Devanagari) and 93.6%–95.8% (Thai). Pilot locally first; move to cloud for cursive hands, dense tables or heavy degradation. |
| **Local viable with a specialist or script-matched VLM** | Non-Devanagari Indic: Kannada (10), Gurmukhi (5), Telugu (11), Gujarati (7), Tamil (13), Bengali (22), Malayalam (10) | Built-in non-VLM readers and OvisOCR3 collapse (1%–29%); LightOnOCR-3 is uneven (73.1%–77.0% on Bengali/Gurmukhi, 56.6%–59.2% on Gujarati/Tamil, under 11% on Kannada/Malayalam/Telugu). Managed specialist **Indic-OCR 0.9B** (`altslate Indic OCR`) reaches **79.5%** Kannada, **78.8%** Gurmukhi, **75.9%** Telugu, **71.2%** Gujarati, **70.3%** Tamil, **60.7%** Bengali and **55.2%** Malayalam (`emem Indic OCR` also scored well in single-group pilots). | Cloud reaches 86.9%–98.1% across these seven scripts. Install an Indic specialist before assuming local OCR cannot read your collection, and watch for repetition loops on numeric arithmetic tables. |
| **Local viable with a specialist or script-matched VLM** | Chinese (19 Han/Classical, 12 Traditional), Japanese (30) | **Chinese:** PaddleOCR-VL-1.6 and OvisOCR3 lead local VLMs on modern print (Paddle beats LightOnOCR-3 by +7.5 pp across 15 overlapping CJK groups; OvisOCR3 averages 68.1% on Traditional Chinese). Vertical columns break horizontal-only readers. **Japanese:** splits sharply by era and layout (see below). | Cloud reaches 66.5%–75.8% on Chinese (higher on modern print, lower on classical vertical spreads) and 77.8%–84.1% on Japanese. |
| **Local mixed; verify carefully** | Arabic script: Arabic, Persian, Ottoman, Ajami (99); Tibetan (14) | **Arabic script:** Apple Vision 56.9%, LightOnOCR-3 48.0%, PaddleOCR-VL-1.6 36.2%, OvisOCR3 31.5%. **Avoid Qari-OCR v0.3 2B** as an Arabic default: it averaged **25.4%** (73 of 76 groups below 60%, 44.7% capped pages). **Tibetan:** general local readers fail (3.0%–32.7%); managed specialist **BDRC Tibetan OCR** reached **94.0%** in a two-group hosted GPU pilot (small sample—pilot first). | Cloud averages 75.3%–75.5% on Arabic script (dropping sharply on cursive correspondence and Ajami manuscripts) and 66.5% on Tibetan. |
| **Cloud often needed** | Odia (5), Hebrew & Yiddish (36), Greek (36), Armenian (12), Sinhala (4), Ethiopic (4), Historical Korean/Hangul (10), Early Cyrillic (6) | General local readers collapse (under 30% on almost every script here). Even Indic specialists struggle on **Odia** (Indic-OCR 0.9B 40.3%, four of five groups below 60%), and Surya Fidel averaged 19.5% across 3 Ethiopic groups. Matched historical **Kraken** packs can read specific baseline hands (e.g., 63.2% on 16th-century Greek minuscule), and CPU readers show useful results on some [Hebrew and Yiddish print](#hebrew-and-yiddish-print-on-a-mac). | Cloud reaches 96.3%–98.3% (Sinhala), 73.2%–88.3% (Odia), 78.1% (Armenian), 70.7%–80.7% (Ethiopic), 58.4%–75.7% (Greek), 66.6%–67.3% (Hebrew/Yiddish), 55.3%–58.5% (early Cyrillic) and 41.8%–52.6% (historical Hangul). |
| **Cloud required; inspect script fidelity** | Coptic (9), Georgian (4), Syriac (6) | Local readers collapse (2%–11%; Coptic Calamari averaged 11.1% across 9 groups). | Cloud is mixed: 43.8%–83.1% on Coptic, 45.3% on Georgian and 28.6%–41.4% on Syriac. On Coptic, inspect the actual letters—even cloud models occasionally substitute visually similar Greek or Cyrillic codepoints. |
| **Universal frontier wall (human reading)** | Aksara Jawa (Javanese script), Balinese palm-leaf (*lontar*), and ultra-low-resource scripts or damaged non-paper supports (e.g., Newar, Old Turkic, Ogham, ancient papyri, incised birchbark, incantation bowls) | Every tested local family collapses (0%–20%). | Every tested frontier cloud family also collapses (typically 0%–29%). Plan for human transcription. Watch for **fluent-script hallucination**: Gemini can emit full-length, script-consistent text with near-zero accuracy and no `[illegible]` markers, whereas GPT-6.2 Sol more often flags unreadable passages `[illegible]`. |

### Hebrew and Yiddish print on a Mac

For Yiddish print or typescript, try Tesseract with its `yid` model
(`tessdata_best`) on a few representative scans. Its Mac CPU test averaged
**78.80% character similarity** across four equally weighted Tier 1 groups
(107 pages), with group scores from 59.85% to 92.64%. PaddleOCR-Hebrew
averaged **72.37%** on the same pages and scored lower in all four groups.
On a separate 35-page Tier 1 Hebrew print group, Pleias-OCR reached
**80.95%**, Tesseract `heb` **75.02%** and PaddleOCR-Hebrew **65.78%**. All
three were tested outside Archive Processor.

Inspect column order and vowel marks before relying on the output. Tesseract
loses much of its score on some pointed Hebrew pages in the marks themselves,
and PaddleOCR-Hebrew omits them. Neither reads historical Hebrew handwriting
usefully (**21.85%** and **16.64%** on a 12-page Tier 2 group). Try a separate
reader for cursive material and check the results against the scans.

### Historical vs. modern Japanese print

Japanese sources cannot be routed by language alone because pre-modern vertical
books and modern horizontal print behave like opposite worlds for local OCR:

- **Edo-period vertical woodblock print and *kuzushiji* manuscripts:** General
  local VLMs struggle badly, and even frontier cloud models can lag on dense
  cursive or heavily glossed woodblock pages. The managed specialist
  **Honkoku-OCR** (`Honkoku Kuzushiji OCR`, `0%` capped pages) is built for
  vertical historical Japanese: in hosted GPU tests it reached **90.4%** on a
  12-page Tier 1 Edo woodblock print group where LightOnOCR-3 scored 14.3%, and
  **68.4%** on a 13-page Tier 1 medieval Japanese manuscript group where
  general local VLMs scored 9.6%–22.9% and Gemini scored 28.6% (colleague
  command-line run).
- **Postwar and modern horizontal Japanese print:** Vertical-trained
  Honkoku-OCR collapses on horizontal pages (**8.2%–27.4%** across 10-page
  Tier 1 groups), whereas general local VLMs (**86.4%–89.6%**) and built-in
  non-VLM readers (**92.1%**) read modern horizontal Japanese cleanly.
- **Mixed vertical-and-horizontal editions:** Modern scholarly editions that
  mix vertical main text with horizontal commentary trip Honkoku-OCR's reading
  order (18.2% character similarity despite 81.9% word F1 on a 12-page Tier 1
  group); frontier cloud models handle mixed direction far better (92.0% on
  Gemini in a colleague command-line run).

Across eight Japanese groups evaluated by both readers, a rule that routed
historical vertical woodblock and *kuzushiji* to Honkoku-OCR and modern
horizontal print to LightOn scored **85.37% strict character similarity**.
The paired gains were **25.45 percentage points** over LightOn (95% CI
7.35–49.97) and **24.03 points** over Honkoku-OCR (95% CI 5.51–46.24).
The routing rule was chosen after examining those same groups. Its performance
on fresh groups remains untested.

## Reading-order and convention diagnostics

Use the gap between **word F1** (order-independent word overlap) and
**character similarity** (sequence-sensitive normalized edit similarity, or
NES) to diagnose *why* a page looks poor before switching models:

- **High word F1 with low character similarity (`word F1 − character similarity
  ≥ 15 percentage points`, especially word F1 ≥ 65% while character similarity
  is below 60%):** The reader is recognizing the words accurately but **scrambling
  their sequence**. Across the benchmark corpus this pattern accounted for 41
  Apple Vision groups (28 with word F1 ≥ 65%), 18 Gemini groups, 16
  PaddleOCR-VL groups, 12 LightOnOCR-3 groups, 7 OvisOCR3 groups, 5 GPT-6.2 Sol
  groups, and dense broadsheets where Indra Tiny hit its 512-line ordering
  limit (35.6% character similarity despite 91.0% word F1 on the 15-page public
  baseline newspaper group).
  - *Multi-column newspapers and periodicals:* Switch to layout/region reading
    rather than whole-page transcription.
  - *Un-split two-page manuscript openings:* Split landscape spreads into
    single pages before OCR; benchmark comparisons showed roughly a 9
    percentage point reading-order penalty on un-split spreads.
  - *Parallel bilingual columns, wordlists and tables:* Verify whether the
    reader serialized column-by-column or row-by-row. Even structured local
    table extractors (such as Granite Docling V2 2B and full Indra OCR 1.2)
    struggled to place merged multi-row/multi-column cells (`rowspan`/`colspan`)
    accurately in high-span table tests, so verify dense ledgers against the
    scan.
  - *Marginalia, glosses and scholia:* Dense side-margin apparatus depresses
    whole-page sequence accuracy even for frontier cloud readers (68.1% mean
    across marginalia groups); read margin notes separately when placement
    matters.
- **High character similarity with low space-delimited word F1:** On scripts
  that do not put spaces between words—such as Thai, Burmese, Coptic, Old
  Church Slavonic *scriptio continua*, or traditional unspaced Ethiopic
  word-separators—a low word F1 score reflects word-segmentation conventions
  rather than misread letters. Similarly, differences in vocalization marks,
  historical diacritics or abbreviation expansion can shift strict character
  similarity by **7–18 percentage points** without meaning the reader misread
  the base letters.

## Copyright-filter refusals on historical works

Cloud safety filters occasionally block **out-of-copyright** historical
material whose text has been digitized online (early modern print, 19th-century
letters, and 20th-century typescripts):

- Across the extension benchmark, **Gemini** triggered **171+ confirmed
  copyright or recitation refusals** across historical works from as early as
  the 16th century. On heavily affected groups, Gemini read the unrefused
  pages at **87%–98%** character similarity while refusals pulled whole-group
  completeness down to **7.5%–48.2%**.
- **Retrying Gemini rarely clears a recitation block.** By contrast, **Claude
  Sonnet 5.6** (0 refusals), **GPT-6.2 Sol** (0 refusals) and **local VLMs**
  (0 refusals, scoring **86.8%–96.7%** on refused historical print and letter
  groups) transcribed those pages cleanly.
- **Configure a fallback reader in Archive Processor:** Archive Processor
  detects Gemini recitation and block refusals instead of silently saving blank
  pages. On direct-API Gemini runs, it automatically routes a refused page to a
  second configured provider (Claude, OpenRouter, OpenAI or Mistral). On
  subscription command-line Gemini runs, it falls back across other installed
  subscription tools (Claude or Codex), configured API keys, or—when no second
  cloud route exists—an installed managed local reader. If you run Gemini with
  no second reader configured, refused pages are marked failed so you can
  re-read them with a local VLM or another cloud provider.

## What the benchmark examples tell you

The examples below give aggregate results by material type. The Atlas publishes
the documented 895-page baseline separately from the sealed extension tests.
Extension source identities, scans and reference transcriptions stay sealed.

**Character similarity** (normalized edit similarity, or NES) compares
characters in sequence. **Word F1** measures word overlap regardless of order.
A high word score alongside low character similarity flags a reading-order
problem (see [Reading-order and convention
diagnostics](#reading-order-and-convention-diagnostics)), and a high character
score can still miss names or terms you want to search for.

**Tier 1** uses an externally verified human reference. **Tier 2** uses a
human-prepared reference without independent verification, so treat the
scores with extra caution. A **specimen** has fewer than ten pages and
illustrates a particular case. Specimens are excluded from averages that
require at least ten pages per group.

| Material and reference | Measured result | What to check on your scans |
|---|---|---|
| Multi-column Indonesian newspapers, 40 pages, Tier 1 | GPT-6.2 Sol at Low effort, run through a subscription, reached 86.38% word F1 and 35.60% character similarity. | Check the sequence of articles and where each one ends. |
| Gujarati book print, 40 pages and a separate 12-page group, both Tier 1 | altslate Indic OCR (Indic-OCR 0.9B) reached 89.99% and 85.27% character similarity in hosted GPU tests. Archive Processor offers this reader as a managed local download. | Try the local reader on your own typesetting and scan quality. Its Mac performance may differ from the hosted tests. |
| Javanese in the Latin alphabet, 13 pages, Tier 1 | LightOnOCR-3 reached 95.75% character similarity on a hosted GPU. | Confirm the script before applying the result to other Javanese material. |
| Javanese in Aksara Jawa, 40 pages, Tier 1 | On this group GPT-6.2 Sol at Low effort, run through a subscription, scored 5.89% character similarity. The built-in Apple Vision reader scored 2.20%. | Inspect whether the reader produces Javanese letters and plan for human reading when it fails. |
| Jawi manuscript, 10 pages, Tier 2 | PaddleOCR-VL 1.6 reached the output limit on eight pages in a hosted GPU run. A separate Qari OCR pilot on three pages from this group hit its 8,192-token output limit on all three and stopped before the full run. | Check completeness before relying on a reader's apparent fluency. The three-page pilot is a diagnostic, outside the benchmark averages. |
| Thai historical material, six-page specimen, Tier 2 | Gemini Helium at Low effort reached 94.65% character similarity and 28.63% word F1. A colleague ran the benchmark through a command-line tool with the Archive Processor setup prompt. | Check word spacing and search on a larger sample before choosing a reader. |

Benchmarks run by colleagues through a command-line tool are labelled as such.
They measure model output under the stated prompt and settings. Reference
quality is assessed separately. Check which reader and run setting produced an
Atlas result before using it to choose a reader in the app.

## Verify the text before using it

1. **Pilot five pages.** Choose one easy page, two typical pages and two hard
   pages. Review them side by side with their scans in Archive Reader.
2. **Preserve your originals.** Leave **Keep untouched originals** enabled
   in Archive Processor so you can revisit or re-read the scans later.
3. **Verify details that matter to your research.** Check names, dates,
   quotations and figures against the scan. Include words you expect to
   find when you test search.
4. **Keep the page link.** Copy it from Archive Reader into Archive Notebook
   so you can return to the original image when you use a quotation or figure.
