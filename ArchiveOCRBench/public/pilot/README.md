# ArchiveOCR-Index v1.0 — Pilot Scoring Report

> Interactive HTML dashboard: [index.html](index.html) · JSON data: [pilot-results.json](pilot-results.json) · Historian Atlas: [../index.html](../index.html)

**Status:** Draft Pilot Snapshot (updated 2026-12-31 — **9 models scored across 3 cohorts**; 6 Sherlock H100 jobs & Colab specialist packs in flight; January Gateway Wave 2 queued).  
**Spend:** **`$0.00` personal cash** (December Stanford AI API Gateway PTA exhausted cleanly at `$50.07 / $50.00`; Sherlock L40S & Apple Vision at `$0`).

## Pilot Trust Checks

- **Frozen Main Set:** `1,330` pages (`133` source clusters: `105` Sealed / `1,050p` + `28` `ArchiveOCR-Open v1.0` / `280p`), `7` categories, `27` scripts.
- **Layer A Human Audit:** **`0 / 70` material defects** (`4.19%` Clopper–Pearson 95% upper bound; receipt `layer-a-audit-v1.json`).
- **CHURRO-DS Contamination Audit:** **`0 / 133`** clusters exposed (SHA-256, perceptual, and passage checked).
- **Open Harness Gold Parity:** **`1.000`** across `lmms-eval`, Stanford CRFM `VHELM`, and UK AISI `Inspect AI`.
- **Same-Source Floors:** Sealed primary **`21.76%`** (`Frontier-6: 21.62%`); Open primary **`19.99%`**.

## Leaderboard (`Sealed 1,050p` & `ArchiveOCR-Open 280p`)

| Model | Cohort | Sealed Primary | 95% Boot CI | Common 979p | Frontier-6 | Pass@90 / @95 | Open Primary | Sealed Miss / Cap |
|---|---|---:|---:|---:|---:|---:|---:|---:|
| **Gemini 3.7 Flash** | Proprietary API | **57.05%** | [51.8, 62.7] | 56.09% | 53.79% | 25.0% / 14.6% | **64.61%** | 0 miss / 13 cap |
| **Claude Sonnet 5.5** | Proprietary API | **53.68%** | [48.2, 59.7] | 52.35% | 49.97% | 23.5% / 14.1% | **60.26%** | 0 miss / 1 cap |
| **GPT-5.4** | Proprietary API | **41.84%** | [36.7, 47.5] | 41.06% | 38.65% | 8.5% / 4.4% | **53.43%** | 0 miss / 2 cap |
| **Qwen3.5-9B** | Open-Weight VLM (Sherlock) | **34.34%** | [28.8, 40.1] | — | 31.39% | 9.3% / 5.2% | **46.88%** | 0 miss / 414 cap |
| **Gemma 4 31B IT** | Open-Weight VLM (Sherlock) | **33.10%** | [28.4, 38.3] | — | 33.01% | 3.6% / 2.0% | **32.55%** | 0 miss / 299 cap |
| **Qwen3-VL-8B-Instruct** | Open-Weight VLM (Sherlock) | **29.19%** | [23.6, 35.2] | — | 27.08% | 8.1% / 4.5% | **44.80%** | 0 miss / 440 cap |
| **GPT-5.6-Luna (min, 979p Sealed)** | Proprietary API | **28.34%** | [23.2, 33.9] | 30.62% | 24.77% | 5.5% / 2.8% | **33.23%** | 71 miss / 34 cap |
| **Apple Vision (rev 3)** | OCR Specialist | **19.62%** | [15.1, 24.4] | — | 17.10% | 1.4% / 0.1% | **20.73%** | 0 miss / 0 cap |
| **Gemma 4 12B IT** | Open-Weight VLM (Sherlock) | **11.86%** | [8.7, 15.2] | — | 12.36% | 0.9% / 0.1% | **10.10%** | 0 miss / 732 cap |

## Clean Private Validation (`v1.0.1` — `14` Clusters / `140` Pages, Cats 1–7)

Zero Git exposure, zero CHURRO-DS overlap, `140/140` unique alignment-verified images (SHA-256 `d5360bd637eae8aa123651d5e1cfafcda6764a49b1456bf012f053a114851e42`).

| Model | Primary (7-Cat) | Frontier-6 | 95% Boot CI | Cat 3 Table F1 |
|---|---:|---:|---:|---:|
| **claude-sonnet-5-5** | **81.62%** | 80.87% | [74.2, 89.4] | 79.7% |
| **gemini-3.7-flash** | **80.43%** | 79.46% | [72.8, 88.6] | 84.7% |
| **gpt-5.4** | **77.38%** | 76.21% | [69.0, 86.0] | 77.8% |

---

## Verified-Open Sample Gallery (`ArchiveOCR-Open v1.0`)

Two distinct dual-open-licensed archival clusters per category (`14` pages across `Latn`, `Arab`, `Jpan`, `Armn`, `Grek`, `Newa`, and `Glag`; all `14` images explicitly verified openly redistributable):

| Preview | Category · Script · Era | License | Source Cluster | Ground-Truth Excerpt |
|---|---|---|---|---|
| <img src="open-samples/cat1_a.jpg" width="130" alt="it-wikisource-gazzetta-musicale-1842"> | **Cat 1** · `Latn` · `1750_1900` | `PDM / CC-BY-SA-4.0` | `it-wikisource-gazzetta-musicale-1842` | — 2 — il cielo quali lezioni!) si succedono e si accavallano le une sulle altre con una specie di febbrile sollecitudine… |
| <img src="open-samples/cat1_b.jpg" width="130" alt="ar-al-muqtabas-1906"> | **Cat 1** · `Arab` · `1900_present` | `CC-BY-SA-4.0` | `ar-al-muqtabas-1906` | ذلك إلا بصيرة في نشرها، وجدالاً للمعاند فيها، الى أن مضي لسبيله. وأكثر معايبه زعموا عند المنصف له، جهله بسياسة العلم الت… |
| <img src="open-samples/cat2_a.jpg" width="130" alt="indonesia-merdeka"> | **Cat 2** · `Latn` · `1900_present` | `CC-BY-4.0` | `indonesia-merdeka` | Anak Jang Ber-Dwi Kelamin Di daerah Tjamba Sulawesi Selatan baru2 ini diketahui adanja seorang anak adjaib dimana padanj… |
| <img src="open-samples/cat2_b.jpg" width="130" alt="ja-shoso-zatsuwa-najda"> | **Cat 2** · `Jpan` · `1750_1900` | `Public Domain` | `ja-shoso-zatsuwa-najda` | 蕉窓雜話初編 東郭和田先生燕語 門人筆記 毉タル者ヨク心ヲ用ル寸ハ事々物々ノ中自然ト我道ノ 法則ト思合スベキコトヲ寓スル者アリ近來宋畫ノ鶴ヲ得 テ壁間ニカケオキ毎々見且ツ巧者ノ人ニ其畫法ノ能キ マリタルコトヲ聞又傍ラ飛鳥井家ニ畜レタル生タル… |
| <img src="open-samples/cat3_a.jpg" width="130" alt="n952"> | **Cat 3** · `Latn` · `1750_1900` | `CC-BY-4.0` | `n952` | [Structured HTML <table> — DEPCHA Wheaton Daybook ledger, row/column cell grid ground truth]… |
| <img src="open-samples/cat3_b.jpg" width="130" alt="2012"> | **Cat 3** · `Armn` · `1900_present` | `CC-BY-SA-4.0` | `2012` | [Structured HTML <table> — Armenian Encyclopedia tabular page, row/column cell grid ground truth]… |
| <img src="open-samples/cat4_a.jpg" width="130" alt="na-gold-coast"> | **Cat 4** · `Latn` · `1750_1900` | `CC-BY-4.0` | `na-gold-coast` | Copia Auth: 429. Wel Edele Groot Agtbare Heer: Mijn Heer UWelEdeleGroot Agtbares Seer geEer„ de Circulaire Van den 22=st… |
| <img src="open-samples/cat4_b.jpg" width="130" alt="meiji-gakuin-ibuka-diary"> | **Cat 4** · `Jpan` · `1900_present` | `CC-BY-4.0` | `meiji-gakuin-ibuka-diary` | 連日稀ナル晴天ナリ。 午後、散歩カタガタ麻布十番ニ往キ、青柳ニテ長鉾ノ毛筆ヲ買フ。是レ秋葉氏ノ推薦ニ因ル。… |
| <img src="open-samples/cat5_a.jpg" width="130" alt="bbaw-enhg-water-damaged-21438740"> | **Cat 5** · `Latn` · `1000_1500` | `CC-BY-4.0` | `bbaw-enhg-water-damaged-21438740` | 199 Ain freyhaitbrief Wir Albrecht ꝛc' Bekennen das fur vns kom vnſer lieber getꝛewr Gꝛeiſink#er vnd gab vns ʒu erkennen… |
| <img src="open-samples/cat5_b.jpg" width="130" alt="el-kb-edonvar-12"> | **Cat 5** · `Grek` · `1000_1500` | `PDM / CC-BY-SA-4.0` | `el-kb-edonvar-12` | ἴσως πτωχοί εἰσι· διατοῦτο οὐ δύνανται ἀκούειν λόγον κυρίου· ἀλλ ̓ ὁ μὲν πτωχεύων, ὀνειδίζεται· ὁ δὲ πλουτῶν, ἀγάλλεται·… |
| <img src="open-samples/cat6_a.jpg" width="130" alt="new-hitopadesa-1561-pracalit"> | **Cat 6** · `Newa` · `1500_1750` | `CC-BY-4.0` | `new-hitopadesa-1561-pracalit` | 𑐎𑐶𑐘𑑂𑐔𑑌𑐀𑐰𑐱𑑂𑐫𑑄𑐨𑐵𑐰𑐶𑐣𑑀𑐨𑐵𑐰𑐶𑐨𑐰𑐣𑑂𑐟𑐶𑐩𑐴𑐟𑐵𑐩𑐴𑐟𑐵𑐩𑐥𑐶𑑋𑐣𑐐𑑂𑐣𑐟𑑂𑐰𑑄𑐣𑐷𑐬𑐎𑐞𑑂𑐛𑐳𑑂𑐫𑐩𑐴𑐵𑐴𑐶𑐳𑐫𑐣𑑄𑐴𑐬𑐾𑑌 𑑌𑐐𑐠𑑂𑐫𑐢𑐵𑐬𑐳𑐵𑐀𑐰𑐳𑑂𑐫𑑄 𑐖𑐫𑐸𑐐𑐹𑐬𑐶𑐥𑐡𑐵𑐬𑑂𑐠𑐡𑐿𑐰𑐣𑐴𑐎𑑂𑐰𑐩𑐴𑐵𑐣𑑂𑐟𑐥𑐸𑐬𑐸… |
| <img src="open-samples/cat6_b.jpg" width="130" alt="cu-bercic-bukvar-1860"> | **Cat 6** · `Glag` · `1750_1900` | `PDM / CC-BY-SA-4.0` | `cu-bercic-bukvar-1860` | Velika i mala pismena redom. Ⰰ Ⰱ Ⰲ Ⰳ Ⰴ Ⰵ Ⰶ Ⰷ Ⰸ Ⰺ Ⰻ Ⰼ Ⰽ Ⰾ Ⱞ Ⱀ Ⱁ Ⱂ Ⱃ Ⱄ Ⱅ Ⱆ Ⱇ Ⱈ Ⱋ Ⱌ Ⱍ Ⱎ Ⱑ Ⱓ. ⰰ ⰱ ⰲ ⰳ ⰴ ⰵ ⰶ ⰷ ⰸ ⰹ ⰻ ⰻ̆ ⰼ ⰽ ⰾ… |
| <img src="open-samples/cat7_a.jpg" width="130" alt="ndl-pdmocr-part2-tochu-marginalia-vol2"> | **Cat 7** · `Jpan` · `1750_1900` | `PDM-1.0` | `ndl-pdmocr-part2-tochu-marginalia-vol2` | … |
| <img src="open-samples/cat7_b.jpg" width="130" alt="en-loc-gladstone-civil-war-forms"> | **Cat 7** · `Latn` · `1750_1900` | `CC0-1.0 (PD scan)` | `en-loc-gladstone-civil-war-forms` | To all whom it may Concern. Know ye, That George Cottell a private of Captain George H. Teague's Company (B,) 5th Regime… |

---

## Manifest SHA-256 Verification Digests

| Artifact | Scope | SHA-256 |
|---|---|---|
| `sealed_manifest.json` | `105` clusters / `1,050` pages (out-of-repo) | `4b782ed858fb69bdc90ea6010cb5e0de9c7b58119714a504c131252218ca7ad2` |
| `open_manifest.json` | `28` clusters / `280` pages (`ArchiveOCR-Open v1.0`) | `fe840088711b2928a097a8f38c26e078a69f4a644aad11cee6844341fe4b21f5` |
| Immutable private `v1.0` | `12` clusters / `120` pages (Dec pilot run) | `ff332d724890fbebf05ed413f61d95440266790d2c3892cac5b946245bfce3e7` |
| Clean staged private `v1.0.1` | `14` clusters / `140` unique aligned pages (Cats 1–7) | `d5360bd637eae8aa123651d5e1cfafcda6764a49b1456bf012f053a114851e42` |

---

---

## In-Flight Runs & Transparent Pilot Caveats

**Active & queued next:**
- 6 pending Sherlock H100 jobs completing remaining open-weight VLMs (Qwen3.6-27B-FP8, Qwen3.6-35B-A3B-FP8, Mistral-Small-3.2-24B, Qwen3.5-27B-FP8, Qwen3.5-122B-A10B-FP8, GLM-4.6V-FP8)
- OCR specialists (PaddleOCR-VL, LightOnOCR-3, OvisOCR3, CHURRO-3B [flagged], Honkoku, BDRC Tibetan) running on Google Colab
- January Gateway Wave 2 (fresh Jan 1 PTA): finish GPT-5.6-Luna (71p Sealed + 140p clean private), Claude Sonnet 5, GPT-5.2, GPT-4.1 resume, optional Claude Sonnet 4.6
- Flagship Batch API sweep (Claude Opus 5.6 / Fable 5.2 / Sonnet 5.6 / Haiku 5.5, GPT-6.3 Astra / 6.2 Sol, Gemini 4 Neon / Hydrogen / 3.8 Flash / 3.1 Pro) pending API credits

**Important caveats:**
- Loss-minimizing image pre-prep (<=3.6 MB raw / <=4.8 MB base64 and <=7800 px for Anthropic; <=15 MB raw for OpenAI/Google) resolved 34/34 oversized-image HTTP 400s from the initial December sweep. Gemini 3.7 Flash and GPT-5.4 now have 1,330/1,330 complete main-set coverage; Claude Sonnet 5.5 has 1,329/1,330 (1 genuine Anthropic content-policy refusal on Open, scored 0).
- GPT-5.6-Luna (minimal reasoning, max_tokens=8192) completed 280/280 Open (100%) and 979/1,050 Sealed (93.2%) before Stanford's $50.00 December key cap halted cleanly at $50.07 (71 Sealed + 140 clean private pages remain for Jan 1; common-979p Sealed column compares all 4 API models on identical pages).
- GPT-4o was halted automatically by the 28-page Open canary circuit breaker (15/28 length-capped at 8,192 tokens, 14/15 confirmed repetition loops; $0.68 spent) rather than burning remaining budget on degenerate outputs.
- Open-weight Sherlock L40S VLMs (1,330/1,330 each, $0, 0 errors) report strict NES alongside length-cap rates: Qwen3.5-9B (39.4% Sealed cap), Gemma 4 31B IT (28.5%), Qwen3-VL-8B-Instruct (41.9%), and Gemma 4 12B IT (69.7% Sealed / 78.6% Open cap — length-cap repetition loops dominate its low score).
- Clean 14-cluster private validation (140/140 unique, alignment-verified pages across Cats 1-7, zero Git and zero CHURRO-DS overlap) resolved both defects found in the initial Dec 12-cluster split: Claude Sonnet 5.5 81.62% (Cat 3: 79.7%), Gemini 3.7 Flash 80.43% (Cat 3: 84.7%), GPT-5.4 77.38% (Cat 3: 77.8%) — up from ~1.7% on the two withdrawn misaligned Dec table clusters.
- Gateway responses return model aliases rather than dated snapshots; exact Epoch ECI calibration waits for full matched-version coverage across Sherlock, Colab, and flagship runs.
