"""Private mlx-vlm worker for Archive Processor's app-managed local models.

LocalModelSupervisor.swift is the only thing that starts it, one model at a time: the model and its pinned revision
arrive in ARCHIVE_MODEL_REPO and ARCHIVE_MODEL_REVISION, the per-launch secret in ARCHIVE_MODEL_SECRET.

Two requests: POST /read (one image and a prompt, the label reader's) and POST /v1/chat/completions, the subset of the
OpenAI API the app's client for a model on this Mac sends (W49.proc-managed-local-ocr): one user message of text and
data-URL JPEG parts, max_tokens, temperature, repetition_penalty, enable_thinking, and stream (server-sent events).
"""
import base64
import gc
from hashlib import file_digest, sha256
import hmac
import http.client
from importlib import import_module
import io
import json
import math
import os
import re
import secrets
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unicodedata
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlparse
from urllib.request import HTTPRedirectHandler, Request, build_opener, urlopen

MODEL = os.environ["ARCHIVE_MODEL_REPO"]
REVISION = os.environ["ARCHIVE_MODEL_REVISION"]
RUNTIME = (os.environ.get("ARCHIVE_MODEL_RUNTIME") or "mlx-standard").strip()
SUBPATH = (os.environ.get("ARCHIVE_MODEL_SUBPATH") or "").strip("/")
FILES = json.loads(os.environ.get("ARCHIVE_MODEL_FILES", "{}"))
QUANTIZE_BITS = int(os.environ.get("ARCHIVE_MODEL_QUANTIZE_BITS") or "0")
SEQUENTIAL_IMAGE_POSITIONS = os.environ.get("ARCHIVE_MODEL_SEQUENTIAL_IMAGE_POSITIONS") == "1"
_RAW_DEFAULT_PENALTY = (os.environ.get("ARCHIVE_MODEL_DEFAULT_REPETITION_PENALTY") or "").strip()
DEFAULT_REPETITION_PENALTY = float(_RAW_DEFAULT_PENALTY) if _RAW_DEFAULT_PENALTY else None
STOP_TOKEN_IDS = [int(t) for t in json.loads(os.environ.get("ARCHIVE_MODEL_STOP_TOKEN_IDS") or "[]")]
LOGIT_BIAS = {int(k): float(v) for k, v in json.loads(os.environ.get("ARCHIVE_MODEL_LOGIT_BIAS") or "{}").items()}
SKIP_SPECIAL_TOKENS = os.environ.get("ARCHIVE_MODEL_SKIP_SPECIAL_TOKENS", "1") != "0"
DOCLANG_CONVERT = os.environ.get("ARCHIVE_MODEL_DOCLANG_CONVERT") == "1"
KRAKEN_RECOGNIZER = (os.environ.get("ARCHIVE_KRAKEN_RECOGNIZER") or "").strip()
KRAKEN_SEGMENTER = (os.environ.get("ARCHIVE_KRAKEN_SEGMENTER") or "").strip()
KRAKEN_TEXT_DIRECTION = (os.environ.get("ARCHIVE_KRAKEN_TEXT_DIRECTION") or "horizontal-lr").strip()
KRAKEN_VISUAL_RTL = os.environ.get("ARCHIVE_KRAKEN_VISUAL_RTL") == "1"
KRAKEN_ALLOWED_HOSTS = ("zenodo.org",)
LLAMA_SERVER_BIN = (os.environ.get("ARCHIVE_LLAMA_SERVER_BIN") or "").strip()
GGUF_MODEL = (os.environ.get("ARCHIVE_GGUF_MODEL") or "").strip()
GGUF_MMPROJ = (os.environ.get("ARCHIVE_GGUF_MMPROJ") or "").strip()
GGUF_CTX_SIZE = int(os.environ.get("ARCHIVE_GGUF_CTX_SIZE") or "4096")
GGUF_MAX_TOKENS = int(os.environ.get("ARCHIVE_GGUF_MAX_TOKENS") or "0")
GGUF_GPU_LAYERS = int(os.environ.get("ARCHIVE_GGUF_GPU_LAYERS") or "99")
GGUF_ALLOWED_HOSTS = ("huggingface.co", "hf.co")
ONNX_ADAPTER = (os.environ.get("ARCHIVE_ONNX_ADAPTER") or "").strip()
ONNX_DETECTOR = (os.environ.get("ARCHIVE_ONNX_DETECTOR") or "").strip()
ONNX_ENCODER = (os.environ.get("ARCHIVE_ONNX_ENCODER") or "").strip()
ONNX_DECODER_PREFILL = (os.environ.get("ARCHIVE_ONNX_DECODER_PREFILL") or "").strip()
ONNX_DECODER_STEP = (os.environ.get("ARCHIVE_ONNX_DECODER_STEP") or "").strip()
ONNX_TOKENIZER = (os.environ.get("ARCHIVE_ONNX_TOKENIZER") or "").strip()
ONNX_LANGS = json.loads(os.environ.get("ARCHIVE_ONNX_LANGS") or '["am"]')
ONNX_ALLOWED_HOSTS = ("huggingface.co", "hf.co", "models.datalab.to")
TESSERACT_BIN = (os.environ.get("ARCHIVE_TESSERACT_BIN") or "").strip()
TESSERACT_LANG = (os.environ.get("ARCHIVE_TESSERACT_LANG") or "").strip()
TESSERACT_PSM = int(os.environ.get("ARCHIVE_TESSERACT_PSM") or "3")
TESSERACT_COLUMN_ORDER = (os.environ.get("ARCHIVE_TESSERACT_COLUMN_ORDER") or "ltr").strip().lower()
TESSERACT_DISABLE_DAWG = os.environ.get("ARCHIVE_TESSERACT_DISABLE_DAWG") == "1"
TESSERACT_SCRIPT_BLOCK = (os.environ.get("ARCHIVE_TESSERACT_SCRIPT_BLOCK") or "").strip()
TESSERACT_ALLOWED_HOSTS = ("huggingface.co", "hf.co", "raw.githubusercontent.com")
MLX_CACHE_LIMIT_BYTES = 128 * 2**20
# The request names its own cap (a label reply is one short JSON object); this bounds what it may ask for.
MAX_TOKENS_CEILING = 8192
# A chat request may carry a page and the page before it, as base64 JPEGs.
MAX_CHAT_BYTES = 40_000_000

HEADER_TIMEOUT = 5
SOCKET_IDLE_TIMEOUT = 15


class RequestReader(io.RawIOBase):
    """Apply one monotonic deadline to the request line and all headers."""

    def __init__(self, connection):
        super().__init__()
        self.connection = connection
        self.deadline = time.monotonic() + HEADER_TIMEOUT

    def readable(self):
        return True

    def readinto(self, buffer):
        if self.deadline is not None:
            remaining = self.deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError("request headers timed out")
            self.connection.settimeout(remaining)
        return self.connection.recv_into(buffer)

    def finish_headers(self):
        if time.monotonic() >= self.deadline:
            raise TimeoutError("request headers timed out")
        self.deadline = None
        self.connection.settimeout(SOCKET_IDLE_TIMEOUT)


class WorkerRequestHandler(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.rfile.close()
        self.request_reader = RequestReader(self.connection)
        self.rfile = io.BufferedReader(self.request_reader)

    def parse_request(self):
        parsed = super().parse_request()
        if parsed:
            self.request_reader.finish_headers()
        return parsed


def quantized_dir():
    hf_home = os.environ.get("HF_HOME") or os.path.expanduser("~/.cache/huggingface")
    repo_dir = os.path.join(hf_home, "hub", "models--" + MODEL.replace("/", "--"))
    return os.path.join(repo_dir, f"mlx-{QUANTIZE_BITS}bit-{REVISION}")


def quantization_staging_cache():
    return os.path.join(os.path.dirname(quantized_dir()), f"staging-{REVISION}")


def has_quantized_weights(path):
    return (
        os.path.isfile(os.path.join(path, ".complete"))
        and os.path.isfile(os.path.join(path, "config.json"))
        and any(name.endswith(".safetensors") for name in os.listdir(path))
    )


def stage_quantized_weights():
    # Fetch without importing MLX. A retry after publication needs only validation and cleanup.
    if not has_quantized_weights(quantized_dir()):
        cache = quantization_staging_cache()
        if os.path.islink(cache) or not os.path.isdir(cache):
            remove_quantization_path(cache)
        snapshot(cache_dir=cache, verify_files=False)


def ensure_mlx_runtime():
    if RUNTIME not in ("mlx-standard", "mlx-compact"):
        raise ValueError(f"LocalModelWorker.py MLX path only supports MLX runtimes, got {RUNTIME!r}")


def kraken_snapshot_dir():
    hf_home = os.environ.get("HF_HOME") or os.path.expanduser("~/.cache/huggingface")
    repo_dir = os.path.join(hf_home, "hub", "models--" + MODEL.replace("/", "--"))
    return os.path.join(repo_dir, "snapshots", REVISION)


def _validate_kraken_filename(filename):
    if not filename or "/" in filename or "\\" in filename or filename in (".", ".."):
        raise ValueError(f"invalid Kraken pack filename: {filename!r}")


def _validate_kraken_url(url):
    parsed = urlparse(url or "")
    host = (parsed.hostname or "").lower()
    if parsed.scheme != "https" or (host not in KRAKEN_ALLOWED_HOSTS and not host.endswith(".zenodo.org")):
        raise ValueError(f"unsupported Kraken download URL: {url!r}")


class _KrakenRedirectHandler(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _validate_kraken_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _kraken_urlopen(req, timeout=180):
    if urlopen is not _ORIG_URLOPEN:
        return urlopen(req, timeout=timeout)
    return build_opener(_KrakenRedirectHandler()).open(req, timeout=timeout)


_ORIG_URLOPEN = urlopen


def _verify_kraken_dir_containment(snap_dir):
    hf_home = os.environ.get("HF_HOME") or os.path.expanduser("~/.cache/huggingface")
    real_home = os.path.realpath(hf_home)
    rel = os.path.relpath(snap_dir, hf_home)
    if rel == os.pardir or rel.startswith(os.pardir + os.sep):
        raise ValueError(f"snapshot path escapes weights store: {snap_dir}")
    cur = hf_home
    for part in rel.split(os.sep):
        cur = os.path.join(cur, part)
        if os.path.islink(cur):
            raise ValueError(f"symlinked Kraken snapshot path refused: {cur}")
    if os.path.exists(snap_dir):
        real_snap = os.path.realpath(snap_dir)
        if real_snap != real_home and not real_snap.startswith(real_home + os.sep):
            raise ValueError(f"Kraken snapshot escapes weights store: {snap_dir}")


def _file_matches_pin(path, expected):
    if not os.path.isfile(path) or os.path.islink(path):
        return False
    with open(path, "rb") as stream:
        return (
            os.fstat(stream.fileno()).st_size == expected["bytes"]
            and file_digest(stream, "sha256").hexdigest() == expected["sha256"]
        )


def download_kraken_files(local_only=False):
    if not FILES or not KRAKEN_RECOGNIZER or KRAKEN_RECOGNIZER not in FILES:
        raise ValueError("Kraken model requires ARCHIVE_KRAKEN_RECOGNIZER pinned in ARCHIVE_MODEL_FILES")
    if KRAKEN_SEGMENTER and KRAKEN_SEGMENTER not in FILES:
        raise ValueError("ARCHIVE_KRAKEN_SEGMENTER must be pinned in ARCHIVE_MODEL_FILES")
    snap_dir = kraken_snapshot_dir()
    _verify_kraken_dir_containment(snap_dir)
    if not local_only:
        os.makedirs(snap_dir, exist_ok=True)
        _verify_kraken_dir_containment(snap_dir)
    for filename, expected in FILES.items():
        _validate_kraken_filename(filename)
        target = os.path.join(snap_dir, filename)
        if os.path.islink(target):
            raise ValueError(f"refusing symlinked Kraken file: {filename}")
        if _file_matches_pin(target, expected):
            continue
        if local_only:
            raise FileNotFoundError(f"pinned Kraken file missing or modified: {filename}")
        url = expected.get("url")
        _validate_kraken_url(url)
        hasher = sha256()
        total = 0
        req = Request(url, headers={"User-Agent": "ArchiveProcessor/1.0"})
        part = None
        try:
            with tempfile.NamedTemporaryFile(
                dir=snap_dir, prefix=f".{filename}.", suffix=".part", delete=False
            ) as out:
                part = out.name
                with _kraken_urlopen(req, timeout=180) as response:
                    final_url = getattr(response, "geturl", lambda: url)()
                    if final_url:
                        _validate_kraken_url(final_url)
                    while True:
                        chunk = response.read(262_144)
                        if not chunk:
                            break
                        total += len(chunk)
                        if total > expected["bytes"]:
                            raise ValueError(f"Kraken download exceeded pinned size for {filename}")
                        hasher.update(chunk)
                        out.write(chunk)
            if total != expected["bytes"] or hasher.hexdigest() != expected["sha256"]:
                raise ValueError(f"Kraken download digest/size mismatch for {filename}")
            os.replace(part, target)
            part = None
        finally:
            if part is not None:
                try:
                    os.unlink(part)
                except OSError:
                    pass
    if local_only:
        validated = os.path.join(snap_dir, ".validated")
        if os.path.islink(validated) or not os.path.isfile(validated):
            raise FileNotFoundError("Kraken pack has not passed offline load validation")
    return snap_dir


_LTR_RUN_RE = re.compile(r"[0-9A-Za-z]+(?:[.,:/-][0-9A-Za-z]+)*")


def reconstruct_kraken_line(text, visual_rtl=False):
    """Normalize Kraken line output to NFC and convert visual-RTL lines (e.g. BiblIA) to logical order,
    preserving the internal left-to-right order of embedded numeric/Latin runs."""
    normalized = unicodedata.normalize("NFC", text or "")
    if not visual_rtl or not normalized:
        return normalized
    import regex

    tokens = []
    pos = 0
    for match in _LTR_RUN_RE.finditer(normalized):
        if match.start() > pos:
            tokens.extend(regex.findall(r"\X", normalized[pos:match.start()]))
        tokens.append(match.group(0))
        pos = match.end()
    if pos < len(normalized):
        tokens.extend(regex.findall(r"\X", normalized[pos:]))
    return "".join(reversed(tokens))


def download_kraken():
    from kraken.tasks import RecognitionTaskModel, SegmentationTaskModel

    snap_dir = download_kraken_files(local_only=False)
    validated = os.path.join(snap_dir, ".validated")
    if os.path.islink(validated):
        raise ValueError("refusing symlinked validation marker")
    if os.path.exists(validated):
        os.unlink(validated)
    seg_path = os.path.join(snap_dir, KRAKEN_SEGMENTER) if KRAKEN_SEGMENTER else None
    rec_path = os.path.join(snap_dir, KRAKEN_RECOGNIZER)
    # Verify offline loadability of segmenter and recognizer before publishing the validation marker.
    seg = SegmentationTaskModel.load_model(seg_path) if seg_path else SegmentationTaskModel.load_model()
    rec = RecognitionTaskModel.load_model(rec_path)
    del seg, rec
    gc.collect()
    with tempfile.NamedTemporaryFile(dir=snap_dir, prefix=".validated.", suffix=".tmp", delete=False) as out:
        tmp_path = out.name
        out.write(b"ok\n")
    os.replace(tmp_path, validated)


def _validate_gguf_url(url):
    parsed = urlparse(url or "")
    host = (parsed.hostname or "").lower()
    allowed = host in GGUF_ALLOWED_HOSTS or any(host.endswith("." + h) for h in GGUF_ALLOWED_HOSTS)
    if parsed.scheme != "https" or not allowed:
        raise ValueError(f"unsupported GGUF download URL: {url!r}")


class _GGUFRedirectHandler(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _validate_gguf_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _gguf_urlopen(req, timeout=300):
    if urlopen is not _ORIG_URLOPEN:
        return urlopen(req, timeout=timeout)
    return build_opener(_GGUFRedirectHandler()).open(req, timeout=timeout)


def _free_loopback_port():
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


_LLAMA_PROC_LOCK = threading.Lock()
_ACTIVE_LLAMA_PROC = None


def _set_active_llama_proc(proc):
    global _ACTIVE_LLAMA_PROC
    with _LLAMA_PROC_LOCK:
        _ACTIVE_LLAMA_PROC = proc


def _stop_active_llama_proc():
    with _LLAMA_PROC_LOCK:
        proc = _ACTIVE_LLAMA_PROC
    _stop_llama_server(proc)


def _stop_llama_server(proc):
    if proc is None:
        return
    try:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=3)
    except OSError:
        pass


def _start_llama_server(model_path, mmproj_path=None, gpu_layers=None, ctx_size=None, timeout=40, parent_gone=None):
    binary = LLAMA_SERVER_BIN
    if not binary or not os.path.isfile(binary) or not os.access(binary, os.X_OK):
        raise FileNotFoundError(f"llama-server binary missing or not executable: {binary!r}")
    requested_ngl = GGUF_GPU_LAYERS if gpu_layers is None else int(gpu_layers)
    effective_ctx = max(512, GGUF_CTX_SIZE if ctx_size is None else int(ctx_size))
    # Retry Metal once on a fresh loopback port to guard against _free_loopback_port() TOCTOU before falling back to CPU.
    attempts = [requested_ngl, requested_ngl, 0] if requested_ngl != 0 else [0]
    last_error = None
    for ngl in attempts:
        if parent_gone is not None and parent_gone.is_set():
            raise RuntimeError("parent exited before llama-server started")
        port = _free_loopback_port()
        inner_secret = secrets.token_hex(16)
        key_file = None
        proc = None
        try:
            with tempfile.NamedTemporaryFile(mode="w", prefix=".llama-key-", delete=False) as kf:
                os.chmod(kf.name, 0o600)
                kf.write(inner_secret + "\n")
                key_file = kf.name
            cmd = [
                binary,
                "-m", model_path,
                "--host", "127.0.0.1",
                "--port", str(port),
                "--api-key-file", key_file,
                "--offline",
                "--ctx-size", str(effective_ctx),
                "-ngl", str(ngl),
            ]
            if mmproj_path:
                cmd.extend(["--mmproj", mmproj_path])
                if ngl == 0:
                    cmd.append("--no-mmproj-offload")
            proc = subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            _set_active_llama_proc(proc)
            deadline = time.monotonic() + timeout
            ready = False
            while time.monotonic() < deadline:
                if parent_gone is not None and parent_gone.is_set():
                    break
                if proc.poll() is not None:
                    break
                conn = None
                try:
                    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
                    conn.request("GET", "/health", headers={"Authorization": f"Bearer {inner_secret}"})
                    resp = conn.getresponse()
                    resp.read()
                    if resp.status == 200:
                        ready = True
                        break
                except (OSError, http.client.HTTPException):
                    pass
                finally:
                    if conn is not None:
                        try:
                            conn.close()
                        except OSError:
                            pass
                time.sleep(0.15)
            if ready:
                return proc, port, inner_secret, ngl
            rc = proc.poll()
            _stop_llama_server(proc)
            _set_active_llama_proc(None)
            proc = None
            last_error = RuntimeError(f"llama-server failed to start (ngl={ngl}, rc={rc})")
        except Exception:
            _stop_llama_server(proc)
            _set_active_llama_proc(None)
            raise
        finally:
            if key_file is not None:
                try:
                    os.unlink(key_file)
                except OSError:
                    pass
    raise last_error or RuntimeError("llama-server failed to start")


def download_llama_gguf_files(local_only=False):
    if not FILES or not GGUF_MODEL or GGUF_MODEL not in FILES:
        raise ValueError("GGUF model requires ARCHIVE_GGUF_MODEL pinned in ARCHIVE_MODEL_FILES")
    if GGUF_MMPROJ and GGUF_MMPROJ not in FILES:
        raise ValueError("ARCHIVE_GGUF_MMPROJ must be pinned in ARCHIVE_MODEL_FILES")
    snap_dir = kraken_snapshot_dir()
    _verify_kraken_dir_containment(snap_dir)
    if not local_only:
        os.makedirs(snap_dir, exist_ok=True)
        _verify_kraken_dir_containment(snap_dir)
    for filename, expected in FILES.items():
        _validate_kraken_filename(filename)
        target = os.path.join(snap_dir, filename)
        if os.path.islink(target):
            raise ValueError(f"refusing symlinked GGUF file: {filename}")
        if _file_matches_pin(target, expected):
            continue
        if local_only:
            raise FileNotFoundError(f"pinned GGUF file missing or modified: {filename}")
        url = expected.get("url") or f"https://huggingface.co/{MODEL}/resolve/{REVISION}/{filename}"
        _validate_gguf_url(url)
        hasher = sha256()
        total = 0
        req = Request(url, headers={"User-Agent": "ArchiveProcessor/1.0"})
        part = None
        try:
            with tempfile.NamedTemporaryFile(
                dir=snap_dir, prefix=f".{filename}.", suffix=".part", delete=False
            ) as out:
                part = out.name
                with _gguf_urlopen(req, timeout=300) as response:
                    final_url = getattr(response, "geturl", lambda: url)()
                    if final_url:
                        _validate_gguf_url(final_url)
                    while True:
                        chunk = response.read(524_288)
                        if not chunk:
                            break
                        total += len(chunk)
                        if total > expected["bytes"]:
                            raise ValueError(f"GGUF download exceeded pinned size for {filename}")
                        hasher.update(chunk)
                        out.write(chunk)
            if total != expected["bytes"] or hasher.hexdigest() != expected["sha256"]:
                raise ValueError(f"GGUF download digest/size mismatch for {filename}")
            os.replace(part, target)
            part = None
        finally:
            if part is not None:
                try:
                    os.unlink(part)
                except OSError:
                    pass
    if local_only:
        validated = os.path.join(snap_dir, ".validated")
        if os.path.islink(validated) or not os.path.isfile(validated):
            raise FileNotFoundError("GGUF model has not passed offline load validation")
    return snap_dir


def download_llama_gguf():
    snap_dir = download_llama_gguf_files(local_only=False)
    validated = os.path.join(snap_dir, ".validated")
    if os.path.islink(validated):
        raise ValueError("refusing symlinked validation marker")
    if os.path.exists(validated):
        os.unlink(validated)
    model_path = os.path.join(snap_dir, GGUF_MODEL)
    mmproj_path = os.path.join(snap_dir, GGUF_MMPROJ) if GGUF_MMPROJ else None
    parent_gone = threading.Event()

    def on_signal(*_):
        parent_gone.set()

    try:
        signal.signal(signal.SIGTERM, on_signal)
        signal.signal(signal.SIGINT, on_signal)
    except ValueError:
        pass

    proc = None
    try:
        proc, _, _, _ = _start_llama_server(model_path, mmproj_path=mmproj_path, timeout=40, parent_gone=parent_gone)
    finally:
        _stop_llama_server(proc)
        _set_active_llama_proc(None)
    with tempfile.NamedTemporaryFile(dir=snap_dir, prefix=".validated.", suffix=".tmp", delete=False) as out:
        tmp_path = out.name
        out.write(b"ok\n")
    os.replace(tmp_path, validated)


def _validate_gguf_messages(messages):
    if not isinstance(messages, list) or not messages:
        raise ValueError("messages must be a non-empty list")
    sanitized = []
    for msg in messages:
        if not isinstance(msg, dict):
            raise ValueError("message must be an object")
        role = msg.get("role") or "user"
        if not isinstance(role, str) or role not in ("system", "user", "assistant"):
            raise ValueError(f"unsupported message role: {role!r}")
        content = msg.get("content")
        if isinstance(content, str):
            sanitized.append({"role": role, "content": content})
            continue
        if not isinstance(content, list):
            raise ValueError("message content must be a string or list")
        parts = []
        for part in content:
            if not isinstance(part, dict):
                raise ValueError("message part must be an object")
            ptype = part.get("type")
            if ptype == "text":
                parts.append({"type": "text", "text": str(part.get("text") or "")})
            elif ptype == "image_url":
                field = part.get("image_url")
                url = field.get("url") if isinstance(field, dict) else field
                if not isinstance(url, str) or not url.startswith("data:image/") or "," not in url:
                    raise ValueError("images must be data URLs")
                parts.append({"type": "image_url", "image_url": {"url": url}})
            else:
                raise ValueError(f"unsupported content part type: {ptype!r}")
        sanitized.append({"role": role, "content": parts})
    return sanitized


def _normalize_gguf_choice_text(payload):
    """Normalize GGUF output text to NFC while preserving logical RTL character order."""
    if not isinstance(payload, dict):
        return payload
    choices = payload.get("choices")
    if isinstance(choices, list):
        for choice in choices:
            if not isinstance(choice, dict):
                continue
            msg = choice.get("message")
            if isinstance(msg, dict) and isinstance(msg.get("content"), str):
                msg["content"] = unicodedata.normalize("NFC", msg["content"])
            delta = choice.get("delta")
            if isinstance(delta, dict) and isinstance(delta.get("content"), str):
                delta["content"] = unicodedata.normalize("NFC", delta["content"])
    return payload


def serve_llama_gguf(secret):
    parent_gone = threading.Event()
    stopped = threading.Event()

    def on_signal(*_):
        # Signal handler stays async-signal-safe: only set the event (no subprocess locks here).
        parent_gone.set()

    try:
        signal.signal(signal.SIGTERM, on_signal)
        signal.signal(signal.SIGINT, on_signal)
    except ValueError:
        pass

    def watch_parent():
        sys.stdin.buffer.read(1)
        parent_gone.set()
        _stop_active_llama_proc()
        if not stopped.wait(2):
            os._exit(0)

    threading.Thread(target=watch_parent, daemon=True).start()

    snap_dir = download_llama_gguf_files(local_only=True)
    model_path = os.path.join(snap_dir, GGUF_MODEL)
    mmproj_path = os.path.join(snap_dir, GGUF_MMPROJ) if GGUF_MMPROJ else None
    proc, inner_port, inner_secret, _ = _start_llama_server(
        model_path, mmproj_path=mmproj_path, timeout=40, parent_gone=parent_gone
    )

    def upstream_headers(body_len):
        return {
            "Authorization": f"Bearer {inner_secret}",
            "Content-Type": "application/json",
            "Content-Length": str(body_len),
        }

    class Handler(WorkerRequestHandler):
        def do_POST(self):
            if self.path not in ("/read", "/v1/chat/completions") or not hmac.compare_digest(
                self.headers.get("Authorization", ""), secret
            ):
                self.send_error(403)
                return
            if self.path == "/v1/chat/completions":
                self.chat()
                return
            self.read_image()

        def read_image(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= 6_000_000:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                max_tokens = int(data.get("max_tokens", 640))
                if not 0 < max_tokens <= MAX_TOKENS_CEILING:
                    self.send_error(400)
                    return
                raw_b64 = data["image"]
                base64.b64decode(raw_b64, validate=True)
                prompt = str(data["prompt"])
                del data
            except (ValueError, KeyError, TypeError):
                self.send_error(400)
                return
            payload = {
                "model": GGUF_MODEL,
                "messages": [{
                    "role": "user",
                    "content": [
                        {"type": "image_url", "image_url": {"url": f"data:image/jpeg;base64,{raw_b64}"}},
                        {"type": "text", "text": prompt},
                    ],
                }],
                "max_tokens": max_tokens,
                "temperature": 0.0,
                "stream": False,
            }
            if DEFAULT_REPETITION_PENALTY is not None:
                payload["repeat_penalty"] = DEFAULT_REPETITION_PENALTY
            encoded = json.dumps(payload).encode()
            conn = http.client.HTTPConnection("127.0.0.1", inner_port, timeout=600)
            try:
                conn.request("POST", "/v1/chat/completions", body=encoded, headers=upstream_headers(len(encoded)))
                resp = conn.getresponse()
                raw = resp.read()
                if resp.status != 200:
                    self.send_error(500)
                    return
                parsed = _normalize_gguf_choice_text(json.loads(raw.decode()))
                choice = (parsed.get("choices") or [{}])[0]
                text = ((choice.get("message") or {}).get("content") or "") if choice.get("finish_reason") != "length" else ""
                body = json.dumps({"text": text}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                self.send_error(500)
            finally:
                conn.close()

        def chat(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                raw_max = data.get("max_tokens", 4096)
                if isinstance(raw_max, bool):
                    self.send_error(400)
                    return
                max_tokens = int(raw_max)
                penalty = data.get("repetition_penalty")
                if penalty is None:
                    penalty = data.get("repeat_penalty")
                if isinstance(penalty, bool):
                    self.send_error(400)
                    return
                raw_temp = data.get("temperature", 0.0)
                if isinstance(raw_temp, bool):
                    self.send_error(400)
                    return
                temperature = float(raw_temp)
                if not 0 < max_tokens <= MAX_TOKENS_CEILING or not math.isfinite(temperature) or temperature < 0 or (
                    penalty is not None and (not math.isfinite(float(penalty)) or not 1 <= float(penalty) <= 2)
                ):
                    self.send_error(400)
                    return
                if GGUF_MAX_TOKENS > 0:
                    max_tokens = min(max_tokens, GGUF_MAX_TOKENS)
                messages = _validate_gguf_messages(data.get("messages"))
                stream = data.get("stream") is True
                forward = {
                    "model": GGUF_MODEL,
                    "messages": messages,
                    "max_tokens": max_tokens,
                    "temperature": temperature,
                    "stream": stream,
                }
                effective_penalty = float(penalty) if penalty is not None else DEFAULT_REPETITION_PENALTY
                if effective_penalty is not None:
                    forward["repeat_penalty"] = effective_penalty
                if isinstance(data.get("chat_template_kwargs"), dict):
                    forward["chat_template_kwargs"] = data["chat_template_kwargs"]
                elif "enable_thinking" in data and isinstance(data["enable_thinking"], bool):
                    forward["chat_template_kwargs"] = {"enable_thinking": data["enable_thinking"]}
                del data
            except (ValueError, KeyError, TypeError):
                self.send_error(400)
                return
            encoded = json.dumps(forward).encode()
            started = False
            conn = http.client.HTTPConnection("127.0.0.1", inner_port, timeout=600)
            try:
                conn.request("POST", "/v1/chat/completions", body=encoded, headers=upstream_headers(len(encoded)))
                resp = conn.getresponse()
                if resp.status != 200:
                    resp.read()
                    self.send_error(500)
                    return
                if not stream:
                    parsed = _normalize_gguf_choice_text(json.loads(resp.read().decode()))
                    body = json.dumps(parsed).encode()
                    started = True
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                started = True
                while not parent_gone.is_set():
                    line = resp.readline()
                    if not line:
                        break
                    if line.startswith(b"data:"):
                        payload_bytes = line[5:].strip()
                        if payload_bytes == b"[DONE]":
                            self.wfile.write(b"data: [DONE]\n\n")
                            self.wfile.flush()
                            break
                        if payload_bytes:
                            chunk = _normalize_gguf_choice_text(json.loads(payload_bytes.decode()))
                            self.wfile.write(b"data: " + json.dumps(chunk).encode() + b"\n\n")
                            self.wfile.flush()
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                try:
                    if not started:
                        self.send_error(500)
                    elif stream:
                        err = json.dumps({"error": {"message": "The llama.cpp model failed while answering"}}).encode()
                        self.wfile.write(b"data: " + err + b"\n\n")
                        self.wfile.flush()
                except OSError:
                    pass
            finally:
                conn.close()

        def log_message(self, *_):
            pass

    try:
        with HTTPServer(("127.0.0.1", 0), Handler) as server:
            print(f"ARCHIVE_MODEL_CHILD_PID {proc.pid}", flush=True)
            print(f"ARCHIVE_MODEL_PORT {server.server_port}", flush=True)
            server.timeout = 0.25
            while not parent_gone.is_set() and proc.poll() is None:
                server.handle_request()
    finally:
        _stop_llama_server(proc)
        _set_active_llama_proc(None)
        stopped.set()


def _validate_onnx_url(url):
    if not isinstance(url, str) or url != url.strip():
        raise ValueError("ONNX specialist file URL must be a trimmed string")
    parsed = urlparse(url)
    host = (parsed.hostname or "").lower()
    if (
        parsed.scheme != "https"
        or parsed.username is not None
        or parsed.password is not None
        or "\\" in (parsed.netloc or "")
        or parsed.port not in (None, 443)
        or not any(host == h or host.endswith("." + h) for h in ONNX_ALLOWED_HOSTS)
    ):
        raise ValueError(f"ONNX specialist download URL must be HTTPS on {ONNX_ALLOWED_HOSTS}: {url}")
    return url


class _ONNXRedirectHandler(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _validate_onnx_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _onnx_urlopen(req, timeout=300):
    _validate_onnx_url(req.full_url)
    opener = build_opener(_ONNXRedirectHandler())
    return opener.open(req, timeout=timeout)


def download_onnx_files(local_only=False):
    if not FILES:
        raise ValueError("ONNX specialist model requires pinned files")
    for filename in FILES:
        _validate_kraken_filename(filename)
    snap_dir = kraken_snapshot_dir()
    _verify_kraken_dir_containment(snap_dir)
    if not local_only:
        os.makedirs(snap_dir, exist_ok=True)
        _verify_kraken_dir_containment(snap_dir)
    validated = os.path.join(snap_dir, ".validated")
    if os.path.islink(validated):
        raise ValueError(f"ONNX specialist validation marker must not be a symlink: {validated}")
    if local_only and not os.path.isfile(validated):
        raise ValueError(f"ONNX specialist weights are not validated: {validated}")
    for filename, expected in FILES.items():
        target = os.path.join(snap_dir, filename)
        if os.path.islink(target):
            raise ValueError(f"ONNX specialist file must not be a symlink: {target}")
        if os.path.isfile(target) and _file_matches_pin(target, expected):
            continue
        if local_only:
            raise ValueError(f"ONNX specialist file missing or modified: {filename}")
        url = expected.get("url") if isinstance(expected, dict) else None
        if not url:
            raise ValueError(f"ONNX specialist file missing pinned URL: {filename}")
        _validate_onnx_url(url)
        tmp_fd, part = tempfile.mkstemp(prefix=f".{filename}.", suffix=".part", dir=snap_dir)
        os.close(tmp_fd)
        try:
            req = Request(url, headers={"User-Agent": "ArchiveProcessor/1.0"})
            with _onnx_urlopen(req, timeout=300) as response, open(part, "wb") as out:
                final_url = response.geturl() if hasattr(response, "geturl") else url
                _validate_onnx_url(final_url)
                hasher = sha256()
                total = 0
                limit = int(expected["bytes"])
                while True:
                    chunk = response.read(1 << 20)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > limit:
                        raise ValueError(f"ONNX specialist download exceeded pinned size for {filename}")
                    hasher.update(chunk)
                    out.write(chunk)
            if total != int(expected["bytes"]) or hasher.hexdigest() != expected["sha256"]:
                raise ValueError(f"ONNX specialist download did not match pinned digest for {filename}")
            os.replace(part, target)
            part = None
        finally:
            if part and os.path.exists(part):
                os.unlink(part)
    return snap_dir


_HONKOKU_DET_MEAN = (123.675, 116.28, 103.53)
_HONKOKU_DET_STD = (58.395, 57.12, 57.375)
_HONKOKU_TAG_RE = re.compile(r"<[^>]+>")


def sort_vertical_rtl(boxes, col_overlap_ratio=0.5):
    """Order vertical Japanese line boxes right-to-left by column, then top-to-bottom within a column."""
    if not boxes:
        return []
    ordered_by_x = sorted(boxes, key=lambda b: -((b[0] + b[2]) * 0.5))
    columns = []
    for box in ordered_by_x:
        bw = max(1.0, box[2] - box[0])
        placed = False
        for col in columns:
            cx1 = sum(b[0] for b in col) / len(col)
            cx2 = sum(b[2] for b in col) / len(col)
            cw = max(1.0, cx2 - cx1)
            overlap = max(0.0, min(box[2], cx2) - max(box[0], cx1))
            if overlap / min(bw, cw) >= col_overlap_ratio:
                col.append(box)
                placed = True
                break
        if not placed:
            columns.append([box])
    columns.sort(key=lambda col: -(sum((b[0] + b[2]) * 0.5 for b in col) / len(col)))
    out = []
    for col in columns:
        col.sort(key=lambda b: (b[1], -(b[0] + b[2]) * 0.5))
        out.extend(col)
    return out


def _detect_vertical_boxes(det_sess, image, score_thr=0.3, nms_thr=0.4, max_det=100):
    import numpy as np
    from PIL import Image

    rgb = image.convert("RGB")
    det_input = det_sess.get_inputs()[0]
    shape = getattr(det_input, "shape", None)
    input_size = 1280
    if isinstance(shape, (list, tuple)) and len(shape) >= 4 and isinstance(shape[2], int) and shape[2] > 0:
        input_size = shape[2]
    scale = min(input_size / float(rgb.width), input_size / float(rgb.height))
    nw = max(1, min(input_size, int(round(rgb.width * scale))))
    nh = max(1, min(input_size, int(round(rgb.height * scale))))
    resized = rgb.resize((nw, nh), Image.BILINEAR)
    canvas = Image.new("RGB", (input_size, input_size), (114, 114, 114))
    canvas.paste(resized, (0, 0))
    arr = np.asarray(canvas, dtype=np.float32)
    arr = (arr - np.asarray(_HONKOKU_DET_MEAN, np.float32)) / np.asarray(_HONKOKU_DET_STD, np.float32)
    chw = arr.transpose(2, 0, 1)[None, ...]
    outputs = det_sess.run(None, {det_input.name: chw})
    if not outputs:
        return []
    dets = np.asarray(outputs[0])
    if dets.ndim == 3:
        dets = dets[0]
    raw = []
    for i in range(dets.shape[0]):
        row = dets[i]
        if row.shape[0] < 5:
            continue
        sc = float(row[4])
        if not (sc >= score_thr):
            continue
        x1, y1, x2, y2 = float(row[0]), float(row[1]), float(row[2]), float(row[3])
        if x2 > x1 and y2 > y1:
            raw.append((x1, y1, x2, y2, sc))
    raw.sort(key=lambda b: b[4], reverse=True)
    kept = []
    for c in raw:
        ca = max(0.0, c[2] - c[0]) * max(0.0, c[3] - c[1])
        if ca <= 0:
            continue
        drop = False
        for k in kept:
            ix1, iy1 = max(c[0], k[0]), max(c[1], k[1])
            ix2, iy2 = min(c[2], k[2]), min(c[3], k[3])
            inter = max(0.0, ix2 - ix1) * max(0.0, iy2 - iy1)
            if inter > 0:
                ka = max(0.0, k[2] - k[0]) * max(0.0, k[3] - k[1])
                if inter / (ca + ka - inter) > nms_thr:
                    drop = True
                    break
        if not drop:
            kept.append(c)
    rescaled = []
    for x1, y1, x2, y2, sc in kept[:max_det]:
        rx1 = max(0.0, min(float(rgb.width), x1 / scale - 2.0))
        ry1 = max(0.0, min(float(rgb.height), y1 / scale - 2.0))
        rx2 = max(0.0, min(float(rgb.width), x2 / scale + 2.0))
        ry2 = max(0.0, min(float(rgb.height), y2 / scale + 2.0))
        if rx2 - rx1 >= 2.0 and ry2 - ry1 >= 2.0:
            rescaled.append((rx1, ry1, rx2, ry2, sc))
    return sort_vertical_rtl(rescaled)


def _prepare_surya_det_dir(snap_dir):
    det_dir = os.path.join(snap_dir, "_surya_det")
    _verify_kraken_dir_containment(det_dir)
    os.makedirs(det_dir, exist_ok=True)
    _verify_kraken_dir_containment(det_dir)
    mapping = [
        ("det__config.json", "config.json"),
        ("det__preprocessor_config.json", "preprocessor_config.json"),
        ("det__model.safetensors", "model.safetensors"),
    ]
    for src_name, dst_name in mapping:
        if src_name not in FILES:
            raise ValueError(f"Surya detector file must be pinned in FILES: {src_name}")
        src = os.path.join(snap_dir, src_name)
        dst = os.path.join(det_dir, dst_name)
        if os.path.islink(src):
            raise ValueError(f"Surya detector source must not be a symlink: {src}")
        if os.path.islink(dst):
            raise ValueError(f"Surya detector file must not be a symlink: {dst}")
        if not os.path.isfile(src) or not _file_matches_pin(src, FILES[src_name]):
            raise ValueError(f"Surya detector pinned file missing or modified: {src_name}")
        if not os.path.isfile(dst) or not _file_matches_pin(dst, FILES[src_name]):
            tmp_fd, part = tempfile.mkstemp(prefix=f".{dst_name}.", suffix=".part", dir=det_dir)
            os.close(tmp_fd)
            try:
                shutil.copyfile(src, part)
                os.replace(part, dst)
                part = None
            finally:
                if part and os.path.exists(part):
                    os.unlink(part)
    return det_dir


def _decode_manga_vocab_ids(seq, vocab_lines, special_tokens):
    pieces = []
    for idx in seq:
        i = int(idx)
        if 0 <= i < len(vocab_lines):
            tok_str = vocab_lines[i]
            if tok_str == "[SEP]":
                break
            if tok_str in special_tokens:
                continue
            pieces.append(tok_str[2:] if tok_str.startswith("##") else tok_str)
    cleaned = re.sub(r"\s+", "", "".join(pieces).strip())
    return unicodedata.normalize("NFC", cleaned)


def _require_pinned_onnx_file(snap_dir, filename):
    _validate_kraken_filename(filename)
    if filename not in FILES:
        raise ValueError(f"ONNX specialist file must be pinned in FILES: {filename}")
    path = os.path.join(snap_dir, filename)
    if os.path.islink(path) or not os.path.isfile(path):
        raise ValueError(f"ONNX specialist file missing or symlink: {filename}")
    return path


def _load_onnx_adapter(snap_dir):
    adapter = ONNX_ADAPTER
    if adapter == "honkoku":
        import numpy as np
        import onnxruntime as ort
        from PIL import Image

        so = ort.SessionOptions()
        so.intra_op_num_threads = min(4, os.cpu_count() or 2)
        so.inter_op_num_threads = 1
        det_file = ONNX_DETECTOR or "rtmdet-s-1280x1280.onnx"
        enc_file = ONNX_ENCODER or "encoder.fp16.onnx"
        pre_file = ONNX_DECODER_PREFILL or "decoder_prefill.int8.onnx"
        stp_file = ONNX_DECODER_STEP or "decoder_step.int8.onnx"
        tok_file = ONNX_TOKENIZER or "tokenizer.json"
        det_path = _require_pinned_onnx_file(snap_dir, det_file)
        enc_path = _require_pinned_onnx_file(snap_dir, enc_file)
        pre_path = _require_pinned_onnx_file(snap_dir, pre_file)
        stp_path = _require_pinned_onnx_file(snap_dir, stp_file)
        tok_path = _require_pinned_onnx_file(snap_dir, tok_file)
        det = ort.InferenceSession(det_path, sess_options=so, providers=["CPUExecutionProvider"])
        enc = ort.InferenceSession(enc_path, sess_options=so, providers=["CPUExecutionProvider"])
        pre = ort.InferenceSession(pre_path, sess_options=so, providers=["CPUExecutionProvider"])
        stp = ort.InferenceSession(stp_path, sess_options=so, providers=["CPUExecutionProvider"])
        with open(tok_path, encoding="utf-8") as fh:
            tk = json.load(fh)
        vocab = dict(tk["model"]["vocab"])
        for t in tk.get("added_tokens", []):
            vocab[t["content"]] = t["id"]
        inv = {v: k for k, v in vocab.items()}
        enc_in = enc.get_inputs()[0]
        enc_in_name = enc_in.name
        enc_is_fp16 = "float16" in str(enc_in.type).lower()
        stp_past_names = [i.name for i in stp.get_inputs() if i.name.startswith("past_")]
        mean = np.array([0.485, 0.456, 0.406], np.float32)
        std = np.array([0.229, 0.224, 0.225], np.float32)

        def recognize(photo, parent_gone):
            boxes = _detect_vertical_boxes(det, photo)
            for x1, y1, x2, y2, _ in boxes:
                if parent_gone.is_set():
                    return
                crop = photo.crop((int(round(x1)), int(round(y1)), int(round(x2)), int(round(y2)))).convert("RGB")
                if crop.height > crop.width:
                    crop = crop.rotate(-90, expand=True)
                nw = max(1, min(2048, round(crop.width * 256 / crop.height)))
                crop = crop.resize((nw, 256), Image.BICUBIC)
                if nw < 2048:
                    cv = Image.new("RGB", (2048, 256), (255, 255, 255))
                    cv.paste(crop, (0, 0))
                    crop = cv
                a = (np.asarray(crop, np.float32) / 255.0 - mean) / std
                pv = a.transpose(2, 0, 1)[None]
                if enc_is_fp16:
                    pv = pv.astype(np.float16)
                h = enc.run(None, {enc_in_name: pv})[0]
                if h.dtype != np.float32:
                    h = h.astype(np.float32)
                out = pre.run(None, {"input_ids": np.array([[2]], np.int64), "encoder_hidden_states": h})
                logits, past = out[0], out[1:]
                ids = [int(logits[0, -1].argmax())]
                for _ in range(191):
                    if parent_gone.is_set():
                        return
                    if ids[-1] == 3:
                        break
                    if len(stp_past_names) != len(past):
                        raise ValueError("ONNX decoder KV cache tensor count mismatch")
                    feed = {"input_ids": np.array([[ids[-1]]], np.int64), "encoder_hidden_states": h}
                    for n, v in zip(stp_past_names, past):
                        feed[n] = v
                    out = stp.run(None, feed)
                    logits, past = out[0], out[1:]
                    ids.append(int(logits[0, -1].argmax()))
                s = "".join(inv.get(i, "") for i in ids if i not in (0, 2, 3))
                cleaned = unicodedata.normalize("NFC", _HONKOKU_TAG_RE.sub("", s).replace("<WARI_SEP>", "").strip())
                if cleaned:
                    yield cleaned

        return recognize, None

    if adapter == "surya":
        os.environ["RECOGNITION_BATCH_SIZE"] = "8"
        os.environ["DETECTOR_BATCH_SIZE"] = "2"
        import torch
        from surya.detection import DetectionPredictor
        from surya.recognition import RecognitionPredictor

        torch.set_num_threads(min(4, os.cpu_count() or 2))
        det_dir = _prepare_surya_det_dir(snap_dir)
        use_mps = hasattr(torch.backends, "mps") and torch.backends.mps.is_available()
        device = "mps" if use_mps else "cpu"
        dtype = torch.float16 if device == "mps" else torch.float32
        det_pred = None
        rec_pred = None
        try:
            det_pred = DetectionPredictor(checkpoint=det_dir, device=device, dtype=dtype)
            rec_pred = RecognitionPredictor(checkpoint=snap_dir, device=device, dtype=dtype)
        except Exception:
            if device != "mps":
                raise
            det_pred = None
            rec_pred = None
            try:
                torch.mps.empty_cache()
            except Exception:
                pass
            gc.collect()
            device = "cpu"
            dtype = torch.float32
            det_pred = DetectionPredictor(checkpoint=det_dir, device=device, dtype=dtype)
            rec_pred = RecognitionPredictor(checkpoint=snap_dir, device=device, dtype=dtype)
        langs = list(ONNX_LANGS) if isinstance(ONNX_LANGS, list) and ONNX_LANGS else ["am"]

        def recognize(photo, parent_gone):
            if parent_gone.is_set():
                return
            preds = rec_pred([photo], [langs], det_predictor=det_pred)
            page_pred = preds[0] if preds else None
            text_lines = getattr(page_pred, "text_lines", None) or []
            ordered = []
            for ln in text_lines:
                bbox = getattr(ln, "bbox", None)
                y1 = float(bbox[1]) if bbox and len(bbox) >= 2 else 0.0
                x1 = float(bbox[0]) if bbox and len(bbox) >= 1 else 0.0
                txt = unicodedata.normalize("NFC", str(getattr(ln, "text", "") or "").strip())
                if txt:
                    ordered.append((y1, x1, txt))
            ordered.sort(key=lambda item: (item[0], item[1]))
            for _, _, txt in ordered:
                if parent_gone.is_set():
                    return
                yield txt

        def cleanup():
            if device == "mps":
                try:
                    torch.mps.empty_cache()
                except Exception:
                    pass

        return recognize, cleanup

    if adapter == "manga-ocr":
        import onnxruntime as ort
        import torch
        from transformers import ViTImageProcessor, VisionEncoderDecoderModel

        torch.set_num_threads(min(4, os.cpu_count() or 2))
        so = ort.SessionOptions()
        so.intra_op_num_threads = min(4, os.cpu_count() or 2)
        so.inter_op_num_threads = 1
        det_file = ONNX_DETECTOR or "rtmdet-s-1280x1280.onnx"
        det_path = _require_pinned_onnx_file(snap_dir, det_file)
        vocab_path = _require_pinned_onnx_file(snap_dir, "vocab.txt")
        special_path = _require_pinned_onnx_file(snap_dir, "special_tokens_map.json")
        det = ort.InferenceSession(det_path, sess_options=so, providers=["CPUExecutionProvider"])
        feat = ViTImageProcessor.from_pretrained(snap_dir, local_files_only=True, trust_remote_code=False)
        with open(vocab_path, encoding="utf-8") as fh:
            vocab_lines = fh.read().splitlines()
        with open(special_path, encoding="utf-8") as fh:
            raw_special = json.load(fh)
        special_tokens = {v for v in raw_special.values() if isinstance(v, str)}
        use_mps = hasattr(torch.backends, "mps") and torch.backends.mps.is_available()
        device = "mps" if use_mps else "cpu"
        try:
            model = VisionEncoderDecoderModel.from_pretrained(
                snap_dir, local_files_only=True, trust_remote_code=False
            ).to(device).eval()
        except Exception:
            if device != "mps":
                raise
            device = "cpu"
            model = VisionEncoderDecoderModel.from_pretrained(
                snap_dir, local_files_only=True, trust_remote_code=False
            ).to(device).eval()

        def recognize(photo, parent_gone):
            boxes = _detect_vertical_boxes(det, photo)
            for start in range(0, len(boxes), 8):
                if parent_gone.is_set():
                    return
                chunk = [
                    photo.crop((int(round(x1)), int(round(y1)), int(round(x2)), int(round(y2)))).convert("L").convert("RGB")
                    for x1, y1, x2, y2, _ in boxes[start : start + 8]
                ]
                pv = feat(chunk, return_tensors="pt").pixel_values.to(device)
                with torch.no_grad():
                    ids = model.generate(pv, max_length=128)
                for seq in ids:
                    if parent_gone.is_set():
                        return
                    cleaned = _decode_manga_vocab_ids(seq.tolist(), vocab_lines, special_tokens)
                    if cleaned:
                        yield cleaned

        def cleanup():
            if device == "mps":
                try:
                    torch.mps.empty_cache()
                except Exception:
                    pass

        return recognize, cleanup

    raise ValueError(f"Unsupported ONNX specialist adapter: {adapter!r}")


def download_onnx():
    snap_dir = download_onnx_files(local_only=False)
    validated = os.path.join(snap_dir, ".validated")
    if os.path.islink(validated):
        raise ValueError(f"ONNX specialist validation marker must not be a symlink: {validated}")
    if os.path.exists(validated):
        os.unlink(validated)
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    recognize, cleanup = _load_onnx_adapter(snap_dir)
    if cleanup:
        cleanup()
    del recognize, cleanup
    gc.collect()
    tmp_fd, part = tempfile.mkstemp(prefix=".validated.", suffix=".part", dir=snap_dir)
    os.close(tmp_fd)
    try:
        with open(part, "w", encoding="utf-8") as fh:
            fh.write("ok\n")
        os.replace(part, validated)
        part = None
    finally:
        if part and os.path.exists(part):
            os.unlink(part)


def serve_onnx(secret):
    parent_gone = threading.Event()
    stopped = threading.Event()

    def watch_parent():
        sys.stdin.buffer.read(1)
        parent_gone.set()
        if not stopped.wait(2):
            os._exit(0)

    threading.Thread(target=watch_parent, daemon=True).start()

    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    from PIL import Image

    snap_dir = download_onnx_files(local_only=True)
    recognize_lines, cleanup_fn = _load_onnx_adapter(snap_dir)

    def extract_single_image(messages):
        images = []
        for message in messages or []:
            content = message.get("content")
            parts = [] if isinstance(content, str) else (content or [])
            for part in parts:
                if part.get("type") == "image_url":
                    field = part.get("image_url")
                    url = field.get("url") if isinstance(field, dict) else field
                    if not isinstance(url, str) or not url.startswith("data:image/") or "," not in url:
                        raise ValueError("images must be data:image/ URLs")
                    raw = base64.b64decode(url.split(",", 1)[1], validate=True)
                    with Image.open(io.BytesIO(raw)) as photo:
                        images.append(photo.convert("RGB"))
        if len(images) != 1:
            raise ValueError(f"ONNX specialist worker expects exactly 1 image, got {len(images)}")
        return images[0]

    def estimate_line_tokens(line):
        words = line.split()
        if len(words) > 1:
            return len(words)
        return max(1, (len(line) + 1) // 2)

    class Handler(WorkerRequestHandler):
        def do_POST(self):
            try:
                self.handle_post()
            finally:
                if cleanup_fn:
                    cleanup_fn()
                gc.collect()

        def handle_post(self):
            if self.path not in ("/read", "/v1/chat/completions") or not hmac.compare_digest(
                self.headers.get("Authorization", ""), secret
            ):
                self.send_error(403)
                return
            if self.path == "/v1/chat/completions":
                self.chat()
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                with Image.open(io.BytesIO(base64.b64decode(data["image"], validate=True))) as source:
                    photo = source.convert("RGB")
                del data
                text = "\n".join(recognize_lines(photo, parent_gone))
                body = json.dumps({"text": text}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                self.send_error(500)

        def chat(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                raw_max = data.get("max_tokens", 4096)
                if isinstance(raw_max, bool):
                    self.send_error(400)
                    return
                max_tokens = int(raw_max)
                if not 0 < max_tokens <= MAX_TOKENS_CEILING:
                    self.send_error(400)
                    return
                photo = extract_single_image(data.get("messages"))
                stream = data.get("stream") is True
                del data
            except Exception:
                self.send_error(400)
                return
            started = False
            try:
                if stream:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    started = True
                lines = []
                emitted_tokens = 0
                finish = "stop"
                for idx, line in enumerate(recognize_lines(photo, parent_gone)):
                    line_tokens = estimate_line_tokens(line)
                    if emitted_tokens + line_tokens > max_tokens:
                        remaining = max(0, max_tokens - emitted_tokens)
                        clipped = line[: remaining * 2] if len(line.split()) <= 1 else " ".join(line.split()[:remaining])
                        piece = ("\n" + clipped) if (idx > 0 and clipped) else clipped
                        if stream and piece:
                            self.event({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
                        if clipped:
                            lines.append(clipped)
                        emitted_tokens = max_tokens
                        finish = "length"
                        break
                    piece = ("\n" + line) if idx > 0 else line
                    if stream and piece:
                        self.event({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
                    lines.append(line)
                    emitted_tokens += line_tokens
                answer = "\n".join(lines)
                usage = {"completion_tokens": max(1, emitted_tokens)}
                if stream:
                    self.event({"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage})
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()
                    return
                body = json.dumps({
                    "choices": [{"index": 0, "finish_reason": finish,
                                 "message": {"role": "assistant", "content": answer}}],
                    "usage": usage,
                }).encode()
                started = True
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                try:
                    if not started:
                        self.send_error(500)
                    elif stream:
                        self.event({"error": {"message": "The ONNX specialist model failed while reading"}})
                except OSError:
                    pass

        def event(self, payload):
            self.wfile.write(b"data: " + json.dumps(payload).encode() + b"\n\n")
            self.wfile.flush()

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        print(f"ARCHIVE_MODEL_PORT {server.server_port}", flush=True)
        server.timeout = 0.25
        while not parent_gone.is_set():
            server.handle_request()
    stopped.set()


_TESSERACT_LANG_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*$")
_active_tesseract_lock = threading.Lock()
_active_tesseract_proc = None


def _validate_tesseract_url(url):
    if not isinstance(url, str) or url != url.strip():
        raise ValueError("Tesseract pack URL must be a trimmed string")
    parsed = urlparse(url)
    host = (parsed.hostname or "").lower()
    if (
        parsed.scheme != "https"
        or parsed.username is not None
        or parsed.password is not None
        or "\\" in (parsed.netloc or "")
        or parsed.port not in (None, 443)
        or not any(host == h or host.endswith("." + h) for h in TESSERACT_ALLOWED_HOSTS)
    ):
        raise ValueError(f"Tesseract pack download URL must be HTTPS on {TESSERACT_ALLOWED_HOSTS}: {url}")
    return url


class _TesseractRedirectHandler(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _validate_tesseract_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _tesseract_urlopen(req, timeout=300):
    _validate_tesseract_url(req.full_url)
    opener = build_opener(_TesseractRedirectHandler())
    return opener.open(req, timeout=timeout)


def _validate_tesseract_lang(lang):
    if not isinstance(lang, str) or not _TESSERACT_LANG_RE.fullmatch(lang):
        raise ValueError(f"invalid Tesseract language identifier: {lang!r}")
    return lang


def _resolve_tesseract_bin():
    candidate = TESSERACT_BIN
    if not candidate:
        raise RuntimeError("ARCHIVE_TESSERACT_BIN is not set for Tesseract runtime")
    if not os.path.isabs(candidate) or not os.path.isfile(candidate) or not os.access(candidate, os.X_OK):
        raise RuntimeError(f"Tesseract binary is not executable: {candidate}")
    return candidate


def _tesseract_offline_env(snap_dir):
    env = {
        "PATH": "/usr/bin:/bin",
        "LC_CTYPE": "UTF-8",
        "HOME": os.environ.get("HOME", snap_dir),
        "TESSDATA_PREFIX": snap_dir,
        "OMP_THREAD_LIMIT": "1",
        "HF_HUB_OFFLINE": "1",
        "TRANSFORMERS_OFFLINE": "1",
    }
    return env


def _set_active_tesseract_proc(proc):
    global _active_tesseract_proc
    with _active_tesseract_lock:
        _active_tesseract_proc = proc


def _stop_active_tesseract_proc():
    global _active_tesseract_proc
    with _active_tesseract_lock:
        proc = _active_tesseract_proc
        _active_tesseract_proc = None
    if proc is not None and proc.poll() is None:
        try:
            proc.terminate()
            proc.wait(timeout=2)
        except Exception:
            try:
                proc.kill()
            except Exception:
                pass


def _extract_tessdata_unicharset(raw):
    """Extract the unicharset payload from a TessdataManager container when valid, else return raw."""
    import struct

    if len(raw) < 12:
        return raw
    n_entries = struct.unpack_from("<i", raw, 0)[0]
    if not (2 <= n_entries <= 32) or len(raw) < 4 + 8 * n_entries:
        return raw
    offsets = list(struct.unpack_from(f"<{n_entries}q", raw, 4))
    # TESSDATA_LSTM_UNICHARSET = 21, TESSDATA_UNICHARSET = 1
    for idx in (21, 1):
        if idx < n_entries and offsets[idx] >= 0:
            start = offsets[idx]
            end = len(raw)
            for nxt in offsets[idx + 1:]:
                if nxt > start:
                    end = nxt
                    break
            if 0 <= start < end <= len(raw):
                return raw[start:end]
    return raw


def _verify_traineddata_script_block(path, block_spec):
    """Verify a pinned .traineddata file encodes characters from the expected Unicode block (e.g. 'A980-A9DF')."""
    if not block_spec:
        return 0
    parts = block_spec.split("-", 1)
    if len(parts) != 2:
        raise ValueError(f"invalid script block specification: {block_spec!r}")
    lo, hi = int(parts[0], 16), int(parts[1], 16)
    if lo > hi:
        raise ValueError(f"invalid script block range: {block_spec!r}")
    with open(path, "rb") as fh:
        raw = fh.read()
    payload = _extract_tessdata_unicharset(raw)
    text = payload.decode("utf-8", errors="ignore")
    distinct = {ch for ch in text if lo <= ord(ch) <= hi}
    if len(distinct) < 16:
        raise ValueError(
            f"traineddata {os.path.basename(path)} failed script-block check {block_spec}: "
            f"only {len(distinct)} distinct codepoints found"
        )
    return len(distinct)


def download_tesseract_files(local_only=False):
    if not FILES:
        raise ValueError("Tesseract pack requires pinned tessdata files")
    lang = _validate_tesseract_lang(TESSERACT_LANG)
    expected_file = f"{lang}.traineddata"
    if expected_file not in FILES:
        raise ValueError(f"Tesseract pack missing pinned traineddata for language {lang!r}")
    for filename in FILES:
        _validate_kraken_filename(filename)
    snap_dir = kraken_snapshot_dir()
    _verify_kraken_dir_containment(snap_dir)
    if not local_only:
        os.makedirs(snap_dir, exist_ok=True)
        _verify_kraken_dir_containment(snap_dir)
    validated = os.path.join(snap_dir, ".validated")
    if os.path.islink(validated):
        raise ValueError(f"Tesseract validation marker must not be a symlink: {validated}")
    if local_only and not os.path.isfile(validated):
        raise ValueError(f"Tesseract pack is not validated: {validated}")
    for filename, expected in FILES.items():
        target = os.path.join(snap_dir, filename)
        if os.path.islink(target):
            raise ValueError(f"Tesseract file must not be a symlink: {target}")
        if os.path.isfile(target) and _file_matches_pin(target, expected):
            continue
        if local_only:
            raise ValueError(f"Tesseract file missing or modified: {filename}")
        url = expected.get("url") if isinstance(expected, dict) else None
        if not url:
            raise ValueError(f"Tesseract file missing pinned URL: {filename}")
        _validate_tesseract_url(url)
        tmp_fd, part = tempfile.mkstemp(prefix=f".{filename}.", suffix=".part", dir=snap_dir)
        os.close(tmp_fd)
        try:
            req = Request(url, headers={"User-Agent": "ArchiveProcessor/1.0"})
            with _tesseract_urlopen(req, timeout=300) as response, open(part, "wb") as out:
                final_url = response.geturl() if hasattr(response, "geturl") else url
                _validate_tesseract_url(final_url)
                hasher = sha256()
                total = 0
                limit = int(expected["bytes"])
                while True:
                    chunk = response.read(1 << 20)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > limit:
                        raise ValueError(f"Tesseract download exceeded pinned size for {filename}")
                    hasher.update(chunk)
                    out.write(chunk)
            if total != int(expected["bytes"]) or hasher.hexdigest() != expected["sha256"]:
                raise ValueError(f"Tesseract download did not match pinned digest for {filename}")
            os.replace(part, target)
            part = None
        finally:
            if part and os.path.exists(part):
                os.unlink(part)
    return snap_dir


def _detect_column_crops(photo, rtl=False):
    """Detect clean vertical whitespace gutters on multi-column pages and return ordered column crops."""
    width, height = photo.size
    if width < 400 or height < 300:
        return [photo]
    scale = min(1.0, 600.0 / float(width))
    sw = max(60, int(round(width * scale)))
    sh = max(60, int(round(height * scale)))
    gray = photo.convert("L").resize((sw, sh))
    pixels = gray.tobytes()
    mean_val = sum(pixels) / len(pixels)
    thr = max(110, min(200, int(mean_val - 25)))
    # Restrict vertical projection to middle 80% of page height to avoid running headers/footers bridging columns.
    y0 = int(sh * 0.10)
    y1 = max(y0 + 10, int(sh * 0.90))
    span_h = float(y1 - y0)
    col_ink = [0.0] * sw
    for y in range(y0, y1):
        row_off = y * sw
        for x in range(sw):
            if pixels[row_off + x] < thr:
                col_ink[x] += 1.0
    col_ink = [v / span_h for v in col_ink]
    active = [x for x, v in enumerate(col_ink) if v >= 0.02]
    if len(active) < 40:
        return [photo]
    left_edge, right_edge = active[0], active[-1]
    content_w = right_edge - left_edge + 1
    if content_w < sw * 0.45:
        return [photo]
    min_gutter = max(4, int(content_w * 0.012))
    gutters = []
    x = left_edge
    while x <= right_edge:
        if col_ink[x] < 0.015:
            start = x
            while x <= right_edge and col_ink[x] < 0.015:
                x += 1
            if x - start >= min_gutter and start > left_edge + int(content_w * 0.12) and x < right_edge - int(content_w * 0.12):
                gutters.append((start, x))
        else:
            x += 1
    if not gutters or len(gutters) > 5:
        return [photo]
    min_col_w = int(content_w * 0.12)
    # Keep only gutters that partition the full page width into columns >= min_col_w (no silent drops or outer clipping).
    mids = []
    prev = 0
    for g0, g1 in gutters:
        mid = (g0 + g1) // 2
        if mid - prev >= min_col_w and sw - mid >= min_col_w:
            mids.append(mid)
            prev = mid
    if not mids:
        return [photo]
    bounds = [0] + mids + [sw]
    segments = []
    for a, b in zip(bounds[:-1], bounds[1:]):
        if max(col_ink[a:b]) < 0.03:
            return [photo]
        x0 = max(0, int(math.floor(a / scale)) - (6 if a > 0 else 0))
        x1 = min(width, int(math.ceil(b / scale)) + (6 if b < sw else 0))
        if x1 - x0 < 80:
            return [photo]
        segments.append((x0, x1))
    if len(segments) < 2:
        return [photo]
    if rtl:
        segments.reverse()
    return [photo.crop((x0, 0, x1, height)) for x0, x1 in segments]


def _detect_line_crops(photo, fallback_psm=6):
    """Detect horizontal text-line crops for line-oriented models (e.g. Javanese jav1)."""
    width, height = photo.size
    if height <= 100:
        return [(photo, 7)]
    scale = min(1.0, 800.0 / float(max(width, height)))
    sw = max(40, int(round(width * scale)))
    sh = max(40, int(round(height * scale)))
    gray = photo.convert("L").resize((sw, sh))
    pixels = gray.tobytes()
    mean_val = sum(pixels) / len(pixels)
    thr = max(110, min(205, int(mean_val - 22)))
    row_ink = [0.0] * sh
    inv_w = 1.0 / float(sw)
    for y in range(sh):
        row_off = y * sw
        dark = 0
        for x in range(sw):
            if pixels[row_off + x] < thr:
                dark += 1
        row_ink[y] = dark * inv_w
    bands = []
    y = 0
    while y < sh:
        if row_ink[y] >= 0.008:
            start = y
            while y < sh and row_ink[y] >= 0.008:
                y += 1
            if y - start >= max(4, int(sh * 0.008)):
                bands.append((start, y))
        else:
            y += 1
    if len(bands) == 1 and height <= max(140, int(width * 0.25)):
        return [(photo, 7)]
    if len(bands) < 3 or len(bands) > 120:
        return [(photo, fallback_psm)]
    crops = []
    for y0_s, y1_s in bands:
        pad = max(4, int(round((y1_s - y0_s) * 0.18 / scale)))
        y0 = max(0, int(math.floor(y0_s / scale)) - pad)
        y1 = min(height, int(math.ceil(y1_s / scale)) + pad)
        band_h = y1 - y0
        if band_h >= 12:
            # Guard tall merged multi-line bands with fallback_psm rather than forcing single-line --psm 7.
            crop_psm = fallback_psm if band_h > 140 else 7
            crops.append((photo.crop((0, y0, width, y1)), crop_psm))
    return crops if len(crops) >= 3 else [(photo, fallback_psm)]


def segment_tesseract_regions(photo, mode=None, default_psm=None):
    """Return ordered list of (PIL.Image, psm) crops according to column/line-crop ordering mode."""
    eff_mode = (mode if mode is not None else TESSERACT_COLUMN_ORDER).strip().lower()
    eff_psm = int(default_psm if default_psm is not None else TESSERACT_PSM)
    if eff_mode == "lines":
        return _detect_line_crops(photo, fallback_psm=eff_psm)
    if eff_mode in ("columns-ltr", "columns-rtl", "ltr", "rtl"):
        rtl = eff_mode in ("columns-rtl", "rtl")
        cols = _detect_column_crops(photo, rtl=rtl)
        if len(cols) > 1:
            col_psm = 6 if eff_psm == 3 else eff_psm
            return [(col, col_psm) for col in cols]
        return [(photo, eff_psm)]
    return [(photo, eff_psm)]


def _run_tesseract_crop(tess_bin, snap_dir, lang, photo, psm, disable_dawg=False, parent_gone=None, timeout=120):
    if parent_gone is not None and parent_gone.is_set():
        return ""
    tmp_fd, img_path = tempfile.mkstemp(prefix="archive-tess-", suffix=".png")
    try:
        with os.fdopen(tmp_fd, "wb") as out_fh:
            photo.save(out_fh, format="PNG")
        cmd = [
            tess_bin,
            img_path,
            "stdout",
            "--tessdata-dir",
            snap_dir,
            "-l",
            lang,
            "--psm",
            str(int(psm)),
        ]
        if disable_dawg:
            cmd.extend(["-c", "load_system_dawg=0", "-c", "load_freq_dawg=0"])
        with _active_tesseract_lock:
            if parent_gone is not None and parent_gone.is_set():
                return ""
            proc = subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                env=_tesseract_offline_env(snap_dir),
            )
            global _active_tesseract_proc
            _active_tesseract_proc = proc
        deadline = time.monotonic() + float(timeout)
        stdout = b""
        stderr = b""
        try:
            while True:
                if parent_gone is not None and parent_gone.is_set():
                    proc.terminate()
                    try:
                        proc.communicate(timeout=2)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.communicate()
                    return ""
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    proc.kill()
                    proc.communicate()
                    raise RuntimeError(f"Tesseract timed out after {timeout}s")
                try:
                    stdout, stderr = proc.communicate(timeout=min(0.25, remaining))
                    break
                except subprocess.TimeoutExpired:
                    continue
        finally:
            _set_active_tesseract_proc(None)
        if parent_gone is not None and parent_gone.is_set():
            return ""
        if proc.returncode != 0:
            detail = stderr.decode("utf-8", errors="replace").strip()[:300]
            raise RuntimeError(f"Tesseract exited with status {proc.returncode}: {detail}")
        return stdout.decode("utf-8", errors="replace").strip()
    finally:
        if os.path.exists(img_path):
            try:
                os.unlink(img_path)
            except OSError:
                pass


def download_tesseract():
    snap_dir = download_tesseract_files(local_only=False)
    lang = _validate_tesseract_lang(TESSERACT_LANG)
    tess_bin = _resolve_tesseract_bin()
    validated = os.path.join(snap_dir, ".validated")
    if os.path.islink(validated):
        raise ValueError(f"Tesseract validation marker must not be a symlink: {validated}")
    if os.path.exists(validated):
        os.unlink(validated)
    traineddata_path = os.path.join(snap_dir, f"{lang}.traineddata")
    if TESSERACT_SCRIPT_BLOCK:
        _verify_traineddata_script_block(traineddata_path, TESSERACT_SCRIPT_BLOCK)
    list_proc = subprocess.run(
        [tess_bin, "--tessdata-dir", snap_dir, "--list-langs"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        env=_tesseract_offline_env(snap_dir),
        timeout=30,
    )
    if list_proc.returncode != 0:
        raise RuntimeError(f"Tesseract --list-langs failed: {list_proc.stderr.strip()[:300]}")
    available = {line.strip() for line in (list_proc.stdout + "\n" + list_proc.stderr).splitlines() if line.strip()}
    if lang not in available:
        raise RuntimeError(f"Tesseract language {lang!r} not reported by --list-langs in {snap_dir}")
    from PIL import Image

    smoke_img = Image.new("RGB", (128, 48), color=(255, 255, 255))
    _run_tesseract_crop(
        tess_bin, snap_dir, lang, smoke_img, psm=TESSERACT_PSM,
        disable_dawg=TESSERACT_DISABLE_DAWG, timeout=30,
    )
    tmp_fd, part = tempfile.mkstemp(prefix=".validated.", suffix=".part", dir=snap_dir)
    os.close(tmp_fd)
    try:
        with open(part, "w", encoding="utf-8") as fh:
            fh.write(f"ok {lang}\n")
        os.replace(part, validated)
        part = None
    finally:
        if part and os.path.exists(part):
            os.unlink(part)


def serve_tesseract(secret):
    parent_gone = threading.Event()
    stopped = threading.Event()

    def _on_signal(*_):
        parent_gone.set()

    if threading.current_thread() is threading.main_thread():
        signal.signal(signal.SIGTERM, _on_signal)
        signal.signal(signal.SIGINT, _on_signal)

    def watch_parent():
        sys.stdin.buffer.read(1)
        parent_gone.set()
        if not stopped.wait(3):
            _stop_active_tesseract_proc()
            os._exit(0)

    threading.Thread(target=watch_parent, daemon=True).start()

    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    from PIL import Image

    snap_dir = download_tesseract_files(local_only=True)
    lang = _validate_tesseract_lang(TESSERACT_LANG)
    tess_bin = _resolve_tesseract_bin()

    def extract_single_image(messages):
        images = []
        for message in messages or []:
            content = message.get("content")
            parts = [] if isinstance(content, str) else (content or [])
            for part in parts:
                if part.get("type") == "image_url":
                    field = part.get("image_url")
                    url = field.get("url") if isinstance(field, dict) else field
                    if not isinstance(url, str) or not url.startswith("data:image/") or "," not in url:
                        raise ValueError("images must be data:image/ URLs")
                    raw = base64.b64decode(url.split(",", 1)[1], validate=True)
                    with Image.open(io.BytesIO(raw)) as photo:
                        images.append(photo.convert("RGB"))
        if len(images) != 1:
            raise ValueError(f"Tesseract worker expects exactly 1 image, got {len(images)}")
        return images[0]

    def recognize_lines(photo):
        regions = segment_tesseract_regions(photo)
        for crop, crop_psm in regions:
            if parent_gone.is_set():
                return
            chunk = _run_tesseract_crop(
                tess_bin,
                snap_dir,
                lang,
                crop,
                psm=crop_psm,
                disable_dawg=TESSERACT_DISABLE_DAWG,
                parent_gone=parent_gone,
            )
            for line in chunk.splitlines():
                stripped = line.rstrip()
                if stripped:
                    yield stripped

    def estimate_line_tokens(line):
        words = line.split()
        if len(words) > 1:
            return len(words)
        return max(1, (len(line) + 1) // 2)

    class Handler(WorkerRequestHandler):
        def do_POST(self):
            try:
                self.handle_post()
            finally:
                gc.collect()

        def handle_post(self):
            if self.path not in ("/read", "/v1/chat/completions") or not hmac.compare_digest(
                self.headers.get("Authorization", ""), secret
            ):
                self.send_error(403)
                return
            if self.path == "/v1/chat/completions":
                self.chat()
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                with Image.open(io.BytesIO(base64.b64decode(data["image"], validate=True))) as source:
                    photo = source.convert("RGB")
                del data
                text = "\n".join(recognize_lines(photo))
                body = json.dumps({"text": text}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                _stop_active_tesseract_proc()
            except Exception:
                self.send_error(500)

        def chat(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                raw_max = data.get("max_tokens", 4096)
                if isinstance(raw_max, bool):
                    self.send_error(400)
                    return
                max_tokens = int(raw_max)
                if not 0 < max_tokens <= MAX_TOKENS_CEILING:
                    self.send_error(400)
                    return
                photo = extract_single_image(data.get("messages"))
                stream = data.get("stream") is True
                del data
            except Exception:
                self.send_error(400)
                return
            started = False
            try:
                if stream:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    started = True
                lines = []
                emitted_tokens = 0
                finish = "stop"
                for idx, line in enumerate(recognize_lines(photo)):
                    line_tokens = estimate_line_tokens(line)
                    if emitted_tokens + line_tokens > max_tokens:
                        remaining = max(0, max_tokens - emitted_tokens)
                        clipped = line[: remaining * 2] if len(line.split()) <= 1 else " ".join(line.split()[:remaining])
                        piece = ("\n" + clipped) if (idx > 0 and clipped) else clipped
                        if stream and piece:
                            self.event({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
                        if clipped:
                            lines.append(clipped)
                        emitted_tokens = max_tokens
                        finish = "length"
                        break
                    piece = ("\n" + line) if idx > 0 else line
                    if stream and piece:
                        self.event({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
                    lines.append(line)
                    emitted_tokens += line_tokens
                answer = "\n".join(lines)
                usage = {"completion_tokens": max(1, emitted_tokens)}
                if stream:
                    self.event({"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage})
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()
                    return
                body = json.dumps({
                    "choices": [{"index": 0, "finish_reason": finish,
                                 "message": {"role": "assistant", "content": answer}}],
                    "usage": usage,
                }).encode()
                started = True
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                _stop_active_tesseract_proc()
            except Exception:
                try:
                    if not started:
                        self.send_error(500)
                    elif stream:
                        self.event({"error": {"message": "The Tesseract model failed while reading"}})
                except OSError:
                    pass

        def event(self, payload):
            self.wfile.write(b"data: " + json.dumps(payload).encode() + b"\n\n")
            self.wfile.flush()

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        print(f"ARCHIVE_MODEL_PORT {server.server_port}", flush=True)
        server.timeout = 0.25
        while not parent_gone.is_set():
            server.handle_request()
    _stop_active_tesseract_proc()
    stopped.set()


def _validate_indra_url(url):
    import urllib.parse
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https":
        raise ValueError(f"Indra download URL must use https: {url}")
    host = (parsed.hostname or "").lower()
    allowed = (
        host == "huggingface.co"
        or host.endswith(".huggingface.co")
        or host == "hf.co"
        or host.endswith(".hf.co")
    )
    if not allowed:
        raise ValueError(f"Indra download host not allowed: {host}")
    return url


def _indra_urlopen(req, timeout=300):
    import urllib.parse
    import urllib.request
    class _SafeRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            resolved = urllib.parse.urljoin(req.full_url, newurl)
            _validate_indra_url(resolved)
            return super().redirect_request(req, fp, code, msg, headers, resolved)

    opener = urllib.request.build_opener(_SafeRedirect())
    return opener.open(req, timeout=timeout)


def _ensure_no_symlink_components(base_dir, parts):
    current = os.path.abspath(base_dir)
    if os.path.islink(current):
        raise ValueError(f"refusing symlinked Indra store root: {current}")
    os.makedirs(current, exist_ok=True)
    for part in parts:
        current = os.path.join(current, part)
        if os.path.islink(current):
            raise ValueError(f"refusing symlinked Indra path component: {part}")
        if not os.path.exists(current):
            os.mkdir(current)
        elif not os.path.isdir(current):
            raise ValueError(f"expected directory in Indra path: {part}")
    return current


def download_indra_files(local_only=False):
    import tempfile
    import urllib.parse
    import urllib.request
    if local_only:
        os.environ["HF_HUB_OFFLINE"] = "1"
        os.environ["TRANSFORMERS_OFFLINE"] = "1"
    if not FILES:
        raise ValueError("ARCHIVE_MODEL_FILES is required for Full Indra 1.2 runtime")
    repo = os.environ["ARCHIVE_MODEL_REPO"]
    revision = os.environ["ARCHIVE_MODEL_REVISION"]
    hf_home = os.environ["HF_HOME"]
    repo_folder = "models--" + repo.replace("/", "--")
    snap_dir = _ensure_no_symlink_components(hf_home, ["hub", repo_folder, "snapshots", revision])
    snap_real = os.path.realpath(snap_dir)
    hf_real = os.path.realpath(hf_home)
    if not (snap_real == hf_real or snap_real.startswith(hf_real + os.sep)):
        raise ValueError("Indra snapshot directory escaped weights root")
    if local_only:
        validated_marker = os.path.join(snap_dir, ".validated")
        if os.path.islink(validated_marker) or not os.path.isfile(validated_marker):
            raise FileNotFoundError(f"Full Indra weights not validated at {snap_dir}")
    for filename, meta in sorted(FILES.items()):
        if (
            not filename
            or os.path.isabs(filename)
            or "/" in filename
            or "\\" in filename
            or filename in (".", "..")
        ):
            raise ValueError(f"invalid Indra filename: {filename!r}")
        expected_bytes = int(meta["bytes"])
        expected_sha = str(meta["sha256"]).lower()
        target = os.path.join(snap_dir, filename)
        if os.path.islink(target):
            raise ValueError(f"refusing symlinked Indra weight file: {filename}")
        if os.path.realpath(os.path.dirname(target)) != snap_real:
            raise ValueError(f"path escape for Indra file: {filename}")
        if os.path.isfile(target):
            st = os.stat(target)
            if st.st_size == expected_bytes:
                h = sha256()
                with open(target, "rb") as fh:
                    while True:
                        chunk = fh.read(1 << 20)
                        if not chunk:
                            break
                        h.update(chunk)
                if h.hexdigest() == expected_sha:
                    continue
            if local_only:
                raise ValueError(f"corrupt or mismatched pinned Indra file: {filename}")
        elif local_only:
            raise FileNotFoundError(f"missing pinned Indra file: {filename}")
        raw_url = meta.get("url") or f"https://huggingface.co/{repo}/resolve/{revision}/{urllib.parse.quote(filename)}"
        url = _validate_indra_url(raw_url)
        part = None
        try:
            req = urllib.request.Request(url, headers={"User-Agent": "ArchiveProcessor/1.0"})
            h = sha256()
            written = 0
            with tempfile.NamedTemporaryFile(dir=snap_dir, prefix=".indra-dl-", suffix=".part", delete=False) as out_f:
                part = out_f.name
                with _indra_urlopen(req, timeout=300) as resp:
                    while True:
                        chunk = resp.read(1 << 20)
                        if not chunk:
                            break
                        written += len(chunk)
                        if written > expected_bytes:
                            raise ValueError(f"Indra file exceeded expected bytes: {filename}")
                        h.update(chunk)
                        out_f.write(chunk)
            if written != expected_bytes or h.hexdigest() != expected_sha:
                raise ValueError(f"Indra checksum/size mismatch for {filename}")
            os.replace(part, target)
            part = None
        finally:
            if part and os.path.exists(part):
                os.unlink(part)
    return snap_dir


def download_indra():
    import tempfile
    snap_dir = download_indra_files(local_only=False)
    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    import cv2
    import indra_ocr

    cv2.setNumThreads(1)
    engine = indra_ocr.load(
        path=snap_dir,
        variant="default",
        mode="ocr",
        threads=4,
        providers=["CPUExecutionProvider"],
        rot_gate=False,
    )
    if getattr(engine.ocr, "script", None) is None:
        raise RuntimeError("Full Indra 1.2 validation failed: script.onnx did not load")
    del engine
    gc.collect()
    validated = os.path.join(snap_dir, ".validated")
    part = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=snap_dir, prefix=".indra-val-", suffix=".part", delete=False) as fh:
            part = fh.name
            fh.write("ok\n")
        os.replace(part, validated)
        part = None
    finally:
        if part and os.path.exists(part):
            os.unlink(part)


def _probe_indra_script(ocr, gray):
    import numpy as np
    import indra_ocr
    from indra_ocr.pipeline import crop_lines, pad_batch, width_batches

    thumb = indra_ocr.pipeline.preview(gray)
    oprobs = ocr.orientation_probs(thumb)
    orient_list = [round(float(x), 6) for x in oprobs] if oprobs is not None else []
    vertical_prob = float(oprobs[4]) if oprobs is not None and len(oprobs) > 4 else 0.0
    orient_argmax = int(np.argmax(oprobs)) if oprobs is not None and len(oprobs) > 0 else 0

    det = ocr.detect(gray)
    boxes = det[0] if isinstance(det, tuple) else det
    groups = list(getattr(ocr, "script_groups", ("base", "cjk", "rtl", "world")))
    script_probs = {g: 0.0 for g in groups}
    region_cov = {g: 0.0 for g in groups}
    hw_fraction = None
    line_count = int(len(boxes)) if boxes is not None else 0

    if line_count > 0:
        areas = np.maximum(1.0, (boxes[:, 2] - boxes[:, 0]) * (boxes[:, 3] - boxes[:, 1])).astype(np.float64)
        total_area = float(areas.sum()) or 1.0
        crops = crop_lines(gray, boxes[:, :4], ocr.height, getattr(ocr, "mask", None))
        if getattr(ocr, "script", None) is not None and crops:
            probs_all = np.zeros((len(crops), len(groups)), dtype=np.float64)
            for idx in width_batches([c.shape[1] for c in crops], 64):
                arr, widths = pad_batch([crops[j] for j in idx])
                p = ocr.script.run(None, {"x": arr, "widths": widths})[0]
                for k, j in enumerate(idx):
                    if p.ndim == 1:
                        probs_all[j, 0] = 1.0 - float(p[k])
                        if len(groups) > 1:
                            probs_all[j, 1] = float(p[k])
                    else:
                        probs_all[j] = p[k]
            weights = areas / total_area
            weighted_mean = (probs_all * weights[:, None]).sum(axis=0)
            for i, g in enumerate(groups):
                script_probs[g] = round(float(weighted_mean[i]), 6)
            winners = np.argmax(probs_all, axis=1)
            for i, g in enumerate(groups):
                region_cov[g] = round(float(areas[winners == i].sum() / total_area), 6)
        if getattr(ocr, "hw_cls", None) is not None and crops:
            hw_flags = ocr.line_handwriting(crops, 64) if hasattr(ocr, "line_handwriting") else None
            if hw_flags is not None and len(hw_flags) == len(crops):
                hw_fraction = round(float(sum(1 for flag in hw_flags if flag) / len(hw_flags)), 6)

    return {
        "line_count": line_count,
        "script_groups": groups,
        "script_probabilities": script_probs,
        "region_coverage": region_cov,
        "orient_probabilities": orient_list,
        "orient_argmax": orient_argmax,
        "vertical_probability": round(vertical_prob, 6),
        "rtl_probability": script_probs.get("rtl", 0.0),
        "rtl_coverage": region_cov.get("rtl", 0.0),
        "handwriting_line_fraction": hw_fraction,
    }


def _probe_indra_geometry(ocr, gray):
    """Estimate bounded fine-deskew angle and curvature spread from Indra's orient + line detector."""
    import cv2
    import numpy as np
    import indra_ocr

    shape = getattr(gray, "shape", (0, 0))
    h, w = int(shape[0]) if len(shape) >= 2 else 0, int(shape[1]) if len(shape) >= 2 else 0
    thumb = indra_ocr.pipeline.preview(gray)
    oprobs = ocr.orientation_probs(thumb)
    vertical_prob = float(oprobs[4]) if oprobs is not None and len(oprobs) > 4 else 0.0
    orient_argmax = int(np.argmax(oprobs)) if oprobs is not None and len(oprobs) > 0 else 0

    det = ocr.detect(gray)
    boxes = det[0] if isinstance(det, tuple) else det
    line_count = int(len(boxes)) if boxes is not None else 0
    slopes = []

    if line_count > 0 and w > 0 and h > 0:
        min_line_w = 0.25 * float(w)
        for box in boxes:
            x1 = max(0, int(round(float(box[0]))))
            y1 = max(0, int(round(float(box[1]))))
            x2 = min(w, int(round(float(box[2]))))
            y2 = min(h, int(round(float(box[3]))))
            bw = x2 - x1
            bh = y2 - y1
            if bw < min_line_w or bh < 6:
                continue
            crop = gray[y1:y2, x1:x2]
            if crop.size == 0:
                continue
            # Estimate sub-degree line slope from dark ink pixels inside Indra's detected line box.
            _, inv = cv2.threshold(crop, 0, 255, cv2.THRESH_BINARY_INV + cv2.THRESH_OTSU)
            ys, xs = np.nonzero(inv)
            if len(xs) < 20:
                continue
            # Fit y = m*x + b (y-down: positive slope means line falls to the right).
            xm = float(xs.mean())
            ym = float(ys.mean())
            dx = xs.astype(np.float64) - xm
            dy = ys.astype(np.float64) - ym
            denom = float(np.dot(dx, dx))
            if denom <= 1e-6:
                continue
            slope = float(np.dot(dx, dy)) / denom
            angle_deg = float(np.degrees(np.arctan(slope)))
            if -25.0 <= angle_deg <= 25.0:
                slopes.append(angle_deg)

    fine_skew = round(float(np.median(slopes)), 4) if slopes else None
    iqr = (
        round(float(np.percentile(slopes, 75) - np.percentile(slopes, 25)), 4)
        if len(slopes) >= 4
        else None
    )
    return {
        "fine_skew_degrees": fine_skew,
        "line_angle_iqr_degrees": iqr,
        "line_count": line_count,
        "wide_line_count": len(slopes),
        "vertical_probability": round(vertical_prob, 6),
        "orient_argmax": orient_argmax,
    }


def _convert_doclang_output(raw, want_html=False):
    """Convert Granite Docling V2 DocLang output to HTML or Markdown via pinned docling-core.

    Raises RuntimeError if docling-core is unavailable or deserialization fails so callers
    trigger structured fallback to whole-page OCR instead of accepting unconverted tags.
    """
    text = (raw or "").strip()
    if not text:
        return ""
    try:
        from docling_core.transforms.deserializer.doclang import DocLangDocDeserializer
        doc = DocLangDocDeserializer().deserialize_str(text)
        converted = (doc.export_to_html() if want_html else doc.export_to_markdown()).strip()
    except Exception as exc:
        raise RuntimeError(f"doclang_conversion_failed: {type(exc).__name__}: {exc}") from exc
    if not converted:
        raise RuntimeError("doclang_conversion_failed: empty_converted_output")
    return converted


def _parse_html_tables_for_probe(raw):
    """Extract structured table grids (including rowspan/colspan/is_header) from HTML markup."""
    from html.parser import HTMLParser

    class _Parser(HTMLParser):
        def __init__(self):
            super().__init__()
            self.tables = []
            self._cur_table = None
            self._cur_row = None
            self._cur_cell = None
            self._buf = []

        def handle_starttag(self, tag, attrs):
            t = tag.lower()
            amap = {k.lower(): (v or "") for k, v in attrs}
            if t == "table":
                self._cur_table = []
            elif t == "tr" and self._cur_table is not None:
                self._cur_row = []
            elif t in ("td", "th") and self._cur_row is not None:
                def _span(val):
                    try:
                        return int(val.strip())
                    except Exception:
                        return 1
                self._cur_cell = {
                    "is_header": t == "th",
                    "row_span": _span(amap.get("rowspan", "1")),
                    "col_span": _span(amap.get("colspan", "1")),
                    "text": "",
                }
                self._buf = []
            elif t == "br" and self._cur_cell is not None:
                self._buf.append(" ")

        def handle_data(self, data):
            if self._cur_cell is not None:
                self._buf.append(data)

        def handle_endtag(self, tag):
            t = tag.lower()
            if t in ("td", "th") and self._cur_cell is not None and self._cur_row is not None:
                self._cur_cell["text"] = " ".join("".join(self._buf).split())
                self._cur_row.append(self._cur_cell)
                self._cur_cell = None
                self._buf = []
            elif t == "tr" and self._cur_row is not None and self._cur_table is not None:
                if self._cur_row:
                    self._cur_table.append(self._cur_row)
                self._cur_row = None
            elif t == "table" and self._cur_table is not None:
                if self._cur_table:
                    self.tables.append(self._cur_table)
                self._cur_table = None

    p = _Parser()
    p.feed(raw or "")
    p.close()

    structured = []
    for t_idx, raw_rows in enumerate(p.tables):
        occupied = set()
        cells = []
        emitted_row_count = len(raw_rows)
        max_col = 0
        for r_idx, row in enumerate(raw_rows):
            c_idx = 0
            for cell in row:
                while (r_idx, c_idx) in occupied:
                    c_idx += 1
                rs = cell["row_span"]
                cs = cell["col_span"]
                if 1 <= rs <= 64 and 1 <= cs <= 64:
                    for dr in range(rs):
                        for dc in range(cs):
                            occupied.add((r_idx + dr, c_idx + dc))
                cells.append({
                    "row": r_idx,
                    "column": c_idx,
                    "row_span": rs,
                    "col_span": cs,
                    "is_header": cell["is_header"],
                    "text": cell["text"],
                })
                advance = max(1, min(64, cs))
                max_col = max(max_col, c_idx + advance)
                c_idx += advance
        structured.append({
            "id": t_idx,
            "row_count": emitted_row_count,
            "column_count": max_col,
            "cells": cells,
        })
    return structured


def _probe_indra_layout_table(ocr, gray):
    """Run Full Indra 1.2 det + order + tsr_split + tsr_rel and return normalized regions, tables, and plain text."""
    shape = getattr(gray, "shape", (0, 0))
    h, w = int(shape[0]) if len(shape) >= 2 else 0, int(shape[1]) if len(shape) >= 2 else 0
    page = ocr(gray)
    if getattr(page, "source", "") == "error":
        raise RuntimeError("Indra OCR returned error status")
    regions = []
    for idx, blk in enumerate(getattr(page, "blocks", None) or []):
        if not isinstance(blk, dict):
            continue
        bbox = blk.get("bbox")
        if bbox is not None and len(bbox) == 4 and w > 0 and h > 0:
            x1 = max(0.0, min(1.0, float(bbox[0]) / float(w)))
            y1 = max(0.0, min(1.0, float(bbox[1]) / float(h)))
            x2 = max(x1, min(1.0, float(bbox[2]) / float(w)))
            y2 = max(y1, min(1.0, float(bbox[3]) / float(h)))
            norm_box = [round(x1, 6), round(y1, 6), round(max(1e-6, x2 - x1), 6), round(max(1e-6, y2 - y1), 6)]
        else:
            norm_box = [0.0, 0.0, 1.0, 1.0]
        regions.append({
            "id": idx,
            "label": str(blk.get("label") or "Text"),
            "box": norm_box,
            "reading_order_index": idx,
            "text": str(blk.get("text") or "").strip(),
        })
    md = str(getattr(page, "markdown", "") or "")
    plain = str(getattr(page, "text", "") or "").strip()
    tables = _parse_html_tables_for_probe(md)
    timings = getattr(page, "timings", None)
    return {
        "regions": regions,
        "tables": tables,
        "plain_text": plain,
        "markdown": md,
        "timings": timings if isinstance(timings, dict) else {},
    }


def serve_indra(secret):
    parent_gone = threading.Event()
    stopped = threading.Event()

    def _on_signal(*_):
        parent_gone.set()

    if threading.current_thread() is threading.main_thread():
        signal.signal(signal.SIGTERM, _on_signal)
        signal.signal(signal.SIGINT, _on_signal)

    def watch_parent():
        sys.stdin.buffer.read(1)
        parent_gone.set()
        if not stopped.wait(3):
            os._exit(0)

    threading.Thread(target=watch_parent, daemon=True).start()

    os.environ["HF_HUB_OFFLINE"] = "1"
    os.environ["TRANSFORMERS_OFFLINE"] = "1"
    import cv2
    import numpy as np
    import indra_ocr

    cv2.setNumThreads(1)
    snap_dir = download_indra_files(local_only=True)
    engine = indra_ocr.load(
        path=snap_dir,
        variant="default",
        mode="ocr",
        threads=4,
        providers=["CPUExecutionProvider"],
        rot_gate=False,
    )
    ocr = engine.ocr

    def decode_gray(raw_bytes):
        arr = np.frombuffer(raw_bytes, dtype=np.uint8)
        gray = cv2.imdecode(arr, cv2.IMREAD_GRAYSCALE)
        if gray is None:
            raise ValueError("Failed to decode image bytes")
        return gray

    def extract_single_image(messages):
        images = []
        for message in messages or []:
            content = message.get("content")
            parts = [] if isinstance(content, str) else (content or [])
            for part in parts:
                if part.get("type") == "image_url":
                    field = part.get("image_url")
                    url = field.get("url") if isinstance(field, dict) else field
                    if not isinstance(url, str) or not url.startswith("data:image/") or "," not in url:
                        raise ValueError("images must be data:image/ URLs")
                    raw = base64.b64decode(url.split(",", 1)[1], validate=True)
                    images.append(decode_gray(raw))
        if len(images) != 1:
            raise ValueError(f"Indra worker expects exactly 1 image, got {len(images)}")
        return images[0]

    def recognize_lines(gray):
        page = ocr(gray)
        if getattr(page, "source", "") == "error":
            raise RuntimeError("Indra OCR returned error status")
        text = (getattr(page, "text", "") or "").strip()
        for line in text.splitlines():
            stripped = line.rstrip()
            if stripped:
                yield stripped

    def estimate_line_tokens(line):
        words = line.split()
        if len(words) > 1:
            return len(words)
        return max(1, (len(line) + 1) // 2)

    class Handler(WorkerRequestHandler):
        def do_POST(self):
            try:
                self.handle_post()
            finally:
                gc.collect()

        def handle_post(self):
            if self.path not in (
                "/read",
                "/v1/chat/completions",
                "/v1/script-probe",
                "/v1/geometry-probe",
                "/v1/layout-table-probe",
            ) or not hmac.compare_digest(
                self.headers.get("Authorization", ""), secret
            ):
                self.send_error(403)
                return
            if self.path == "/v1/chat/completions":
                self.chat()
                return
            if self.path == "/v1/script-probe":
                self.script_probe()
                return
            if self.path == "/v1/geometry-probe":
                self.geometry_probe()
                return
            if self.path == "/v1/layout-table-probe":
                self.layout_table_probe()
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                raw_max = data.get("max_tokens", 4096)
                if isinstance(raw_max, bool):
                    self.send_error(400)
                    return
                max_tokens = int(raw_max)
                if not 0 < max_tokens <= MAX_TOKENS_CEILING:
                    self.send_error(400)
                    return
                gray = decode_gray(base64.b64decode(data["image"], validate=True))
                del data
                lines = []
                emitted_tokens = 0
                truncated = False
                for line in recognize_lines(gray):
                    line_tokens = estimate_line_tokens(line)
                    if emitted_tokens + line_tokens > max_tokens:
                        truncated = True
                        break
                    lines.append(line)
                    emitted_tokens += line_tokens
                text = "" if truncated else "\n".join(lines)
                body = json.dumps({"text": text}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                self.send_error(500)

        def script_probe(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                gray = decode_gray(base64.b64decode(data["image"], validate=True))
                del data
                result = _probe_indra_script(ocr, gray)
                body = json.dumps(result).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                self.send_error(500)

        def geometry_probe(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                gray = decode_gray(base64.b64decode(data["image"], validate=True))
                del data
                result = _probe_indra_geometry(ocr, gray)
                body = json.dumps(result).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                self.send_error(500)

        def layout_table_probe(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                gray = decode_gray(base64.b64decode(data["image"], validate=True))
                del data
                result = _probe_indra_layout_table(ocr, gray)
                body = json.dumps(result).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                self.send_error(500)

        def chat(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                raw_max = data.get("max_tokens", 4096)
                if isinstance(raw_max, bool):
                    self.send_error(400)
                    return
                max_tokens = int(raw_max)
                if not 0 < max_tokens <= MAX_TOKENS_CEILING:
                    self.send_error(400)
                    return
                gray = extract_single_image(data.get("messages"))
                stream = data.get("stream") is True
                del data
            except Exception:
                self.send_error(400)
                return
            started = False
            try:
                if stream:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    started = True
                lines = []
                emitted_tokens = 0
                finish = "stop"
                for idx, line in enumerate(recognize_lines(gray)):
                    if parent_gone.is_set():
                        return
                    line_tokens = estimate_line_tokens(line)
                    if emitted_tokens + line_tokens > max_tokens:
                        remaining = max(0, max_tokens - emitted_tokens)
                        clipped = line[: remaining * 2] if len(line.split()) <= 1 else " ".join(line.split()[:remaining])
                        piece = ("\n" + clipped) if (idx > 0 and clipped) else clipped
                        if stream and piece:
                            self.event({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
                        if clipped:
                            lines.append(clipped)
                        emitted_tokens = max_tokens
                        finish = "length"
                        break
                    piece = ("\n" + line) if idx > 0 else line
                    if stream and piece:
                        self.event({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
                    lines.append(line)
                    emitted_tokens += line_tokens
                answer = "\n".join(lines)
                usage = {"completion_tokens": max(1, emitted_tokens)}
                if stream:
                    self.event({"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage})
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()
                    return
                body = json.dumps({
                    "choices": [{"index": 0, "finish_reason": finish,
                                 "message": {"role": "assistant", "content": answer}}],
                    "usage": usage,
                }).encode()
                started = True
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                try:
                    if not started:
                        self.send_error(500)
                    elif stream:
                        self.event({"error": {"message": "The Indra model failed while reading"}})
                except OSError:
                    pass

        def event(self, payload):
            self.wfile.write(b"data: " + json.dumps(payload).encode() + b"\n\n")
            self.wfile.flush()

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        print(f"ARCHIVE_MODEL_PORT {server.server_port}", flush=True)
        server.timeout = 0.25
        while not parent_gone.is_set():
            server.handle_request()
    stopped.set()


def download():
    if RUNTIME == "kraken-cpu":
        download_kraken()
        return
    if RUNTIME == "llama-gguf":
        download_llama_gguf()
        return
    if RUNTIME == "onnx":
        download_onnx()
        return
    if RUNTIME == "tesseract":
        download_tesseract()
        return
    if RUNTIME == "indra-cpu":
        download_indra()
        return
    ensure_mlx_runtime()
    # Check the installed inference software before marking the download complete.
    from mlx_vlm import load, stream_generate  # noqa: F401

    required_module = os.environ.get("ARCHIVE_MODEL_REQUIRED_MODULE")
    if required_module:
        import_module(f"mlx_vlm.models.{required_module}")
    if DOCLANG_CONVERT:
        from docling_core.transforms.deserializer.doclang import DocLangDocDeserializer  # noqa: F401
    if QUANTIZE_BITS > 0:
        qdir = quantized_dir()
        tmp_dir = qdir + ".tmp"
        staging_cache = quantization_staging_cache()
        if os.path.isdir(qdir) and has_quantized_weights(qdir):
            model, processor = load(qdir, trust_remote_code=False)
            del model, processor
            clean_quantization_staging(tmp_dir, staging_cache)
            return
        model_path = snapshot(local_only=True, cache_dir=staging_cache)
        import mlx.core as mx
        from mlx_vlm import convert

        remove_quantization_path(tmp_dir)
        os.makedirs(os.path.dirname(qdir), exist_ok=True)
        mx.set_cache_limit(MLX_CACHE_LIMIT_BYTES)
        convert(hf_path=model_path, mlx_path=tmp_dir, quantize=True, q_bits=QUANTIZE_BITS, trust_remote_code=False)
        mx.clear_cache()
        # Verify the staged quantized directory loads cleanly before publishing or removing the source cache.
        model, processor = load(tmp_dir, trust_remote_code=False)
        del model, processor
        with open(os.path.join(tmp_dir, ".complete"), "w", encoding="utf-8") as sentinel:
            sentinel.write("ok\n")
        if not has_quantized_weights(tmp_dir):
            shutil.rmtree(tmp_dir, ignore_errors=True)
            raise ValueError("local quantization produced incomplete weights")
        if os.path.exists(qdir):
            shutil.rmtree(qdir)
        os.replace(tmp_dir, qdir)
        clean_quantization_staging(tmp_dir, staging_cache)
        return
    snapshot()


def clean_quantization_staging(tmp_dir, staging_cache):
    # Drop only this revision's temporary files, after its published weights have been validated.
    # A cleanup error fails the install so a retry will finish it before Swift writes the installed marker.
    for directory in (tmp_dir, staging_cache):
        remove_quantization_path(directory)


def remove_quantization_path(path):
    if os.path.isdir(path) and not os.path.islink(path):
        shutil.rmtree(path)
    elif os.path.lexists(path):
        os.unlink(path)


def snapshot(local_only=False, cache_dir=None, verify_files=True):
    if not FILES:
        raise ValueError("the managed model requires a pinned file manifest")
    from huggingface_hub import snapshot_download

    patterns = list(FILES)
    if SUBPATH:
        patterns = [f"{SUBPATH}/{p}" for p in patterns]
    if not local_only:
        from huggingface_hub.constants import HF_HUB_OFFLINE
        if not HF_HUB_OFFLINE:
            from huggingface_hub import get_hf_file_metadata, hf_hub_url
            for filename, expected in zip(patterns, FILES.values()):
                url = hf_hub_url(MODEL, filename, revision=REVISION)
                if get_hf_file_metadata(url, token=False).size != expected["bytes"]:
                    raise ValueError("the remote model file differs in size from the pinned release")
    kwargs = {"revision": REVISION, "token": False, "local_files_only": local_only, "allow_patterns": patterns}
    if cache_dir is not None:
        kwargs["cache_dir"] = cache_dir
    path = snapshot_download(MODEL, **kwargs)
    model_path = os.path.join(path, SUBPATH) if SUBPATH else path
    if verify_files:
        # MLX discovers weight shards and Transformers assets by scanning the directory.
        # A cached snapshot can contain files from an earlier, less restrictive download.
        for root, subdirs, filenames in os.walk(model_path):
            for subdir in subdirs:
                directory = os.path.relpath(os.path.join(root, subdir), model_path)
                if os.path.islink(os.path.join(root, subdir)) or not any(
                    filename.startswith(directory + "/") for filename in FILES
                ):
                    raise ValueError("the cached model contains an unpinned directory")
            for filename in filenames:
                relative = os.path.relpath(os.path.join(root, filename), model_path)
                if relative not in FILES:
                    raise ValueError("the cached model contains an unpinned file")
        for filename, expected in FILES.items():
            file_path = os.path.join(model_path, filename)
            info = os.stat(file_path)
            if not stat.S_ISREG(info.st_mode) or info.st_size != expected["bytes"]:
                raise ValueError("the cached model file differs from the pinned release")
            with open(file_path, "rb") as stream:
                if file_digest(stream, "sha256").hexdigest() != expected["sha256"]:
                    raise ValueError("the cached model file differs from the pinned release")
    return model_path


def pin_image_processor(processor):
    """Pin image-processor pixel bounds when ARCHIVE_MODEL_MIN_PIXELS / MAX_PIXELS are set (P26-8)."""
    raw_min = (os.environ.get("ARCHIVE_MODEL_MIN_PIXELS") or "").strip()
    raw_max = (os.environ.get("ARCHIVE_MODEL_MAX_PIXELS") or "").strip()
    if not raw_min and not raw_max:
        return
    if not raw_min or not raw_max:
        raise ValueError("ARCHIVE_MODEL_MIN_PIXELS and ARCHIVE_MODEL_MAX_PIXELS must both be set")
    min_pixels = int(raw_min)
    max_pixels = int(raw_max)
    if min_pixels <= 0 or max_pixels < min_pixels:
        raise ValueError(f"invalid pixel bounds: min={min_pixels}, max={max_pixels}")
    ip = getattr(processor, "image_processor", None)
    if ip is None:
        return
    if hasattr(ip, "min_pixels"):
        ip.min_pixels = min_pixels
    if hasattr(ip, "max_pixels"):
        ip.max_pixels = max_pixels
    size = getattr(ip, "size", None)
    if isinstance(size, dict):
        size["shortest_edge"] = min_pixels
        size["longest_edge"] = max_pixels
    elif hasattr(ip, "size"):
        ip.size = {"shortest_edge": min_pixels, "longest_edge": max_pixels}


def patch_paddleocr_vl_config():
    """Normalize transformers-5.x PaddleOCR-VL configs (e.g. BDRC/tibetan-ocr) for mlx-vlm 0.7.4.

    Upstream transformers 5.x checkpoints store text parameters in a nested `text_config` dict
    and set `vision_config.model_type = 'paddleocr_vl_vision'`. mlx-vlm 0.7.4's PaddleOCR-VL
    config loader overwrites `text_config` from root keys and rejects `'paddleocr_vl_vision'`.
    """
    required_module = (os.environ.get("ARCHIVE_MODEL_REQUIRED_MODULE") or "").strip()
    if required_module != "paddleocr_vl" and not SEQUENTIAL_IMAGE_POSITIONS:
        return
    import inspect
    from mlx_vlm.models.paddleocr_vl import config as pcfg

    if getattr(pcfg, "_archive_suite_patched", False):
        return
    orig_vision_from_dict = pcfg.VisionConfig.from_dict

    def _patched_vision_from_dict(cls, params):
        if isinstance(params, dict) and params.get("model_type") == "paddleocr_vl_vision":
            params = {**params, "model_type": "paddleocr_vl"}
        return orig_vision_from_dict.__func__(cls, params)

    def _patched_model_from_dict(cls, params):
        # mlx-vlm reloads component configs from this dictionary after constructing
        # ModelConfig. Keep normalization in the shared dictionary, as upstream does.
        nested_text = params.get("text_config")
        if isinstance(nested_text, dict):
            merged = {k: v for k, v in params.items() if k not in ("vision_config", "text_config")}
            merged.update(nested_text)
            if merged.get("model_type") == "paddleocr_vl_text":
                merged["model_type"] = "paddleocr_vl"
            params["text_config"] = merged
        else:
            params["text_config"] = {k: v for k, v in params.items() if k != "vision_config"}
        return cls(**{k: v for k, v in params.items() if k in inspect.signature(cls).parameters})

    pcfg.VisionConfig.from_dict = classmethod(_patched_vision_from_dict)
    pcfg.ModelConfig.from_dict = classmethod(_patched_model_from_dict)
    pcfg._archive_suite_patched = True


def apply_sequential_image_positions(model):
    """Use sequential 1D position IDs for image tokens when ARCHIVE_MODEL_SEQUENTIAL_IMAGE_POSITIONS=1.

    BDRC/tibetan-ocr (Yigdzin) was trained with sequential positions for image tokens
    (mm_token_type_ids=zeros in transformers). Passing image_grid_thw=None to PaddleOCR-VL's
    get_rope_index produces identical sequential positions broadcast across all 3 M-RoPE axes.
    """
    if not SEQUENTIAL_IMAGE_POSITIONS:
        return
    lm = getattr(model, "language_model", None)
    orig = getattr(lm, "get_rope_index", None)
    if lm is None or orig is None:
        raise RuntimeError(
            "model does not expose language_model.get_rope_index required for sequential image token positions"
        )

    def _sequential_rope_index(input_ids, image_grid_thw=None, video_grid_thw=None, attention_mask=None):
        return orig(input_ids, None, None, attention_mask)

    lm.get_rope_index = _sequential_rope_index


def serve_kraken(secret):
    parent_gone = threading.Event()
    stopped = threading.Event()

    def watch_parent():
        sys.stdin.buffer.read(1)
        parent_gone.set()
        if not stopped.wait(2):
            os._exit(0)

    threading.Thread(target=watch_parent, daemon=True).start()

    import torch
    from kraken.configs import RecognitionInferenceConfig, SegmentationInferenceConfig
    from kraken.tasks import RecognitionTaskModel, SegmentationTaskModel
    from PIL import Image

    torch.set_num_threads(min(4, os.cpu_count() or 2))
    snap_dir = download_kraken_files(local_only=True)
    seg_path = os.path.join(snap_dir, KRAKEN_SEGMENTER) if KRAKEN_SEGMENTER else None
    rec_path = os.path.join(snap_dir, KRAKEN_RECOGNIZER)
    segmenter = SegmentationTaskModel.load_model(seg_path) if seg_path else SegmentationTaskModel.load_model()
    recognizer = RecognitionTaskModel.load_model(rec_path)
    direction = KRAKEN_TEXT_DIRECTION if KRAKEN_TEXT_DIRECTION in ("horizontal-lr", "horizontal-rl") else "horizontal-lr"
    seg_config = SegmentationInferenceConfig(text_direction=direction, accelerator="cpu", precision="32-true")
    rec_config = RecognitionInferenceConfig(
        batch_size=16,
        num_line_workers=0,
        padding=16,
        bidi_reordering=not KRAKEN_VISUAL_RTL,
        accelerator="cpu",
        precision="32-true",
    )

    def extract_single_image(messages):
        images = []
        for message in messages or []:
            content = message.get("content")
            parts = [] if isinstance(content, str) else (content or [])
            for part in parts:
                if part.get("type") == "image_url":
                    field = part.get("image_url")
                    url = field.get("url") if isinstance(field, dict) else field
                    if not isinstance(url, str) or not url.startswith("data:") or "," not in url:
                        raise ValueError("images must be data URLs")
                    raw = base64.b64decode(url.split(",", 1)[1], validate=True)
                    with Image.open(io.BytesIO(raw)) as photo:
                        images.append(photo.convert("RGB"))
        if len(images) != 1:
            raise ValueError(f"Kraken worker expects exactly 1 image, got {len(images)}")
        return images[0]

    def recognize_lines(photo):
        layout = segmenter.predict(im=photo, config=seg_config)
        if not getattr(layout, "lines", None):
            return
        for record in recognizer.predict(photo, layout, rec_config):
            if parent_gone.is_set():
                return
            yield reconstruct_kraken_line(getattr(record, "prediction", ""), visual_rtl=KRAKEN_VISUAL_RTL)

    class Handler(WorkerRequestHandler):
        def do_POST(self):
            try:
                self.handle_post()
            finally:
                gc.collect()

        def handle_post(self):
            if self.path not in ("/read", "/v1/chat/completions") or not hmac.compare_digest(
                self.headers.get("Authorization", ""), secret
            ):
                self.send_error(403)
                return
            if self.path == "/v1/chat/completions":
                self.chat()
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                with Image.open(io.BytesIO(base64.b64decode(data["image"], validate=True))) as source:
                    photo = source.convert("RGB")
                del data
                text = "\n".join(recognize_lines(photo))
                body = json.dumps({"text": text}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                self.send_error(500)

        def chat(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                raw_max = data.get("max_tokens", 4096)
                if isinstance(raw_max, bool):
                    self.send_error(400)
                    return
                max_tokens = int(raw_max)
                if not 0 < max_tokens <= MAX_TOKENS_CEILING:
                    self.send_error(400)
                    return
                photo = extract_single_image(data.get("messages"))
                stream = data.get("stream") is True
                del data
            except Exception:
                self.send_error(400)
                return
            started = False
            try:
                if stream:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    started = True
                lines = []
                emitted_tokens = 0
                finish = "stop"
                for idx, line in enumerate(recognize_lines(photo)):
                    line_tokens = len(line.split())
                    if emitted_tokens + line_tokens > max_tokens:
                        remaining = max(0, max_tokens - emitted_tokens)
                        clipped = " ".join(line.split()[:remaining])
                        piece = ("\n" + clipped) if (idx > 0 and clipped) else clipped
                        if stream and piece:
                            self.event({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
                        if clipped:
                            lines.append(clipped)
                        emitted_tokens = max_tokens
                        finish = "length"
                        break
                    piece = ("\n" + line) if idx > 0 else line
                    if stream and piece:
                        self.event({"choices": [{"index": 0, "delta": {"content": piece}, "finish_reason": None}]})
                    lines.append(line)
                    emitted_tokens += line_tokens
                answer = "\n".join(lines)
                usage = {"completion_tokens": max(1, emitted_tokens)}
                if stream:
                    self.event({"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage})
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()
                    return
                body = json.dumps({
                    "choices": [{"index": 0, "finish_reason": finish,
                                 "message": {"role": "assistant", "content": answer}}],
                    "usage": usage,
                }).encode()
                started = True
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                try:
                    if not started:
                        self.send_error(500)
                    elif stream:
                        self.event({"error": {"message": "The Kraken model failed while reading"}})
                except OSError:
                    pass

        def event(self, payload):
            self.wfile.write(b"data: " + json.dumps(payload).encode() + b"\n\n")
            self.wfile.flush()

        def log_message(self, *_):
            pass

    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        print(f"ARCHIVE_MODEL_PORT {server.server_port}", flush=True)
        server.timeout = 0.25
        while not parent_gone.is_set():
            server.handle_request()
    stopped.set()


def serve(secret):
    if RUNTIME == "kraken-cpu":
        serve_kraken(secret)
        return
    if RUNTIME == "llama-gguf":
        serve_llama_gguf(secret)
        return
    if RUNTIME == "onnx":
        serve_onnx(secret)
        return
    if RUNTIME == "tesseract":
        serve_tesseract(secret)
        return
    if RUNTIME == "indra-cpu":
        serve_indra(secret)
        return
    ensure_mlx_runtime()
    # No SIGTERM handler: the supervisor's stop at app quit relies on SIGTERM's default action (and stdin closing).
    # The parent keeps stdin open. EOF lets an idle worker exit cleanly and bounds
    # the lifetime of a worker still loading or generating after a forced quit.
    parent_gone = threading.Event()
    stopped = threading.Event()

    def watch_parent():
        sys.stdin.buffer.read(1)
        parent_gone.set()
        if not stopped.wait(2):
            os._exit(0)

    threading.Thread(target=watch_parent, daemon=True).start()

    import mlx.core as mx
    from mlx_vlm import load, stream_generate
    from mlx_vlm.prompt_utils import apply_chat_template
    from PIL import Image

    # Reusable buffers only. Weights and the current request's attention
    # cache are live allocations. Never truncate prompt context to meet this cap.
    mx.set_cache_limit(MLX_CACHE_LIMIT_BYTES)
    patch_paddleocr_vl_config()
    if QUANTIZE_BITS > 0:
        local_path = quantized_dir()
        if not (os.path.isdir(local_path) and has_quantized_weights(local_path)):
            raise FileNotFoundError(f"quantized weights missing at {local_path}")
        model, processor = load(local_path, trust_remote_code=False)
    else:
        local_path = snapshot(local_only=True)
        model, processor = load(local_path, trust_remote_code=False)
    pin_image_processor(processor)
    apply_sequential_image_positions(model)

    def chat_inputs(data):
        """The prompt text (or structured messages when a system role is present) and images, in order."""
        messages = data.get("messages") or []
        has_system = any((m.get("role") == "system") for m in messages if isinstance(m, dict))
        texts, structured, images = [], [], []
        for message in messages:
            role = message.get("role") or "user"
            content = message.get("content")
            msg_texts = []
            for part in [{"type": "text", "text": content}] if isinstance(content, str) else content or []:
                if part.get("type") == "text":
                    piece = part.get("text") or ""
                    texts.append(piece)
                    msg_texts.append(piece)
                elif part.get("type") == "image_url":
                    field = part.get("image_url")
                    url = field.get("url") if isinstance(field, dict) else field
                    if not isinstance(url, str) or not url.startswith("data:") or "," not in url:
                        raise ValueError("images must be data URLs")
                    raw = base64.b64decode(url.split(",", 1)[1], validate=True)
                    with Image.open(io.BytesIO(raw)) as photo:
                        images.append(photo.convert("RGB"))
            if has_system:
                structured.append({"role": role, "content": "\n".join(msg_texts)})
        return (structured if has_system else "\n".join(texts)), images

    class Handler(WorkerRequestHandler):
        def do_POST(self):
            try:
                self.handle_post()
            finally:
                # The generator, request body and images are out of scope. The
                # library's normal cleanup runs earlier, and a disconnected
                # repetition stream can skip it altogether.
                mx.clear_cache()

        def handle_post(self):
            if self.path not in ("/read", "/v1/chat/completions") or not hmac.compare_digest(
                self.headers.get("Authorization", ""), secret
            ):
                self.send_error(403)
                return
            if self.path == "/v1/chat/completions":
                self.chat()
                return
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= 6_000_000:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                max_tokens = int(data.get("max_tokens", 640))
                if not 0 < max_tokens <= MAX_TOKENS_CEILING:
                    self.send_error(400)
                    return
                with Image.open(io.BytesIO(base64.b64decode(data["image"], validate=True))) as photo:
                    prompt = data["prompt"]
                    del data
                    chat = apply_chat_template(processor, model.config, prompt, num_images=1)
                    parts, tokens = [], 0
                    for part in stream_generate(
                        model, processor, chat, image=[photo.convert("RGB")],
                        max_tokens=max_tokens, temperature=0.0,
                        skip_special_tokens=SKIP_SPECIAL_TOKENS,
                    ):
                        parts.append(part.text)
                        tokens = part.generation_tokens
                raw_text = "".join(parts) if tokens < max_tokens else ""
                if raw_text and DOCLANG_CONVERT:
                    raw_text = _convert_doclang_output(raw_text, want_html=True)
                body = json.dumps({"text": raw_text}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                pass
            except Exception:
                self.send_error(500)

        def chat(self):
            try:
                size = int(self.headers.get("Content-Length", "0"))
                if not 0 < size <= MAX_CHAT_BYTES:
                    self.send_error(413)
                    return
                data = json.loads(self.rfile.read(size))
                max_tokens = int(data.get("max_tokens", 4096))
                penalty = data.get("repetition_penalty")
                if not 0 < max_tokens <= MAX_TOKENS_CEILING or (
                    penalty is not None and not 1 <= float(penalty) <= 2
                ):
                    self.send_error(400)
                    return
                prompt, images = chat_inputs(data)
                stream = data.get("stream") is True
                options = {
                    "max_tokens": max_tokens,
                    "temperature": float(data.get("temperature", 0.0)),
                    "skip_special_tokens": bool(data.get("skip_special_tokens", SKIP_SPECIAL_TOKENS)),
                }
                effective_penalty = float(penalty) if penalty is not None else DEFAULT_REPETITION_PENALTY
                if effective_penalty is not None:
                    options["repetition_penalty"] = effective_penalty
                if STOP_TOKEN_IDS:
                    options["eos_tokens"] = STOP_TOKEN_IDS
                if LOGIT_BIAS:
                    options["logit_bias"] = LOGIT_BIAS
            except (ValueError, KeyError, TypeError, OSError, AttributeError):
                self.send_error(400)
                return
            started = False
            try:
                thinking = data.get("enable_thinking") is True
                structured_output = data.get("archive_structured_output") is True
                del data
                chat = apply_chat_template(processor, model.config, prompt, num_images=len(images),
                                           enable_thinking=thinking)
                if stream:
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.end_headers()
                    started = True
                parts, tokens = [], 0
                for part in stream_generate(model, processor, chat, image=images or None, **options):
                    tokens = part.generation_tokens
                    if stream and part.text:
                        if not DOCLANG_CONVERT:
                            self.event({"choices": [{"index": 0, "delta": {"content": part.text}, "finish_reason": None}]})
                        elif structured_output:
                            # Reuse the client's non-answer stream guard for unfinished DocLang.
                            # Only the converted document is emitted as answer content.
                            self.event({"choices": [{"index": 0, "delta": {"reasoning_content": part.text},
                                                     "finish_reason": None}]})
                    parts.append(part.text)
                finish = "length" if tokens >= max_tokens else "stop"
                answer = "".join(parts)
                if DOCLANG_CONVERT:
                    # Convert the whole document before returning any text. A cut document is
                    # reported as length without trying to deserialize or exposing raw tokens.
                    answer = (_convert_doclang_output(answer, want_html=structured_output or not stream)
                              if answer and finish == "stop" else "")
                    if stream and answer:
                        self.event({"choices": [{"index": 0, "delta": {"content": answer}, "finish_reason": None}]})
                usage = {"completion_tokens": tokens}
                if stream:
                    self.event({"choices": [{"index": 0, "delta": {}, "finish_reason": finish}], "usage": usage})
                    self.wfile.write(b"data: [DONE]\n\n")
                    self.wfile.flush()
                    return
                body = json.dumps({"choices": [{"index": 0, "finish_reason": finish,
                                                "message": {"role": "assistant", "content": answer}}],
                                   "usage": usage}).encode()
                started = True
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError):
                # The app closed the stream (a reply that started repeating itself): stop generating.
                pass
            except Exception:
                try:
                    if not started:
                        self.send_error(500)
                    elif stream:
                        self.event({"error": {"message": "The model failed while answering"}})
                except OSError:
                    pass

        def event(self, payload):
            self.wfile.write(b"data: " + json.dumps(payload).encode() + b"\n\n")
            self.wfile.flush()

        def log_message(self, *_):
            pass

    # The OS assigns an unused port. Only this app knows the per-launch secret.
    with HTTPServer(("127.0.0.1", 0), Handler) as server:
        print(f"ARCHIVE_MODEL_PORT {server.server_port}", flush=True)
        server.timeout = 0.25
        while not parent_gone.is_set():
            server.handle_request()
    stopped.set()


if __name__ == "__main__":
    if sys.argv[1] == "download":
        download()
    elif sys.argv[1] == "stage":
        if RUNTIME == "kraken-cpu":
            download_kraken_files(local_only=False)
        elif RUNTIME == "llama-gguf":
            download_llama_gguf_files(local_only=False)
        elif RUNTIME == "onnx":
            download_onnx_files(local_only=False)
        elif RUNTIME == "tesseract":
            download_tesseract_files(local_only=False)
        elif RUNTIME == "indra-cpu":
            download_indra_files(local_only=False)
        else:
            stage_quantized_weights()
    elif sys.argv[1] == "serve":
        serve(os.environ.pop("ARCHIVE_MODEL_SECRET"))
