#!/usr/bin/env python3
"""Mandatory numerical fixtures and unit tests for ArchiveOCR-Index v1.0 table scorer.

Verifies the standalone ArchiveOCR-Dev v1.0 table scorer numerical fixtures:
  Fixture 1: Correct grid, all populated cells empty -> exact 0.000
  Fixture 2: One of 20 fully populated rows omitted mid-table -> exact 38/39 = 0.974...
  Fixture 3: Two adjacent columns of 8 swapped (distinct values) -> exact 0.875
  Fixture 4: Identical cell values in equivalent valid HTML markup -> exact 1.000
  Fixture 5: Hallucinated values in blank cells -> strictly penalized via denominator
  Fixture 6: Repeated headers, merged rowspan/colspan, ditto marks, and multi-table pages
             -> deterministic documented outputs
"""
from __future__ import annotations

from pathlib import Path
import sys
import unittest

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import table_scorer as TS  # noqa: E402


def _make_grid_table(rows: list[list[str]], header_rows: int = 0) -> TS.CanonicalTable:
    cells: list[TS.Cell] = []
    for r, row in enumerate(rows):
        for c, txt in enumerate(row):
            cells.append(TS.Cell(
                row=r,
                col=c,
                rowspan=1,
                colspan=1,
                text=txt,
                is_blank=(txt.strip() == ""),
                is_header=(r < header_rows),
            ))
    return TS.CanonicalTable.from_cells(cells)


class TableScorerFixturesTests(unittest.TestCase):
    def test_fixture_1_correct_grid_all_empty_scores_zero(self):
        ref = _make_grid_table([
            ["Year", "Wheat", "Barley"],
            ["1680", "32", "18"],
            ["1681", "29", "21"],
            ["1682", "35", "19"],
        ], header_rows=1)
        pred_html = """
        <table>
          <tr><td></td><td></td><td></td></tr>
          <tr><td></td><td></td><td></td></tr>
          <tr><td></td><td></td><td></td></tr>
          <tr><td></td><td></td><td></td></tr>
        </table>
        """
        res = TS.score_html_against_json(ref.to_json_dict(), pred_html)
        self.assertEqual(res["f1_cell"], 0.0)
        self.assertEqual(res["nonempty_cell_recall"], 0.0)
        self.assertEqual(res["n_ref_nonempty"], 12)
        self.assertEqual(res["n_pred_nonempty"], 0)
        self.assertEqual(res["exact_numeric_cell_accuracy"], 0.0)
        # Topology still recognizes the identical 4x3 grid.
        self.assertAlmostEqual(res["grits_topology"], 1.0, places=9)

    def test_fixture_2_one_of_20_rows_omitted_mid_table(self):
        rows = [[f"r{r}c{c}" for c in range(4)] for r in range(20)]
        ref = _make_grid_table(rows)
        pred_rows = rows[:10] + rows[11:]  # omit row 10 mid-table
        pred = _make_grid_table(pred_rows)
        res = TS.score_html_against_json(ref.to_json_dict(), pred.to_html())
        self.assertAlmostEqual(res["f1_cell"], 38 / 39, places=12)
        self.assertEqual(round(res["f1_cell"], 3), 0.974)
        self.assertAlmostEqual(res["nonempty_cell_recall"], 19 / 20, places=12)
        self.assertEqual(res["n_ref_nonempty"], 80)
        self.assertEqual(res["n_pred_nonempty"], 76)

    def test_fixture_3_two_adjacent_columns_of_8_swapped(self):
        # Truly disjoint column values (NES=0 across swapped adjacent columns).
        rows = [
            ["01", "23", "45", "67", "89", "ab", "cd", "ef"],
            ["10", "32", "54", "76", "98", "ba", "dc", "fe"],
            ["AA", "BB", "CC", "DD", "EE", "FF", "GG", "HH"],
            ["ii", "jj", "kk", "ll", "mm", "nn", "oo", "pp"],
            ["QQ", "RR", "SS", "TT", "UU", "VV", "WW", "XX"],
        ]
        ref = _make_grid_table(rows)
        swapped_rows = [row[:3] + [row[4], row[3]] + row[5:] for row in rows]
        pred = _make_grid_table(swapped_rows)
        res = TS.score_html_against_json(ref.to_json_dict(), pred.to_html())
        self.assertAlmostEqual(res["f1_cell"], 0.875, places=12)
        self.assertEqual(res["n_ref_nonempty"], 40)
        self.assertEqual(res["n_pred_nonempty"], 40)
        self.assertAlmostEqual(res["nonempty_cell_recall"], 7 / 8, places=12)

    def test_fixture_3b_shared_prefix_columns_swapped_partial_nes(self):
        # When swapped columns share 4/5 characters, monotonic alignment scores NES=0.8 on both.
        rows = [[f"r{r}_c{c}" for c in range(8)] for r in range(5)]
        ref = _make_grid_table(rows)
        swapped_rows = [row[:3] + [row[4], row[3]] + row[5:] for row in rows]
        pred = _make_grid_table(swapped_rows)
        res = TS.score_html_against_json(ref.to_json_dict(), pred.to_html())
        self.assertAlmostEqual(res["f1_cell"], (6 + 2 * 0.8) / 8, places=12)

    def test_fixture_4_equivalent_valid_html_markup_scores_one(self):
        ref_json = {
            "tables": [{
                "cells": [
                    {"row": 0, "col": 0, "rowspan": 1, "colspan": 1, "text": "Port", "is_blank": False, "is_header": True},
                    {"row": 0, "col": 1, "rowspan": 1, "colspan": 1, "text": "Cargo & Tons", "is_blank": False, "is_header": True},
                    {"row": 1, "col": 0, "rowspan": 1, "colspan": 1, "text": "Cadiz", "is_blank": False},
                    {"row": 1, "col": 1, "rowspan": 1, "colspan": 1, "text": "120", "is_blank": False},
                    {"row": 2, "col": 0, "rowspan": 1, "colspan": 1, "text": "Brest", "is_blank": False},
                    {"row": 2, "col": 1, "rowspan": 1, "colspan": 1, "text": "", "is_blank": True},
                ]
            }]
        }
        equiv_html = """
        <TABLE class="ledger">
          <caption>Ignored caption text</caption>
          <THEAD>
            <TR>
              <TH align="left">  <strong>Port</strong> </TH>
              <TH>Cargo &amp;<br/>Tons</TH>
            </TR>
          </THEAD>
          <TBODY>
            <TR>
              <TD><span>Cadiz</span></TD>
              <TD>120</TD>
            </TR>
            <TR>
              <TD>Brest</TD>
              <TD>   &nbsp;  </TD>
            </TR>
          </TBODY>
        </TABLE>
        """
        res = TS.score_html_against_json(ref_json, equiv_html)
        self.assertEqual(res["f1_cell"], 1.0)
        self.assertEqual(res["nonempty_cell_recall"], 1.0)
        self.assertEqual(res["exact_numeric_cell_accuracy"], 1.0)
        self.assertEqual(res["grits_topology"], 1.0)
        self.assertEqual(res["teds"], 1.0)
        self.assertEqual(res["triple_f1"], 1.0)

    def test_fixture_5_hallucinated_values_in_blank_cells_penalized(self):
        # 4 nonempty cells + 2 blank cells in ref.
        ref = _make_grid_table([
            ["Month", "Rain"],
            ["Jan", ""],
            ["Feb", "1.25"],
            ["Mar", ""],
        ], header_rows=1)
        # Pred gets all 4 nonempty cells right, PLUS hallucinates 2 values in the blank cells.
        pred = _make_grid_table([
            ["Month", "Rain"],
            ["Jan", "0.50"],
            ["Feb", "1.25"],
            ["Mar", "0.80"],
        ], header_rows=1)
        res = TS.score_html_against_json(ref.to_json_dict(), pred.to_html())
        # Ref nonempty = 6 (Month, Rain, Jan, Feb, 1.25, Mar); pred nonempty = 8 (+ 0.50, 0.80).
        self.assertEqual(res["n_ref_nonempty"], 6)
        self.assertEqual(res["n_pred_nonempty"], 8)
        self.assertAlmostEqual(res["f1_cell"], 2 * 6 / (6 + 8), places=12)
        self.assertLess(res["f1_cell"], 1.0)
        # Recall of true nonempty cells is still 1.0, precision penalty lives in denominator.
        self.assertEqual(res["nonempty_cell_recall"], 1.0)
        # Triple F1 also penalizes the 2 hallucinated triples.
        self.assertAlmostEqual(res["triple_f1"], 2 * 1 / (1 + 3), places=12)

    def test_fixture_6_repeated_headers_spans_ditto_and_multitable(self):
        # 6a. Merged rowspan/colspan logical anchor counting (each merged cell counted ONCE).
        ref_span_html = """
        <table>
          <tr><th rowspan="2">Region</th><th colspan="2">Exports</th></tr>
          <tr><th>Silk</th><th>Tea</th></tr>
          <tr><td>Canton</td><td>14</td><td>"</td></tr>
          <tr><th rowspan="1">Region</th><th>Silk</th><th>Tea</th></tr>
          <tr><td>Amoy</td><td>8</td><td>do.</td></tr>
        </table>
        """
        ref_tables = TS.parse_html_tables(ref_span_html)
        self.assertEqual(len(ref_tables), 1)
        rt = ref_tables[0]
        self.assertEqual(rt.n_rows, 5)
        self.assertEqual(rt.n_cols, 3)
        # 2 + 2 + 3 + 3 + 3 = 13 logical nonempty cells (not 15 expanded slots).
        self.assertEqual(len(rt.nonempty_cells()), 13)

        # Ditto mark literally preserved: expanding `"` to `14` is scored as mismatch, not silently accepted.
        pred_expanded_ditto = ref_span_html.replace('<td>"</td>', '<td>14</td>')
        res_ditto = TS.score_html_against_json(rt.to_json_dict(), pred_expanded_ditto)
        self.assertEqual(res_ditto["n_ref_nonempty"], 13)
        self.assertEqual(res_ditto["n_pred_nonempty"], 13)
        self.assertAlmostEqual(res_ditto["f1_cell"], 2 * 12 / 26, places=12)

        # Repeated header omitted reduces score deterministically by 1 row (3 cells).
        pred_no_repeat = """
        <table>
          <tr><th rowspan="2">Region</th><th colspan="2">Exports</th></tr>
          <tr><th>Silk</th><th>Tea</th></tr>
          <tr><td>Canton</td><td>14</td><td>"</td></tr>
          <tr><td>Amoy</td><td>8</td><td>do.</td></tr>
        </table>
        """
        res_repeat = TS.score_html_against_json(rt.to_json_dict(), pred_no_repeat)
        self.assertEqual(res_repeat["n_ref_nonempty"], 13)
        self.assertEqual(res_repeat["n_pred_nonempty"], 10)
        self.assertAlmostEqual(res_repeat["f1_cell"], 2 * 10 / 23, places=12)

        # Exact match on spans + repeated headers + ditto marks = 1.000.
        res_exact = TS.score_html_against_json(rt.to_json_dict(), ref_span_html)
        self.assertEqual(res_exact["f1_cell"], 1.0)
        self.assertEqual(res_exact["grits_topology"], 1.0)
        self.assertEqual(res_exact["teds"], 1.0)

        # 6b. Multi-table page: two tables on one page, pooled denominator penalizes missing second table.
        multi_ref_html = """
        <table><tr><td>A</td><td>1</td></tr><tr><td>B</td><td>2</td></tr></table>
        <p>Intervening prose ignored by parser.</p>
        <table><tr><td>C</td><td>3</td></tr><tr><td>D</td><td>4</td></tr></table>
        """
        multi_pred_only_first = "<table><tr><td>A</td><td>1</td></tr><tr><td>B</td><td>2</td></tr></table>"
        multi_ref = [t.to_json_dict() for t in TS.parse_html_tables(multi_ref_html)]
        res_multi_full = TS.score_html_against_json(multi_ref, multi_ref_html)
        self.assertEqual(res_multi_full["f1_cell"], 1.0)
        self.assertEqual(res_multi_full["n_ref_tables"], 2)
        self.assertEqual(res_multi_full["n_pred_tables"], 2)
        self.assertEqual(res_multi_full["table_pairs"], [(0, 0), (1, 1)])

        res_multi_drop = TS.score_html_against_json(multi_ref, multi_pred_only_first)
        self.assertEqual(res_multi_drop["n_ref_nonempty"], 8)
        self.assertEqual(res_multi_drop["n_pred_nonempty"], 4)
        self.assertAlmostEqual(res_multi_drop["f1_cell"], 2 * 4 / 12, places=12)
        self.assertEqual(res_multi_drop["table_pairs"], [(0, 0)])

    def test_row_label_th_keeps_data_rows(self):
        reference = """<table><tr><td>City</td><td>Count</td></tr>
          <tr><td>London</td><td>23</td></tr><tr><td>Paris</td><td>42</td></tr></table>"""
        prediction = """<table><tr><th>City</th><th>Count</th></tr>
          <tr><th>London</th><td>23</td></tr><tr><th>Paris</th><td>42</td></tr></table>"""
        scores = TS.score_html_against_json(TS.parse_html_tables(reference)[0].to_json_dict(), prediction)
        self.assertEqual(scores["f1_cell"], 1.0)
        self.assertEqual(scores["triple_f1"], 1.0)

    def test_multirow_header_survives_cell_json_roundtrip(self):
        html = """<table><thead><tr><th rowspan="2">City</th><th colspan="2">Count</th></tr>
          <tr><th></th><th></th></tr>
          <tr><th>Year</th><th colspan="2">Month</th></tr></thead>
          <tbody><tr><th>London</th><td>23</td><td>42</td></tr></tbody></table>"""
        table = TS.parse_html_tables(html)[0]
        cell_json = table.to_json_dict()
        self.assertEqual(TS.CanonicalTable.from_json(cell_json), table)
        self.assertEqual(TS.extract_triples(table), {
            ("London", "Count / Month", "23"): 1,
            ("London", "Count / Month", "42"): 1,
        })
        self.assertEqual(TS.score_html_against_json(cell_json, html)["triple_f1"], 1.0)

    def test_html_span_boundary(self):
        self.assertEqual(TS._parse_span(str(TS.MAX_HTML_CELL_SPAN)), TS.MAX_HTML_CELL_SPAN)
        self.assertEqual(TS._parse_span(str(TS.MAX_HTML_CELL_SPAN + 1)), TS.MAX_HTML_CELL_SPAN)

    def test_unicode_nfc_and_combining_marks(self):
        ref = _make_grid_table([["caf\u00e9", "na\u00efve"]])
        # Decomposed NFD matches precomposed NFC exactly.
        pred_html = "<table><tr><td>cafe\u0301</td><td>nai\u0308ve</td></tr></table>"
        res = TS.score_html_against_json(ref.to_json_dict(), pred_html)
        self.assertEqual(res["f1_cell"], 1.0)

    def test_unclosed_html_tags_parsed_deterministically(self):
        html = "<table><tr><td>A<td>B<tr><td>1<td>2</table>"
        tables = TS.parse_html_tables(html)
        self.assertEqual(len(tables), 1)
        t = tables[0]
        self.assertEqual(t.n_rows, 2)
        self.assertEqual(t.n_cols, 2)
        self.assertEqual([c.text for c in t.cells], ["A", "B", "1", "2"])

    def test_sparse_roundtrip_with_explicit_blank_rowspan_and_empty_row(self):
        table = TS.CanonicalTable.from_cells([
            TS.Cell(row=0, col=1, rowspan=2, text="A"),
            TS.Cell(row=1, col=2, colspan=2, text="B"),
            TS.Cell(row=3, col=0),
            TS.Cell(row=3, col=3, text="C"),
        ])
        self.assertEqual(TS.parse_html_tables(table.to_html(), trusted=True), [table])

    def test_conflicting_source_anchors_roundtrip_with_cell_multiplicity(self):
        table = TS.CanonicalTable.from_cells([
            TS.Cell(row=0, col=0, rowspan=2, text="Header"),
            TS.Cell(row=1, col=0, text="12"),
            TS.Cell(row=1, col=0, text="12"),
            TS.Cell(row=1, col=0, text="13"),
            TS.Cell(row=1, col=2, text="Last"),
        ])
        self.assertEqual(TS.parse_html_tables(table.to_html(), trusted=True), [table])
        identity = TS.score_html_against_json(table.to_json_dict(), table.to_html(), trusted=True)
        self.assertEqual(identity["f1_cell"], 1.0)
        self.assertEqual(identity["grits_topology"], 1.0)
        self.assertEqual(identity["teds"], 1.0)
        self.assertEqual(identity["exact_numeric_cell_accuracy"], 1.0)

        fewer = TS.CanonicalTable.from_cells(table.cells[:2] + table.cells[3:])
        missing = TS.score_table(table, fewer)
        self.assertEqual(missing["matched_nes_sum"], 4)
        self.assertAlmostEqual(missing["exact_numeric_cell_accuracy"], 2 / 3)

    def test_s624_sparse_to_html_unclosed_caption_and_blank_multi_table(self):
        # 1. Sparse table round-trip preserves column alignment
        ct = TS.CanonicalTable.from_cells([
            TS.Cell(row=0, col=0, text="A"),
            TS.Cell(row=0, col=1, text="B"),
            TS.Cell(row=1, col=1, text="C"),
        ])
        rendered = ct.to_html()
        reparsed = TS.parse_html_tables(rendered, trusted=True)
        self.assertEqual(len(reparsed), 1)
        c_cell = next(c for c in reparsed[0].cells if c.text == "C")
        self.assertEqual((c_cell.row, c_cell.col), (1, 1))
        res = TS.score_html_against_json(ct.to_json_dict(), rendered, trusted=True)
        self.assertEqual(res["f1_cell"], 1.0)
        self.assertEqual(res["triple_f1"], 1.0)
        self.assertEqual(res["grits_topology"], 1.0)
        self.assertEqual(res["teds"], 1.0)

        # 2. Unclosed <caption> in Table 1 must not drop Table 2
        html_cap = "<table><caption>Unclosed<tr><td>A</td></tr></table><table><tr><td>B</td><td>1</td></tr></table>"
        parsed = TS.parse_html_tables(html_cap)
        self.assertEqual(len(parsed), 1)
        self.assertEqual([c.text for c in parsed[0].cells], ["B", "1"])

        # 3. Identical all-blank multi-table pages pair cleanly via topology tie-breaker
        blank = TS.CanonicalTable.from_cells([
            TS.Cell(row=0, col=0, text="", is_blank=True),
            TS.Cell(row=0, col=1, text="", is_blank=True),
        ])
        res_b = TS.score_tables([blank, blank], [blank, blank])
        self.assertEqual(res_b["f1_cell"], 1.0)
        self.assertEqual(res_b["grits_topology"], 1.0)
        self.assertEqual(res_b["teds"], 1.0)

    def test_alm_u061c_stripped_in_normalize_cell_text(self):
        self.assertEqual(TS.normalize_cell_text("\u061cكتاب\u061c 12\u061c"), "كتاب 12")
        ref = _make_grid_table([["بند", "قيمة"], ["كتاب", "12"]])
        pred_html = "<table><tr><td>بند</td><td>قيمة</td></tr><tr><td>\u061cكتاب</td><td>12\u061c</td></tr></table>"
        res = TS.score_html_against_json(ref.to_json_dict(), pred_html)
        self.assertEqual(res["f1_cell"], 1.0)
        self.assertEqual(res["exact_numeric_cell_accuracy"], 1.0)

    def test_exact_numeric_counts_preserved_without_rounding(self):
        t1_ref = _make_grid_table([["Item", "Val"], ["A", "10"], ["B", "20"]])
        t1_pred = _make_grid_table([["Item", "Val"], ["A", "10"], ["B", "21"]])
        t2_ref = _make_grid_table([["Item", "Val"], ["C", "30"]])
        t2_pred = _make_grid_table([["Item", "Val"], ["C", "30"]])
        s1 = TS.score_table(t1_ref, t1_pred)
        self.assertEqual(s1["n_ref_numeric"], 2)
        self.assertEqual(s1["n_ref_numeric_exact"], 1)
        sm = TS.score_tables([t1_ref, t2_ref], [t1_pred, t2_pred])
        self.assertEqual(sm["n_ref_numeric"], 3)
        self.assertEqual(sm["n_ref_numeric_exact"], 2)
        self.assertAlmostEqual(sm["exact_numeric_cell_accuracy"], 2 / 3, places=12)

    def test_legacy_ref_without_is_header_matches_html_th_multirow_triples(self):
        ref_html = """
        <table>
          <tr><td rowspan="2">Region</td><td colspan="2">Exports</td></tr>
          <tr><td>Silk</td><td>Tea</td></tr>
          <tr><td>Canton</td><td>14</td><td>9</td></tr>
        </table>
        """
        pred_html = """
        <table>
          <tr><th rowspan="2">Region</th><th colspan="2">Exports</th></tr>
          <tr><th>Silk</th><th>Tea</th></tr>
          <tr><td>Canton</td><td>14</td><td>9</td></tr>
        </table>
        """
        ref_json = TS.parse_html_tables(ref_html)[0].to_json_dict()
        self.assertFalse(any(c.get("is_header") for c in ref_json["cells"]))
        res = TS.score_html_against_json(ref_json, pred_html)
        self.assertEqual(res["f1_cell"], 1.0)
        self.assertEqual(res["triple_f1"], 1.0)
        # Multi-table path also aligns legacy refs lacking is_header.
        res_multi = TS.score_html_against_json([ref_json, ref_json], pred_html + pred_html)
        self.assertEqual(res_multi["triple_f1"], 1.0)

    def test_astra_r2_scorer_fixes(self):
        # 1. Normalization idempotence: strip bidi before NFC.
        s = "A\u061c\u0301"
        n1 = TS.normalize_cell_text(s)
        self.assertEqual(n1, "\u00c1")
        self.assertEqual(TS.normalize_cell_text(n1), n1)

        # 2. Arabic decimal/thousands separators recognized as numeric.
        self.assertTrue(TS.is_numeric_cell("١٢٣٫٤"))
        self.assertTrue(TS.is_numeric_cell("١٬٢٣٤"))

        # 3. String "false" for is_header is NOT treated as True.
        t_bool = TS.CanonicalTable.from_json({
            "cells": [{"row": 0, "col": 0, "text": "x", "is_header": "false"}]
        })
        self.assertFalse(t_bool.cells[0].is_header)

        # 4. Symmetric 2D alignment beats asymmetric 1-way counterexample.
        r_sym = TS.CanonicalTable.from_json({"cells": [
            {"row": 0, "col": 0, "text": "1"}, {"row": 0, "col": 1, "text": "1"},
            {"row": 1, "col": 0, "text": "2"}, {"row": 1, "col": 1, "text": "1"},
        ]})
        p_sym = TS.CanonicalTable.from_json({"cells": [
            {"row": 0, "col": 0, "text": "2"}, {"row": 0, "col": 1, "text": "1"},
            {"row": 1, "col": 0, "text": "1"}, {"row": 1, "col": 1, "text": "3"},
        ]})
        fwd = TS.score_table(r_sym, p_sym)
        rev = TS.score_table(p_sym, r_sym)
        self.assertAlmostEqual(fwd["f1_cell"], rev["f1_cell"], places=12)
        self.assertGreaterEqual(fwd["f1_cell"], 0.5)

        # 5. Numeric precision/F1 catch fabricated extra numeric tables.
        t_num = TS.parse_html_tables("<table><tr><th>Item</th><th>Qty</th></tr><tr><td>A</td><td>10</td></tr></table>")[0]
        t_fake = TS.parse_html_tables("<table><tr><th>X</th><th>Y</th></tr><tr><td>B</td><td>99</td></tr></table>")[0]
        sm_extra = TS.score_tables([t_num], [t_num, t_fake])
        self.assertEqual(sm_extra["exact_numeric_cell_accuracy"], 1.0)
        self.assertAlmostEqual(sm_extra["numeric_precision"], 0.5, places=12)
        self.assertAlmostEqual(sm_extra["numeric_f1"], 2 / 3, places=12)

        # 6. Cross-table swap cannot earn triple_f1 credit.
        t_a = TS.parse_html_tables("<table><tr><th>H</th><th>V</th></tr><tr><td>alpha</td><td>1</td></tr></table>")[0]
        t_b = TS.parse_html_tables("<table><tr><th>H</th><th>V</th></tr><tr><td>beta</td><td>2</td></tr></table>")[0]
        swapped = TS.score_tables([t_a, t_b], [t_b, t_a])
        self.assertLess(swapped["triple_f1"], 1.0)

        # 7. Mixed legacy (is_header-less) + annotated table apply header_end_override per pair.
        t_leg_ref = TS.CanonicalTable.from_json({"cells": [
            {"row": 0, "col": 0, "text": "K"}, {"row": 0, "col": 1, "text": "Val"},
            {"row": 1, "col": 0, "text": "R"}, {"row": 1, "col": 1, "text": "5"},
        ]})
        t_leg_pred = TS.parse_html_tables("<table><tr><th>K</th><th>Val</th></tr><tr><td>R</td><td>5</td></tr></table>")[0]
        t_ann = TS.parse_html_tables("<table><tr><th>X</th><th>Y</th></tr><tr><td>Z</td><td>7</td></tr></table>")[0]
        mixed = TS.score_tables([t_leg_ref, t_ann], [t_leg_pred, t_ann])
        self.assertEqual(mixed["triple_f1"], 1.0)

    def test_untrusted_html_ignores_internal_data_archiveocr_attrs(self):
        # Untrusted model HTML must NOT be able to stack multiple guesses onto anchor (0, 0).
        exploit = '<table><tr><td>wrong</td><td data-archiveocr-col="0">right</td></tr></table>'
        parsed = TS.parse_html_tables(exploit)
        anchors = [(c.row, c.col) for c in parsed[0].cells]
        self.assertEqual(anchors, [(0, 0), (0, 1)])
        # Gap attr is also ignored on untrusted predictions.
        gap_exploit = '<table><tr><td data-archiveocr-gap="1"></td><td>x</td></tr></table>'
        g_parsed = TS.parse_html_tables(gap_exploit)
        self.assertEqual([(c.row, c.col) for c in g_parsed[0].cells], [(0, 0), (0, 1)])


if __name__ == "__main__":
    unittest.main()
