#!/usr/bin/env python3
"""Offline unit test suite for ArchiveOCR-Dev v1.0 public validation harness."""
from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
SCORING_DIR = HERE / "scoring"
for p in (HERE, SCORING_DIR):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

import evaluate_dev as EV  # noqa: E402
import fetch_dev as FD  # noqa: E402
import prompt_contract as PC  # noqa: E402
import table_scorer as TS  # noqa: E402


class DevHarnessTests(unittest.TestCase):
    def test_manifest_schema_budget_licenses_and_popp_placement(self):
        manifest = FD.load_manifest()
        errors = FD.validate_manifest_schema(manifest)
        self.assertEqual(errors, [], f"Schema errors: {errors}")
        self.assertEqual(manifest["total_pages"], 120)
        self.assertEqual(len(manifest["categories"]), 6)

        # Reject POPP outside Category 3.
        bad = json.loads(json.dumps(manifest))
        bad["categories"]["1_historical_print_complex_layout"]["sources"][0]["source_id"] = "dev-c1-popp-bad"
        bad_errors = FD.validate_manifest_schema(bad)
        self.assertTrue(any("POPP" in e for e in bad_errors))

        # Reject NC license.
        bad_lic = json.loads(json.dumps(manifest))
        bad_lic["categories"]["4_historical_handwriting_cursive"]["sources"][0]["license"] = "CC-BY-NC-4.0"
        bad_lic_errors = FD.validate_manifest_schema(bad_lic)
        self.assertTrue(any("license" in e for e in bad_lic_errors))

    def test_strict_disjointness_with_synthetic_holdout_ids(self):
        manifest = FD.load_manifest()
        with tempfile.TemporaryDirectory() as tmp:
            holdout_file = Path(tmp) / "holdout_ids.txt"
            holdout_file.write_text("# synthetic holdout IDs\nSYNTH_HOLDOUT_001\nfixture:SYNTH_HOLDOUT_002\n", encoding="utf-8")
            report = FD.check_disjointness(manifest, holdout_ids_file=holdout_file)
            self.assertTrue(report["ok"], f"Disjointness failures: {report['errors']}")
            self.assertEqual(report["checked_sources"], 12)
            self.assertEqual(report["holdout_ids_count"], 2)

            # Synthetic negative check: matching the cluster suffix in the supplied ID must fail closed.
            bad = json.loads(json.dumps(manifest))
            bad["categories"]["1_historical_print_complex_layout"]["sources"][0]["work_id"] = "SYNTH_HOLDOUT_002"
            bad_rep = FD.check_disjointness(bad, holdout_ids_file=holdout_file)
            self.assertFalse(bad_rep["ok"])
            self.assertTrue(any("SYNTH_HOLDOUT_002" in e for e in bad_rep["errors"]))

    def test_disjointness_matches_cluster_suffix_and_zenodo_doi(self):
        manifest = FD.load_manifest()
        with tempfile.TemporaryDirectory() as tmp:
            meta = Path(tmp) / "meta.json"
            ext = Path(tmp) / "extension.jsonl"
            meta.write_text(json.dumps({"clusters": {"synth:mannheim-ppn506281272": {}}}))
            ext.write_text(json.dumps({"reference_url": "https://doi.org/10.5281/zenodo.3387369"}) + "\n")
            rep = FD.check_disjointness(manifest, ext_manifest_path=ext, strata_meta_path=meta)
        self.assertFalse(rep["ok"])
        self.assertTrue(any("dev-c1-mannheim-bambergensis" in line for line in rep["errors"]))
        self.assertTrue(any("dev-c2-neue-freie-presse" in line and "DOI" in line for line in rep["errors"]))

    def test_fetch_verify_only_detects_match_and_tamper(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            archive = tmp_dir / "dev-c3-popp-belleville.tar.gz"
            archive.write_bytes(b"deterministic archive payload")
            digest = FD.sha256_file(archive)

            mini_manifest = {
                "harness_name": "MiniDev",
                "total_pages": 100,
                "categories": {
                    "3_tables_ledgers": {
                        "sources": [{
                            "source_id": "dev-c3-popp-belleville",
                            "license": "CC-BY-4.0",
                            "page_count": 100,
                            "url": "https://example.org/popp",
                            "sha256": digest,
                        }]
                    }
                },
            }
            ok_rep = FD.verify_local_files(mini_manifest, tmp_dir, strict=True)
            self.assertTrue(ok_rep["ok"])
            self.assertEqual(ok_rep["verified"], 1)

            archive.write_bytes(b"tampered payload")
            bad_rep = FD.verify_local_files(mini_manifest, tmp_dir, strict=True)
            self.assertFalse(bad_rep["ok"])
            self.assertEqual(len(bad_rep["mismatches"]), 1)

    def test_pass27_pinned_reconstruction_and_fail_closed_holdouts(self):
        import hashlib, zipfile

        manifest = FD.load_manifest()
        # Every Mannheim source must pin explicit per-page direct HTTPS URLs + upstream SHA-256 digests.
        for cat_key, _cat, src in FD.iter_sources(manifest):
            self.assertTrue(src.get("upstream_archives"), f"{src['source_id']} missing upstream_archives")
            self.assertEqual(len(src.get("pages") or []), src["page_count"], src["source_id"])
            if "mannheim" in src["source_id"] or "reichsanzeiger" in src["source_id"]:
                direct_urls = [
                    fmeta["url"]
                    for p in src["pages"]
                    for fmeta in p["files"].values()
                    if fmeta.get("url")
                ]
                self.assertGreaterEqual(len(direct_urls), 20, f"{src['source_id']} lacks pinned direct URLs")

        # Internal check_disjointness fails closed when required holdout inventories are missing.
        with tempfile.TemporaryDirectory() as tmp:
            missing_ext = Path(tmp) / "missing-ext.jsonl"
            missing_meta = Path(tmp) / "missing-meta.json"
            if "require_holdouts" in FD.check_disjointness.__code__.co_varnames:
                miss_rep = FD.check_disjointness(manifest, ext_manifest_path=missing_ext, strata_meta_path=missing_meta)
                self.assertFalse(miss_rep["ok"])
                self.assertTrue(any("Missing required holdout" in e for e in miss_rep["errors"]))

        # Offline reconstruction from a pinned local zip archive + verify_local_files (no pre-curated tarball).
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cache = root / "cache" / "dev-synth-recon"
            cache.mkdir(parents=True)
            dest = root / "out"
            img_bytes = b"\xff\xd8\xff\xe0synthetic-page-image"
            xml_bytes = b"<PcGts><Page><TextLine><Unicode>hello</Unicode></TextLine></Page></PcGts>"
            zpath = cache / "upstream.zip"
            with zipfile.ZipFile(zpath, "w") as zf:
                zf.writestr("pkg/images/p01.jpg", img_bytes)
                zf.writestr("pkg/xml/p01.xml", xml_bytes)
            zsha = hashlib.sha256(zpath.read_bytes()).hexdigest()
            syn_src = {
                "source_id": "dev-synth-recon",
                "license": "CC-BY-4.0",
                "page_count": 1,
                "url": "https://example.org/synth",
                "download_url": "https://example.org/upstream.zip",
                "upstream_archives": [{"name": "upstream.zip", "url": "https://example.org/upstream.zip", "sha256": zsha}],
                "pages": [{
                    "page_id": "p01",
                    "files": {
                        "p01.jpg": {
                            "source_path": "pkg/images/p01.jpg",
                            "sha256": hashlib.sha256(img_bytes).hexdigest(),
                            "bytes": len(img_bytes),
                        },
                        "p01.xml": {
                            "source_path": "pkg/xml/p01.xml",
                            "sha256": hashlib.sha256(xml_bytes).hexdigest(),
                            "bytes": len(xml_bytes),
                        },
                    },
                }],
            }
            res = FD.reconstruct_source(syn_src, dest, cache_dir=root / "cache")
            self.assertTrue(res["ok"], res)
            self.assertEqual(res["files_written"], 2)

            syn_manifest = {"categories": {"1_historical_print_complex_layout": {"sources": [syn_src]}}}
            v_ok = FD.verify_local_files(syn_manifest, dest, strict=True)
            self.assertTrue(v_ok["ok"], v_ok)
            self.assertEqual(v_ok["verified_reconstructed"], 1)

            (dest / "dev-synth-recon" / "p01.jpg").write_bytes(b"corrupted")
            v_bad = FD.verify_local_files(syn_manifest, dest, strict=True)
            self.assertFalse(v_bad["ok"])
            self.assertTrue(any("p01.jpg" in m for m in v_bad["mismatches"]))

    def test_canonical_prompts_snapshot_matches_live_contract(self):
        snap = json.loads((HERE / "canonical_prompts.json").read_text(encoding="utf-8"))
        self.assertEqual(snap["prompt_contract_version"], PC.PROMPT_CONTRACT_VERSION)

        expected_pairs = [
            ("plain_text_default", PC.DEFAULT_CONVENTION_FLAGS, "plain_text"),
            ("plain_text_all_visible", PC.PRESET_ALL_VISIBLE, "plain_text"),
            ("html_table_default", PC.DEFAULT_CONVENTION_FLAGS, "html_table"),
            ("html_table_all_visible", PC.PRESET_ALL_VISIBLE, "html_table"),
        ]
        for key, flags, mode in expected_pairs:
            live = PC.prompt_bundle(flags, output_mode=mode)
            stored = snap["bundles"][key]
            self.assertEqual(stored["sha256"], live["sha256"], f"SHA mismatch for {key}")
            self.assertEqual(stored["text"], live["text"], f"Text mismatch for {key}")
            self.assertEqual(PC.find_forbidden_hints(stored["text"]), [])

    def test_unicode_conformance_suite(self):
        data = json.loads((HERE / "unicode_fixtures.json").read_text(encoding="utf-8"))
        cases = data["cases"]
        self.assertGreaterEqual(len(cases), 12)
        for case in cases:
            cid = case["id"]
            kind = case["kind"]
            if kind == "nes_exact":
                t = EV.normalize_text(case["truth"])
                h = EV.normalize_text(case["hyp"])
                self.assertEqual(EV.nes_grapheme(t, h), case["expected_nes"], cid)
            elif kind == "grapheme_vs_codepoint":
                t = EV.normalize_text(case["truth"])
                h = EV.normalize_text(case["hyp"])
                self.assertAlmostEqual(EV.nes_grapheme(t, h), case["expected_grapheme_nes"], places=12, msg=cid)
                self.assertNotAlmostEqual(EV.nes_codepoint(t, h), EV.nes_grapheme(t, h), places=6, msg=cid)
            elif kind == "strict_vs_mapped":
                t_s = EV.normalize_text(case["truth"], keep=EV.LONG_S_AND_LIGATURES)
                h_s = EV.normalize_text(case["hyp"], keep=EV.LONG_S_AND_LIGATURES)
                self.assertLess(EV.nes_grapheme(t_s, h_s), case["strict_must_be_less_than"], cid)
                t_m = EV.normalize_text(EV.historical_fold(EV.compat_fold(case["truth"])), keep=frozenset())
                h_m = EV.normalize_text(EV.historical_fold(EV.compat_fold(case["hyp"])), keep=frozenset())
                self.assertEqual(EV.nes_grapheme(t_m, h_m), case["mapped_expected_nes"], cid)
            elif kind == "hyphens_flag":
                t_join = EV.normalize_text(case["truth"], hyphens=True)
                t_keep = EV.normalize_text(case["truth"], hyphens=False)
                h = EV.normalize_text(case["hyp"])
                self.assertEqual(EV.nes_grapheme(t_join, h), case["join_true_expected_nes"], cid)
                self.assertLess(EV.nes_grapheme(t_keep, h), case["join_false_must_be_less_than"], cid)
            elif kind == "cjk_tokens":
                self.assertEqual(len(EV.tokenize_words(case["text"])), case["expected_token_count"], cid)
            elif kind == "tokens_exact":
                self.assertEqual(EV.tokenize_words(case["text"]), case["expected_tokens"], cid)
            elif kind == "word_f1_exact":
                res = EV.score_plain_text_page(case["truth"], case["hyp"])
                self.assertEqual(res["word_f1"], case["expected_word_f1"], cid)
            elif kind == "refusal":
                flagged = EV.is_refusal_reply(case["hyp"], truth=case["truth"])
                self.assertEqual(flagged, case["expected_is_refusal"], cid)
                if flagged:
                    res = EV.score_plain_text_page(case["truth"], case["hyp"])
                    self.assertEqual(res["primary_score"], case["expected_score"], cid)
                    self.assertFalse(res["answered"], cid)
            else:
                self.fail(f"Unknown fixture kind: {kind}")

    def test_six_numerical_table_fixtures(self):
        data = json.loads((HERE / "table_fixtures.json").read_text(encoding="utf-8"))
        fixtures = data["fixtures"]
        self.assertEqual(len(fixtures), 6)
        for fx in fixtures:
            res = TS.score_html_against_json(fx["reference"], fx["prediction_html"])
            for metric, expected_val in fx["expected"].items():
                if isinstance(expected_val, float):
                    self.assertAlmostEqual(res[metric], expected_val, places=12, msg=f"{fx['id']}.{metric}")
                else:
                    self.assertEqual(res[metric], expected_val, f"{fx['id']}.{metric}")
            if "variant_expanded_ditto" in fx:
                v = fx["variant_expanded_ditto"]
                vres = TS.score_html_against_json(fx["reference"], v["prediction_html"])
                for metric, expected_val in v["expected"].items():
                    if isinstance(expected_val, float):
                        self.assertAlmostEqual(vres[metric], expected_val, places=12, msg=f"{fx['id']}.ditto.{metric}")
                    else:
                        self.assertEqual(vres[metric], expected_val, f"{fx['id']}.ditto.{metric}")

    def test_evaluate_records_end_to_end_across_all_categories(self):
        table_fx = json.loads((HERE / "table_fixtures.json").read_text(encoding="utf-8"))["fixtures"][3]
        records = [
            {
                "page_id": "p1",
                "category": "1_historical_print_complex_layout",
                "source_cluster_id": "dev-c1-eebo-tcp-a11127",
                "truth": "The quick brown fox.",
                "prediction": "The quick brown fox.",
            },
            {
                "page_id": "p2",
                "category": "2_degraded_microfilm",
                "source_cluster_id": "dev-c2-chronicling-america-newsprint",
                "truth": "Morning edition dispatch.",
                "prediction": "",  # empty -> 0.0
            },
            {
                "page_id": "p3",
                "category": "3_tables_ledgers",
                "source_cluster_id": "dev-c3-popp-belleville",
                "output_mode": "html_table",
                "reference": table_fx["reference"],
                "prediction": table_fx["prediction_html"],
            },
            {
                "page_id": "p4",
                "category": "4_historical_handwriting_cursive",
                "source_cluster_id": "dev-c4-bentham-read",
                "truth": "Dear Sir, I remain yours faithfully.",
                "prediction": "I am unable to provide a verbatim transcription because this image may contain copyrighted material.",
            },
            {
                "page_id": "p5",
                "category": "5_pre_modern_paleography",
                "source_cluster_id": "synth-c5-paleography",
                "truth": "Anno domini",
                "prediction": "\n".join(["Anno domini"] * 8),  # loop -> 0.0
            },
            {
                "page_id": "p6",
                "category": "6_underrepresented_languages_scripts",
                "source_cluster_id": "dev-c6-syriac-dev",
                "truth": "ܫܠܡܐ",
                "prediction": "ܫܠܡܐ",
            },
        ]
        report = EV.evaluate_records(records)
        self.assertEqual(report["categories_scored"], 6)
        self.assertEqual(report["pages_scored"], 6)
        # 3 perfect (1.0) + 3 zeroed (empty, refusal, loop) -> exact 0.5 headline
        self.assertAlmostEqual(report["headline_composite_score"], 0.5, places=12)
        self.assertEqual(report["categories"]["4_historical_handwriting_cursive"]["refusal_rate"], 1.0)
        self.assertEqual(report["categories"]["5_pre_modern_paleography"]["loop_cap_rate"], 1.0)
        self.assertEqual(report["categories"]["3_tables_ledgers"]["f1_cell"], 1.0)

    def test_nes_order_invariant_separates_margin_note_reordering(self):
        truth = "\n".join([
            "First paragraph describing the contract terms and settlement dates.",
            "Second paragraph listing witnesses present at the courthouse assembly.",
            "Third paragraph recording the final attestation and seal reference.",
            "Margin note: amended sum confirmed by clerk on 14 May.",
        ])
        reordered_pred = "\n".join([
            "First paragraph describing the contract terms and settlement dates.",
            "Margin note: amended sum confirmed by clerk on 14 May.",
            "Second paragraph listing witnesses present at the courthouse assembly.",
            "Third paragraph recording the final attestation and seal reference.",
        ])
        metrics = EV.score_plain_text_page(truth, reordered_pred)
        self.assertLess(metrics["nes_strict_grapheme"], 0.85)
        self.assertGreaterEqual(metrics["nes_order_invariant"], 0.99)
        self.assertEqual(metrics["primary_score"], metrics["nes_strict_grapheme"])

        report = EV.evaluate_records([{
            "page_id": "m1",
            "category": "7_marginalia_mixed_layout",
            "source_cluster_id": "synthetic-margin-order",
            "truth": truth,
            "prediction": reordered_pred,
        }])
        cat7 = report["categories"]["7_marginalia_mixed_layout"]
        self.assertIn("nes_order_invariant", cat7)
        self.assertGreaterEqual(cat7["nes_order_invariant"], 0.99)

    def test_compat_fold_preserves_long_s_and_reports_grapheme_backend(self) -> None:
        self.assertEqual(EV.compat_fold("ſẛﬁ", keep=EV.LONG_S_AND_LIGATURES), "ſẛﬁ")
        self.assertEqual(EV.compat_fold("\u017f\u0307", keep=EV.LONG_S_AND_LIGATURES), "\u017f\u0307")
        report = EV.evaluate_records([{
            "page_id": "g1",
            "category": "1_historical_print_complex_layout",
            "source_cluster_id": "synthetic-grapheme",
            "truth": "ſẛﬁ",
            "prediction": "ſẛﬁ",
        }])
        self.assertIn("grapheme_backend", report)
        self.assertTrue(report["grapheme_backend"].startswith(("regex:", "stdlib")))

    def test_marginalia_token_recall_diagnostic(self) -> None:
        self.assertAlmostEqual(
            EV.marginalia_token_recall("See chapter four note", "Body text. Note see chapter four."),
            1.0,
            places=6,
        )
        self.assertAlmostEqual(
            EV.marginalia_token_recall("alpha beta gamma delta", "body alpha gamma"),
            0.5,
            places=6,
        )
        report = EV.evaluate_records([{
            "page_id": "mr1",
            "category": "7_marginalia_mixed_layout",
            "source_cluster_id": "syn-mr",
            "truth": "Body text. Margin note here.",
            "prediction": "Margin note here. Body text.",
            "marginalia_reference": "Margin note here.",
        }])
        self.assertAlmostEqual(
            report["categories"]["7_marginalia_mixed_layout"]["marginalia_token_recall"],
            1.0,
            places=6,
        )


if __name__ == "__main__":
    unittest.main()
