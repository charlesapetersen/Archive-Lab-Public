#!/usr/bin/env python3
"""Deterministic fetch, SHA-256 verification, and disjointness checker for ArchiveOCR-Dev v1.0.

- Verifies all dev sources use open CC0/CC-BY/PDM licenses only.
- Supports strict disjointness checking against optional offline holdout files
  (`--holdout-ids-file`, `--ext-manifest`, `--strata-meta`).
- Enforces that POPP is restricted strictly to Category 3 Public Dev.
- Provides deterministic offline SHA-256 verification (`--verify-only`).
"""
from __future__ import annotations

import argparse
import hashlib
import io
import json
from pathlib import Path
import re
import sys
import tarfile
from typing import Any
from urllib.parse import unquote, urlsplit
import urllib.request
import xml.etree.ElementTree as ET
import zipfile

HERE = Path(__file__).resolve().parent
DEFAULT_MANIFEST = HERE / "dev_manifest.json"
DEFAULT_DEST = Path.cwd() / "archiveocr-dev-v1.0"

ACQUISITION_MEDIA = frozenset({"microfilm", "direct_scan", "photocopy", "carbon", "stencil_mimeo", "unknown"})
ALLOWED_LICENSES = frozenset({"CC0-1.0", "CC-BY-4.0", "CC-BY-3.0", "PDM-1.0"})
SHA256_RE = re.compile(r"[0-9a-f]{64}")
MD5_RE = re.compile(r"[0-9a-f]{32}")
_EEBO_ID_RE = re.compile(r"\bA\d{5}\b", re.I)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def md5_file(path: Path) -> str:
    h = hashlib.md5()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def load_manifest(path: Path = DEFAULT_MANIFEST) -> dict[str, Any]:
    return json.loads(path.read_text(encoding="utf-8"))


def iter_sources(manifest: dict[str, Any]):
    for cat_key, cat in manifest.get("categories", {}).items():
        for src in cat.get("sources", []):
            yield cat_key, cat, src


def _is_https_url(value: Any) -> bool:
    return isinstance(value, str) and urlsplit(value).scheme == "https" and bool(urlsplit(value).hostname)


def _source_url_keys(values: list[Any]) -> set[str]:
    keys = set()
    for value in values:
        text = unquote(str(value or "")).strip().casefold()
        if not text:
            continue
        url = urlsplit(text)
        if url.hostname:
            keys.add(f"{url.hostname}{url.path.rstrip('/')}")
        if doi := re.search(r"\b10\.\d{4,9}/[^\s?#]+", text):
            keys.add(f"doi:{doi[0].rstrip('/')}")
        if url.hostname in {"zenodo.org", "www.zenodo.org"}:
            record = re.match(r"/(?:api/)?records?/(\d+)(?:/|$)", url.path)
            if record:
                keys.add(f"doi:10.5281/zenodo.{record[1]}")
    return keys


def _cluster_ids(value: str) -> set[str]:
    full = value.strip().casefold()
    return {full, full.partition(":")[2]} - {""}


def _all_source_urls(src: dict[str, Any]) -> list[Any]:
    urls: list[Any] = [src.get(key) for key in ("url", "url_images", "download_url", "doi")]
    urls.extend(src.get("additional_download_urls", []))
    for arch in src.get("upstream_archives", []) or []:
        if isinstance(arch, dict) and arch.get("url"):
            urls.append(arch["url"])
    for page in src.get("pages", []) or []:
        if not isinstance(page, dict):
            continue
        for fmeta in (page.get("files") or {}).values():
            if isinstance(fmeta, dict) and fmeta.get("url"):
                urls.append(fmeta["url"])
    return urls


def validate_manifest_schema(manifest: dict[str, Any]) -> list[str]:
    """Validate structure, page budget, licensing, pinned upstream URLs/hashes, and POPP placement."""
    errors: list[str] = []
    cats = manifest.get("categories", {})
    if len(cats) != 6:
        errors.append(f"Expected 6 categories, found {len(cats)}")

    total_pages = 0
    seen_ids: set[str] = set()
    for cat_key, cat, src in iter_sources(manifest):
        sid = src.get("source_id", "")
        if not sid:
            errors.append(f"{cat_key}: missing source_id")
        elif sid in seen_ids:
            errors.append(f"Duplicate source_id: {sid}")
        seen_ids.add(sid)

        lic = src.get("license", "")
        if lic not in ALLOWED_LICENSES:
            errors.append(f"{sid}: license {lic!r} not in allowed open licenses {sorted(ALLOWED_LICENSES)}")

        if src.get("acquisition_medium") not in ACQUISITION_MEDIA:
            errors.append(f"{sid}: invalid acquisition_medium")
        extras = src.get("additional_download_urls", [])
        if not _is_https_url(src.get("download_url")) or not isinstance(extras, list) or not all(
            _is_https_url(url) for url in extras
        ):
            errors.append(f"{sid}: missing or invalid upstream download URL")
        evidence = src.get("license_evidence")
        for kind in ("image", "transcription"):
            receipt = evidence.get(kind) if isinstance(evidence, dict) else None
            if (not isinstance(receipt, dict) or receipt.get("license") not in ALLOWED_LICENSES
                    or not _is_https_url(receipt.get("url"))):
                errors.append(f"{sid}: missing or invalid {kind} license evidence")

        pc = int(src.get("page_count", 0))
        if pc <= 0:
            errors.append(f"{sid}: page_count must be > 0, got {pc}")
        total_pages += pc

        is_popp = "popp" in sid.lower() or "popp" in str(src.get("archive", "")).lower() or "popp" in str(src.get("url", "")).lower()
        if is_popp and cat_key != "3_tables_ledgers":
            errors.append(f"{sid}: POPP source allowed in 3_tables_ledgers dev only, found in {cat_key}")

        if src.get("sha256") is not None:
            digest = str(src["sha256"])
            if not SHA256_RE.fullmatch(digest):
                errors.append(f"{sid}: invalid sha256 pin {digest!r}")

        up_archives = src.get("upstream_archives")
        if not isinstance(up_archives, list) or not up_archives:
            errors.append(f"{sid}: missing upstream_archives reconstruction pins")
        else:
            for idx, arch in enumerate(up_archives):
                if not isinstance(arch, dict) or not _is_https_url(arch.get("url")):
                    errors.append(f"{sid}: upstream_archives[{idx}] missing valid https url")
                    continue
                has_sha = isinstance(arch.get("sha256"), str) and bool(SHA256_RE.fullmatch(arch["sha256"]))
                has_md5 = isinstance(arch.get("md5"), str) and bool(MD5_RE.fullmatch(arch["md5"]))
                if not (has_sha or has_md5):
                    errors.append(f"{sid}: upstream_archives[{idx}] missing valid sha256 or md5 pin")

        pages = src.get("pages")
        if not isinstance(pages, list) or len(pages) != pc:
            errors.append(f"{sid}: pages list length ({len(pages) if isinstance(pages, list) else 'missing'}) != page_count ({pc})")
        else:
            expected_pids = list(src.get("page_ids") or [])
            actual_pids = [p.get("page_id") for p in pages if isinstance(p, dict)]
            if expected_pids and actual_pids != expected_pids:
                errors.append(f"{sid}: pages[].page_id does not match page_ids")
            for p in pages:
                if not isinstance(p, dict) or not p.get("page_id"):
                    errors.append(f"{sid}: invalid page record in pages")
                    continue
                files = p.get("files")
                if not isinstance(files, dict) or not files:
                    errors.append(f"{sid}/{p['page_id']}: missing pinned files map")
                    continue
                for fname, fmeta in files.items():
                    if not isinstance(fmeta, dict):
                        errors.append(f"{sid}/{p['page_id']}/{fname}: invalid file metadata")
                        continue
                    if not isinstance(fmeta.get("sha256"), str) or not SHA256_RE.fullmatch(fmeta["sha256"]):
                        errors.append(f"{sid}/{p['page_id']}/{fname}: invalid output sha256 pin")
                    if int(fmeta.get("bytes") or 0) <= 0:
                        errors.append(f"{sid}/{p['page_id']}/{fname}: missing positive bytes count")
                    spath = str(fmeta.get("source_path") or "")
                    furl = fmeta.get("url")
                    if furl is not None and not _is_https_url(furl):
                        errors.append(f"{sid}/{p['page_id']}/{fname}: invalid https file url {furl!r}")
                    if spath.startswith("http") and not _is_https_url(spath):
                        errors.append(f"{sid}/{p['page_id']}/{fname}: non-https source_path {spath!r}")
                    if spath.startswith("https://") and not (
                        isinstance(fmeta.get("upstream_sha256"), str)
                        and SHA256_RE.fullmatch(fmeta["upstream_sha256"])
                    ):
                        errors.append(f"{sid}/{p['page_id']}/{fname}: direct url file missing valid upstream_sha256")
                    if not spath and not furl:
                        errors.append(f"{sid}/{p['page_id']}/{fname}: missing source_path/url")

    for cat_key, cat in cats.items():
        n_src = len(cat.get("sources", []))
        if not (1 <= n_src <= 2):
            errors.append(f"{cat_key}: expected 1-2 sources, found {n_src}")

    declared_total = manifest.get("total_pages")
    if declared_total != total_pages:
        errors.append(f"Declared total_pages={declared_total} does not match sum={total_pages}")
    if not (100 <= total_pages <= 120):
        errors.append(f"total_pages={total_pages} outside target range [100, 120]")
    return errors

def _load_holdout_ids(holdout_ids_file: Path | None) -> set[str]:
    if holdout_ids_file is None or not holdout_ids_file.exists():
        return set()
    ids: set[str] = set()
    for line in holdout_ids_file.read_text(encoding="utf-8").splitlines():
        item = line.strip()
        if not item or item.startswith("#"):
            continue
        ids.add(item.upper())
    return ids


def check_disjointness(
    manifest: dict[str, Any],
    ext_manifest_path: Path | None = None,
    strata_meta_path: Path | None = None,
    holdout_ids_file: Path | None = None,
) -> dict[str, Any]:
    """Check strict disjointness against optional offline holdout files."""
    errors: list[str] = []
    holdout_sources: set[str] = set()
    holdout_urls: set[str] = set()
    holdout_hashes: set[str] = set()
    holdout_ids: set[str] = _load_holdout_ids(holdout_ids_file)
    supplied_aliases = {alias for item in holdout_ids for alias in _cluster_ids(item)}

    if ext_manifest_path is not None and ext_manifest_path.exists():
        for line in ext_manifest_path.read_text(encoding="utf-8").splitlines():
            if not line.strip():
                continue
            row = json.loads(line)
            if row.get("source"):
                holdout_sources.add(str(row["source"]).lower())
            for ufield in ("work_url", "reference_url", "edition_url", "item_url", "source_url", "url", "doi"):
                u = row.get(ufield)
                if u:
                    holdout_urls.update(_source_url_keys([u]))
                    for m in _EEBO_ID_RE.findall(str(u)):
                        holdout_ids.add(m.upper())
            for hfield in ("image_sha256", "source_pdf_sha256", "reference_xml_sha256", "truth_sha256"):
                hv = row.get(hfield)
                if hv:
                    holdout_hashes.add(str(hv).lower())
            for m in _EEBO_ID_RE.findall(str(row.get("source", ""))):
                holdout_ids.add(m.upper())

    holdout_clusters: set[str] = set()
    if strata_meta_path is not None and strata_meta_path.exists():
        meta = json.loads(strata_meta_path.read_text(encoding="utf-8"))
        for cid in meta.get("clusters", {}):
            holdout_clusters.update(_cluster_ids(str(cid)))
            for m in _EEBO_ID_RE.findall(str(cid)):
                holdout_ids.add(m.upper())

    checked = 0
    for _cat_key, _cat, src in iter_sources(manifest):
        checked += 1
        sid = str(src.get("source_id", ""))
        wid = str(src.get("work_id", ""))
        urls = _all_source_urls(src)
        sha = src.get("sha256")

        if sid.lower() in holdout_sources or wid.lower() in holdout_sources:
            errors.append(f"{sid}: source_id/work_id overlaps supplied holdout manifest")
        if (_cluster_ids(sid) | _cluster_ids(wid)) & holdout_clusters:
            errors.append(f"{sid}: overlaps supplied cluster metadata")
        if overlap := (_cluster_ids(sid) | _cluster_ids(wid)) & supplied_aliases:
            errors.append(f"{sid}: overlaps supplied holdout ID ({min(overlap).upper()})")
        if _source_url_keys(urls) & holdout_urls:
            errors.append(f"{sid}: URL/DOI overlaps supplied holdout manifest")
        if sha and str(sha).lower() in holdout_hashes:
            errors.append(f"{sid}: sha256 overlaps supplied holdout manifest: {sha}")
        for m in _EEBO_ID_RE.findall(f"{sid} {wid} {urls}"):
            if m.upper() in holdout_ids:
                errors.append(f"{sid}: work ID {m.upper()} overlaps supplied holdout ID")

    return {
        "ok": len(errors) == 0,
        "checked_sources": checked,
        "holdout_sources_count": len(holdout_sources),
        "holdout_ids_count": len(holdout_ids),
        "holdout_hashes_count": len(holdout_hashes),
        "errors": errors,
    }


def _verify_reconstructed_dir(src: dict[str, Any], src_dir: Path) -> tuple[bool, list[str], int]:
    """Verify all pinned page files inside a reconstructed `<dest>/<source_id>/` directory."""
    sid = src["source_id"]
    pages = src.get("pages") or []
    if not pages:
        return False, [f"{sid}: manifest lacks pinned pages list for directory verification"], 0
    mismatches: list[str] = []
    verified_files = 0
    for page in pages:
        for fname, fmeta in (page.get("files") or {}).items():
            fpath = src_dir / fname
            if not fpath.is_file():
                mismatches.append(f"{sid}: missing reconstructed file {fname}")
                continue
            actual = sha256_file(fpath)
            expected = str(fmeta["sha256"]).lower()
            if actual.lower() != expected:
                mismatches.append(f"{sid}/{fname}: sha256 mismatch expected={expected} actual={actual}")
            else:
                verified_files += 1
    return len(mismatches) == 0, mismatches, verified_files


def verify_local_files(
    manifest: dict[str, Any],
    dest_dir: Path,
    *,
    strict: bool = False,
) -> dict[str, Any]:
    """Verify reconstructed source page directories or curated archives in `dest_dir`."""
    verified = 0
    verified_reconstructed = 0
    verified_archives = 0
    unpinned = 0
    missing = 0
    mismatches: list[str] = []
    missing_ids: list[str] = []

    for _cat_key, _cat, src in iter_sources(manifest):
        sid = src["source_id"]
        recon_dir = dest_dir / sid
        if recon_dir.is_dir():
            ok_dir, dir_errs, _n_files = _verify_reconstructed_dir(src, recon_dir)
            if ok_dir:
                verified += 1
                verified_reconstructed += 1
            else:
                mismatches.extend(dir_errs)
            continue

        expected = src.get("sha256")
        if not expected:
            unpinned += 1
            if strict:
                mismatches.append(f"{sid}: missing sha256 pin (strict mode)")
            continue
        candidate = dest_dir / f"{sid}.tar.gz"
        if not candidate.exists():
            missing += 1
            missing_ids.append(sid)
            continue
        actual = sha256_file(candidate)
        if actual.lower() != str(expected).lower():
            mismatches.append(f"{sid}: sha256 mismatch expected={expected} actual={actual}")
        else:
            verified += 1
            verified_archives += 1

    ok = (len(mismatches) == 0) and (missing == 0 if strict else True)
    return {
        "ok": ok,
        "dest_dir": str(dest_dir),
        "verified": verified,
        "verified_reconstructed": verified_reconstructed,
        "verified_archives": verified_archives,
        "unpinned": unpinned,
        "missing": missing,
        "missing_ids": missing_ids,
        "mismatches": mismatches,
    }


def build_fetch_plan(manifest: dict[str, Any], dest_dir: Path) -> dict[str, Any]:
    entries = []
    for cat_key, _cat, src in iter_sources(manifest):
        direct_files = []
        pinned_outputs = 0
        for page in src.get("pages") or []:
            for fname, fmeta in (page.get("files") or {}).items():
                pinned_outputs += 1
                if fmeta.get("url"):
                    direct_files.append({
                        "page_id": page["page_id"],
                        "filename": fname,
                        "url": fmeta["url"],
                        "upstream_sha256": fmeta.get("upstream_sha256"),
                        "output_sha256": fmeta["sha256"],
                    })
        entries.append({
            "source_id": src["source_id"],
            "category": cat_key,
            "license": src["license"],
            "page_count": src["page_count"],
            "pinned_output_files": pinned_outputs,
            "url": src["url"],
            "download_url": src["download_url"],
            "additional_download_urls": src.get("additional_download_urls", []),
            "upstream_archives": src.get("upstream_archives", []),
            "direct_file_urls": direct_files,
            "transform": src.get("transform"),
            "sha256": src.get("sha256"),
            "fetch_status": src.get("fetch_status", "awaiting_fetch"),
            "reconstructed_dir": str(dest_dir / src["source_id"]),
            "dest_path": str(dest_dir / f"{src['source_id']}.tar.gz"),
        })
    return {
        "harness_name": manifest.get("harness_name"),
        "total_pages": manifest.get("total_pages"),
        "source_count": len(entries),
        "entries": entries,
    }


def _safe_member_key(path_str: str) -> str:
    norm = path_str.replace("\\", "/").lstrip("./")
    parts = [p for p in norm.split("/") if p]
    if any(p == ".." for p in parts):
        raise ValueError(f"Refusing unsafe archive member path: {path_str!r}")
    return "/".join(parts)


def _download_bytes(url: str, *, timeout: int = 60) -> bytes:
    if not _is_https_url(url):
        raise ValueError(f"Refusing non-HTTPS upstream URL: {url!r}")
    req = urllib.request.Request(url, headers={"User-Agent": "ArchiveOCR-Dev/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def _fetch_verified_file(
    url: str,
    cache_path: Path,
    *,
    expected_sha256: str | None = None,
    expected_md5: str | None = None,
    timeout: int = 60,
) -> Path:
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    if not cache_path.is_file():
        data = _download_bytes(url, timeout=timeout)
        tmp = cache_path.with_suffix(cache_path.suffix + ".part")
        tmp.write_bytes(data)
        tmp.replace(cache_path)
    if expected_sha256:
        actual = sha256_file(cache_path)
        if actual.lower() != expected_sha256.lower():
            raise ValueError(
                f"Upstream SHA-256 mismatch for {url}: expected={expected_sha256} actual={actual}"
            )
    if expected_md5:
        actual_md5 = md5_file(cache_path)
        if actual_md5.lower() != expected_md5.lower():
            raise ValueError(
                f"Upstream MD5 mismatch for {url}: expected={expected_md5} actual={actual_md5}"
            )
    return cache_path


def _read_member_from_archives(archive_paths: list[Path], source_path: str) -> bytes:
    target = _safe_member_key(source_path)
    target_no_top = target.split("/", 1)[1] if "/" in target else target
    for apath in archive_paths:
        if zipfile.is_zipfile(apath):
            with zipfile.ZipFile(apath, "r") as zf:
                names = zf.namelist()
                index = {_safe_member_key(n): n for n in names if not n.endswith("/")}
                if target in index:
                    return zf.read(index[target])
                for norm, orig in index.items():
                    if norm.endswith("/" + target) or norm == target_no_top or norm.endswith("/" + target_no_top):
                        return zf.read(orig)
        elif tarfile.is_tarfile(apath):
            with tarfile.open(apath, "r:*") as tf:
                members = [m for m in tf.getmembers() if m.isfile()]
                index = {_safe_member_key(m.name): m for m in members}
                if target in index:
                    fh = tf.extractfile(index[target])
                    if fh is not None:
                        return fh.read()
                for norm, member in index.items():
                    if norm.endswith("/" + target) or norm == target_no_top or norm.endswith("/" + target_no_top):
                        fh = tf.extractfile(member)
                        if fh is not None:
                            return fh.read()
    raise FileNotFoundError(f"Archive member not found: {source_path!r} in {[str(p) for p in archive_paths]}")


def _apply_reconstruct_transform(
    kind: str | None,
    fname: str,
    raw_bytes: bytes,
    *,
    paired_xml_bytes: bytes | None = None,
) -> bytes:
    if not kind:
        return raw_bytes
    if kind == "reencode_tiff_to_jpeg_q95" and fname.lower().endswith(".jpg"):
        from PIL import Image

        with Image.open(io.BytesIO(raw_bytes)) as im:
            rgb = im.convert("RGB")
            buf = io.BytesIO()
            rgb.save(buf, format="JPEG", quality=95)
            return buf.getvalue()
    if kind == "crop_left_400_rectos_q95" and fname.lower().endswith(".jpg"):
        stem = Path(fname).stem
        if stem in {"0001_94", "0013_106", "0017_110", "0025_118"}:
            from PIL import Image

            with Image.open(io.BytesIO(raw_bytes)) as im:
                rgb = im.convert("RGB")
                cropped = rgb.crop((400, 0, rgb.width, rgb.height))
                buf = io.BytesIO()
                cropped.save(buf, format="JPEG", quality=95)
                return buf.getvalue()
        return raw_bytes
    if kind == "crop_right_leaf_q95" and paired_xml_bytes is not None:
        root = ET.fromstring(paired_xml_bytes)
        min_x = None
        lines_out: list[str] = []
        for el in root.iter():
            tag = el.tag.rsplit("}", 1)[-1]
            if tag == "TextRegion":
                coords = el.find("{*}Coords")
                pts = []
                if coords is not None and coords.get("points"):
                    for tok in coords.get("points", "").split():
                        if "," in tok:
                            xs, _ys = tok.split(",", 1)
                            pts.append(int(xs))
                if pts and min(pts) >= 1500:
                    if min_x is None or min(pts) < min_x:
                        min_x = min(pts)
                    for tl in el.findall("{*}TextLine"):
                        u = tl.find(".//{*}Unicode")
                        if u is not None and u.text and u.text.strip():
                            lines_out.append(u.text.strip())
        if fname.lower().endswith(".txt"):
            return ("\n".join(lines_out) + "\n").encode("utf-8")
        if fname.lower().endswith(".jpg") and min_x is not None:
            from PIL import Image

            with Image.open(io.BytesIO(raw_bytes)) as im:
                rgb = im.convert("RGB")
                left = max(0, min_x - 40)
                cropped = rgb.crop((left, 0, rgb.width, rgb.height))
                buf = io.BytesIO()
                cropped.save(buf, format="JPEG", quality=95)
                return buf.getvalue()
    return raw_bytes


def reconstruct_source(
    src: dict[str, Any],
    dest_dir: Path,
    *,
    cache_dir: Path | None = None,
    timeout: int = 60,
    verify_outputs: bool = True,
) -> dict[str, Any]:
    """Reconstruct a single Dev source's promised pages directly from pinned upstream URLs."""
    sid = src["source_id"]
    pages = src.get("pages") or []
    if not pages:
        raise ValueError(f"{sid}: manifest lacks pinned pages list")
    out_dir = dest_dir / sid
    out_dir.mkdir(parents=True, exist_ok=True)
    cdir = (cache_dir or (dest_dir / "_upstream_cache")) / sid
    cdir.mkdir(parents=True, exist_ok=True)

    # Check if any file needs archive extraction vs direct per-file URL.
    needs_archive = any(
        not fmeta.get("url")
        for page in pages
        for fmeta in (page.get("files") or {}).values()
    )
    archive_paths: list[Path] = []
    if needs_archive:
        for idx, arch in enumerate(src.get("upstream_archives") or []):
            aname = Path(str(arch.get("name") or f"archive_{idx}")).name
            apath = _fetch_verified_file(
                arch["url"],
                cdir / aname,
                expected_sha256=arch.get("sha256"),
                expected_md5=arch.get("md5"),
                timeout=timeout,
            )
            archive_paths.append(apath)

    transform_kind = (src.get("transform") or {}).get("kind") if isinstance(src.get("transform"), dict) else None
    written = 0
    mismatches: list[str] = []
    for page in pages:
        files_map = page.get("files") or {}
        paired_xml: bytes | None = None
        for fname, fmeta in files_map.items():
            if fname.lower().endswith(".xml"):
                if fmeta.get("url"):
                    xp = _fetch_verified_file(
                        fmeta["url"],
                        cdir / fname,
                        expected_sha256=fmeta.get("upstream_sha256"),
                        timeout=timeout,
                    )
                    paired_xml = xp.read_bytes()
                else:
                    paired_xml = _read_member_from_archives(archive_paths, fmeta["source_path"])

        for fname, fmeta in sorted(files_map.items()):
            dest_file = out_dir / fname
            if fmeta.get("url"):
                cached = _fetch_verified_file(
                    fmeta["url"],
                    cdir / f"upstream_{Path(fname).name}",
                    expected_sha256=fmeta.get("upstream_sha256"),
                    timeout=timeout,
                )
                raw = cached.read_bytes()
            else:
                raw = _read_member_from_archives(archive_paths, fmeta["source_path"])

            out_bytes = _apply_reconstruct_transform(
                transform_kind, fname, raw, paired_xml_bytes=paired_xml
            )
            dest_file.write_bytes(out_bytes)
            written += 1
            if verify_outputs:
                actual = hashlib.sha256(out_bytes).hexdigest()
                expected = str(fmeta["sha256"]).lower()
                if actual != expected:
                    mismatches.append(
                        f"{sid}/{fname}: output sha256 mismatch expected={expected} actual={actual}"
                    )

    receipt = {
        "source_id": sid,
        "reconstructed_from_upstream": True,
        "upstream_archives": src.get("upstream_archives", []),
        "pages": pages,
    }
    (out_dir / "source.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
    return {
        "source_id": sid,
        "ok": len(mismatches) == 0,
        "out_dir": str(out_dir),
        "files_written": written,
        "mismatches": mismatches,
    }


def reconstruct_all(
    manifest: dict[str, Any],
    dest_dir: Path,
    *,
    source_ids: list[str] | None = None,
    cache_dir: Path | None = None,
    timeout: int = 60,
) -> dict[str, Any]:
    wanted = set(source_ids or [])
    results = []
    errors = []
    for _cat_key, _cat, src in iter_sources(manifest):
        sid = src["source_id"]
        if wanted and sid not in wanted:
            continue
        res = reconstruct_source(src, dest_dir, cache_dir=cache_dir, timeout=timeout)
        results.append(res)
        errors.extend(res["mismatches"])
    return {
        "ok": len(errors) == 0 and (len(results) == len(wanted) if wanted else len(results) == 12),
        "reconstructed_sources": len(results),
        "results": results,
        "errors": errors,
    }

def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="ArchiveOCR-Dev v1.0 fetch, reconstruction, hash verify & disjointness CLI.")
    ap.add_argument("--manifest", type=Path, default=DEFAULT_MANIFEST)
    ap.add_argument("--dest", type=Path, default=DEFAULT_DEST)
    ap.add_argument("--dry-run", action="store_true", help="Print deterministic upstream reconstruction plan without network access.")
    ap.add_argument("--check-disjoint", action="store_true", help="Check strict disjointness against optional offline holdout files.")
    ap.add_argument("--verify-only", action="store_true", help="Verify local reconstructed page files or archive SHA-256 pins offline.")
    ap.add_argument("--reconstruct", action="store_true", help="Reconstruct promised pages directly from pinned upstream URLs & hashes.")
    ap.add_argument("--source-id", action="append", default=[], help="Limit --reconstruct to one or more source_ids.")
    ap.add_argument("--cache-dir", type=Path, default=None, help="Optional cache directory for upstream downloads during --reconstruct.")
    ap.add_argument("--strict", action="store_true", help="Fail closed on unpinned hashes or missing files.")
    ap.add_argument("--holdout-ids-file", type=Path, default=None, help="Optional file of offline holdout IDs (one per line).")
    ap.add_argument("--ext-manifest", type=Path, default=None, help="Optional offline holdout JSONL manifest.")
    ap.add_argument("--strata-meta", type=Path, default=None, help="Optional offline cluster metadata JSON.")
    args = ap.parse_args(argv)

    manifest = load_manifest(args.manifest)
    schema_errors = validate_manifest_schema(manifest)
    if schema_errors:
        print(json.dumps({"ok": False, "schema_errors": schema_errors}, indent=2))
        return 1

    out: dict[str, Any] = {"ok": True, "schema_ok": True}
    exit_code = 0

    if args.check_disjoint or (not args.dry_run and not args.verify_only and not args.reconstruct):
        dj = check_disjointness(
            manifest,
            ext_manifest_path=args.ext_manifest,
            strata_meta_path=args.strata_meta,
            holdout_ids_file=args.holdout_ids_file,
        )
        out["disjointness"] = dj
        if not dj["ok"]:
            out["ok"] = False
            exit_code = 1

    if args.reconstruct:
        rr = reconstruct_all(
            manifest,
            args.dest,
            source_ids=args.source_id or None,
            cache_dir=args.cache_dir,
        )
        out["reconstruct"] = rr
        if not rr["ok"]:
            out["ok"] = False
            exit_code = 1

    if args.verify_only:
        vr = verify_local_files(manifest, args.dest, strict=args.strict)
        out["verify"] = vr
        if not vr["ok"]:
            out["ok"] = False
            exit_code = 1

    if args.dry_run or (not args.check_disjoint and not args.verify_only and not args.reconstruct):
        out["fetch_plan"] = build_fetch_plan(manifest, args.dest)

    print(json.dumps(out, indent=2))
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
