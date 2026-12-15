#!/usr/bin/env python3
"""KAGPAK01 offline asset compiler for the native KAG / TyranoScript v5 iOS engine.

Pipeline (see docs/ENGINE_COMPATIBILITY_SPEC.md, section 2):

  1. Non-destructive staging of ``<app-dir>/data`` plus an optional patch zip overlay
     (``resources/app/data/...`` or ``data/...`` entries).  Nothing under ``--app-dir``
     is ever modified.
  2. Text normalisation of scenario / config / dictionary files (UTF-8, CP1252, CP932)
     into BOM-less UTF-8 with LF line endings and zero U+FFFD replacement characters.
  3. Optional ``--translate-es`` dictionary pass (TyranoTranslate ``config.json``):
     KAG tokens are masked as ``__KAG_n__`` placeholders, untranslated ``en-US`` entries
     of the display-only ``text`` and ``chara`` sections are machine translated to
     ``es-419`` with an on-disk cache, and ``branch`` / ``eval`` / ``script`` are never
     touched because scenarios compare those exact strings in conditions.
  4. Lossless alpha trimming of every PNG under ``fgimage/``, ``image/`` and ``bgimage/``
     with ``(origW, origH, cropX, cropY, cropW, cropH)`` recorded in the TOC.
  5. ``.ogg`` -> ``.m4a`` (AAC 160k stereo) and ``.webm`` -> ``.mp4`` (H.264 + AAC)
     transcoding through ffmpeg when it is available on PATH.
  6. ``KAGPAK01`` container: 32-byte little-endian header, 64-byte aligned raw payloads,
     JSON table of contents at the end of the file.

Usage::

    python tools/pack_assets.py --app-dir fixtures/demo-game/resources/app \\
        --patch-zip fixtures/demo-spanish-patch.zip --translate-es --output assets.pak
"""

from __future__ import annotations

import argparse
import codecs
import concurrent.futures as futures
import datetime as _dt
import hashlib
import io
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import zlib
from dataclasses import dataclass, field
from typing import Callable, Dict, Iterable, Iterator, List, Optional, Sequence, Tuple

try:  # Pillow is listed in tools/requirements.txt; a pure zlib fallback is provided.
    from PIL import Image  # type: ignore

    HAVE_PIL = True
except Exception:  # pragma: no cover - exercised only when Pillow is missing
    Image = None  # type: ignore
    HAVE_PIL = False

# --------------------------------------------------------------------------------------
# Constants
# --------------------------------------------------------------------------------------

PAK_MAGIC = b"KAGPAK01"
PAK_VERSION = 1
HEADER_STRUCT = struct.Struct("<8sIIQQ")  # magic, version, entry count, toc offset, toc size
HEADER_SIZE = HEADER_STRUCT.size  # 32 bytes
ALIGNMENT = 64
COPY_CHUNK = 4 * 1024 * 1024

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
TRIM_FOLDERS = ("fgimage/", "image/", "bgimage/")

TEXT_EXTENSIONS = {".ks", ".tjs", ".json", ".txt", ".csv", ".js", ".css", ".html", ".htm", ".xml"}
IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp"}
AUDIO_EXTENSIONS = {".ogg", ".oga", ".m4a", ".mp3", ".wav", ".aac", ".opus", ".caf"}
VIDEO_EXTENSIONS = {".webm", ".mp4", ".ogv", ".mov", ".m4v"}
FONT_EXTENSIONS = {".ttf", ".otf", ".woff", ".woff2", ".ttc"}

AUDIO_TRANSCODE = {".ogg": ".m4a", ".oga": ".m4a", ".opus": ".m4a"}
VIDEO_TRANSCODE = {".webm": ".mp4", ".ogv": ".mp4"}

TRANSLATABLE_SECTIONS = ("text", "chara", "graphic", "hint")
PROTECTED_SECTIONS = ("branch", "eval", "script")
TARGET_LANG = "es-419"
SOURCE_LANG = "en-US"
PLACEHOLDER_FMT = "__KAG_{}__"

# 1x1 fully transparent RGBA PNG (generated once, deterministic bytes).


def _png_chunk(tag: bytes, data: bytes) -> bytes:
    return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)


def encode_png_rgba(width: int, height: int, rows: Sequence[bytes], channels: int = 4) -> bytes:
    """Encodes 8-bit rows (already unfiltered) as a PNG using filter type 0."""
    color_type = {1: 0, 2: 4, 3: 2, 4: 6}[channels]
    raw = bytearray()
    for row in rows:
        raw.append(0)
        raw.extend(row)
    ihdr = struct.pack(">IIBBBBB", width, height, 8, color_type, 0, 0, 0)
    return PNG_SIGNATURE + _png_chunk(b"IHDR", ihdr) + _png_chunk(b"IDAT", zlib.compress(bytes(raw), 9)) + _png_chunk(b"IEND", b"")


TRANSPARENT_1X1_PNG = encode_png_rgba(1, 1, [b"\x00\x00\x00\x00"])


def log(msg: str) -> None:
    print(f"[pack_assets] {msg}", file=sys.stderr, flush=True)


def warn(msg: str) -> None:
    print(f"[pack_assets] WARNING: {msg}", file=sys.stderr, flush=True)


# --------------------------------------------------------------------------------------
# Staging
# --------------------------------------------------------------------------------------

_ZIP_CACHE: Dict[str, zipfile.ZipFile] = {}
_ZIP_LOCK = threading.Lock()


def _open_zip(path: str) -> zipfile.ZipFile:
    with _ZIP_LOCK:
        zf = _ZIP_CACHE.get(path)
        if zf is None:
            zf = zipfile.ZipFile(path)
            _ZIP_CACHE[path] = zf
        return zf


@dataclass(frozen=True)
class Source:
    """Where the bytes of a staged file come from (never mutated)."""

    kind: str  # "fs" or "zip"
    path: str
    member: str = ""
    size: int = 0

    def read(self) -> bytes:
        if self.kind == "fs":
            with open(self.path, "rb") as fh:
                return fh.read()
        zf = _open_zip(self.path)
        with _ZIP_LOCK:
            return zf.read(self.member)

    def open_stream(self):
        if self.kind == "fs":
            return open(self.path, "rb")
        return io.BytesIO(self.read())

    def describe(self) -> str:
        return self.path if self.kind == "fs" else f"{self.path}!{self.member}"


@dataclass
class StagedFile:
    logical: str  # path relative to data/, original casing, forward slashes
    source: Source
    origin: str  # "app" or "patch"

    @property
    def key(self) -> str:
        return normalize_key(self.logical)

    @property
    def ext(self) -> str:
        return os.path.splitext(self.logical)[1].lower()


def normalize_key(path: str) -> str:
    """Normalises a logical asset path the same way the Swift PAKArchive does."""
    p = path.replace("\\", "/").strip()
    while p.startswith("./"):
        p = p[2:]
    p = p.lstrip("/")
    if p.lower().startswith("data/"):
        p = p[5:]
    parts: List[str] = []
    for comp in p.split("/"):
        if comp in ("", "."):
            continue
        if comp == "..":
            if parts:
                parts.pop()
            continue
        parts.append(comp)
    return "/".join(parts).lower()


def resolve_data_dir(app_dir: str) -> str:
    candidates = [os.path.join(app_dir, "data"), app_dir]
    for cand in candidates:
        if os.path.isdir(cand) and (os.path.basename(os.path.normpath(cand)).lower() == "data"):
            return cand
    raise SystemExit(f"error: could not find a 'data' directory under --app-dir {app_dir!r}")


def stage_app_dir(data_dir: str) -> Dict[str, StagedFile]:
    staged: Dict[str, StagedFile] = {}
    for root, dirs, files in os.walk(data_dir):
        dirs.sort()
        for name in sorted(files):
            if name in (".DS_Store", "Thumbs.db", "desktop.ini"):
                continue
            full = os.path.join(root, name)
            rel = os.path.relpath(full, data_dir).replace(os.sep, "/")
            sf = StagedFile(rel, Source("fs", full, size=os.path.getsize(full)), "app")
            staged[sf.key] = sf
    return staged


_PATCH_PREFIXES = ("resources/app/data/", "app/data/", "data/")


def patch_logical_path(member: str) -> Optional[str]:
    name = member.replace("\\", "/")
    while name.startswith("./"):
        name = name[2:]
    name = name.lstrip("/")
    lower = name.lower()
    if lower.startswith("__macosx/") or lower.endswith("/.ds_store") or lower == ".ds_store":
        return None
    for prefix in _PATCH_PREFIXES:
        if lower.startswith(prefix):
            return name[len(prefix):]
    # Patch archives are sometimes wrapped in a single top-level folder.
    idx = lower.find("/resources/app/data/")
    if idx >= 0:
        return name[idx + len("/resources/app/data/"):]
    idx = lower.find("/data/")
    if idx >= 0 and lower.count("/", 0, idx) == 0:
        return name[idx + len("/data/"):]
    return None


def overlay_patch_zip(staged: Dict[str, StagedFile], zip_path: str) -> List[str]:
    applied: List[str] = []
    zf = _open_zip(os.path.abspath(zip_path))
    for info in zf.infolist():
        if info.is_dir():
            continue
        logical = patch_logical_path(info.filename)
        if not logical:
            continue
        sf = StagedFile(logical, Source("zip", os.path.abspath(zip_path), info.filename, info.file_size), "patch")
        replaced = sf.key in staged
        staged[sf.key] = sf
        applied.append(("replace " if replaced else "add ") + logical)
    return applied


# --------------------------------------------------------------------------------------
# Text encoding normalisation
# --------------------------------------------------------------------------------------

_CP1252_UNDEFINED = {0x81, 0x8D, 0x8F, 0x90, 0x9D}


def _kag_latin1_fallback(err: UnicodeDecodeError):
    """Maps the five bytes undefined in CP1252 to their Latin-1 code points (lossless)."""
    chunk = err.object[err.start:err.end]
    return "".join(chr(b) for b in chunk), err.end


codecs.register_error("kag_latin1", _kag_latin1_fallback)

_SPANISH_LETTERS = set("áéíóúüñÁÉÍÓÚÜÑ¿¡")
_LATIN_LETTERS = set("àèìòùâêîôûçãõäëïöÿÀÈÌÒÙÂÊÎÔÛÇÃÕÄËÏÖœŒæÆøØåÅßªº«»°")
_CP1252_PUNCT_OK = set("‘’“”–—…€•™")
_CP1252_SUSPICIOUS = set("‚ƒ„†‡ˆ‰Š‹ŒŽ˜š›žŸ¤¦¨¯´¸¹²³¼½¾×÷þÞðÐ¬±µ¶·¥£¢§©®")


def _score_cp1252(text: str) -> int:
    score = 0
    prev_alpha = False
    for ch in text:
        o = ord(ch)
        if o < 0x80:
            prev_alpha = ch.isalpha()
            continue
        if ch in _SPANISH_LETTERS:
            score += 3 if prev_alpha or ch in "¿¡" else 2
        elif ch in _LATIN_LETTERS:
            score += 2 if prev_alpha else 1
        elif ch in _CP1252_PUNCT_OK:
            score += 1
        elif ch in _CP1252_SUSPICIOUS:
            score -= 3
        elif 0x80 <= o <= 0x9F:
            score -= 4
        else:
            score -= 1
        prev_alpha = ch.isalpha()
    return score


def _score_cp932(text: str) -> int:
    score = 0
    for ch in text:
        o = ord(ch)
        if o < 0x80:
            continue
        if 0x3040 <= o <= 0x30FF:  # hiragana / katakana
            score += 3
        elif 0x4E00 <= o <= 0x9FFF or 0x3400 <= o <= 0x4DBF:  # kanji
            score += 2
        elif 0x3000 <= o <= 0x303F or 0xFF01 <= o <= 0xFF5E:  # CJK / full-width punctuation
            score += 2
        elif 0xFF61 <= o <= 0xFF9F:  # half-width katakana: typical of mis-decoded Latin
            score -= 3
        elif 0xE000 <= o <= 0xF8FF:  # user-defined area
            score -= 4
        else:
            score -= 1
    return score


def decode_text(raw: bytes) -> Tuple[str, str]:
    """Decodes scenario/config bytes into text. Returns (text, detected_encoding)."""
    if raw.startswith(codecs.BOM_UTF8):
        try:
            return raw[3:].decode("utf-8"), "utf-8-sig"
        except UnicodeDecodeError:
            raw = raw[3:]
    if raw.startswith(codecs.BOM_UTF16_LE) or raw.startswith(codecs.BOM_UTF16_BE):
        try:
            return raw.decode("utf-16"), "utf-16"
        except UnicodeDecodeError:
            pass
    try:
        return raw.decode("utf-8"), "utf-8"
    except UnicodeDecodeError:
        pass

    candidates: List[Tuple[str, str]] = []
    for enc in ("cp1252", "cp932"):
        try:
            candidates.append((enc, raw.decode(enc)))
        except UnicodeDecodeError:
            continue
    if len(candidates) == 1:
        enc, text = candidates[0]
        return text, enc
    if len(candidates) == 2:
        (_, t1252), (_, t932) = candidates
        s1252, s932 = _score_cp1252(t1252), _score_cp932(t932)
        if s932 > s1252:
            return t932, "cp932"
        return t1252, "cp1252"
    # Neither strict decode succeeded: CP1252 with the five undefined bytes mapped losslessly.
    return raw.decode("cp1252", errors="kag_latin1"), "cp1252+latin1"


def normalize_text(text: str) -> str:
    if text.startswith("﻿"):
        text = text[1:]
    return text.replace("\r\n", "\n").replace("\r", "\n")


# --------------------------------------------------------------------------------------
# Translation (--translate-es)
# --------------------------------------------------------------------------------------

# Tokens other than tags that must survive translation verbatim.
_OTHER_TOKEN_RE = re.compile(
    r"""
      %[A-Za-z_][\w.]*(?:\|[^\s\[\]]*)?          # %macro_param (optionally %param|default)
    | &[A-Za-z_$][\w$.]*(?:\[[^\]]*\])*          # &expression binding
    | \r\n | \r | \n                               # real line breaks
    | \\r\\n | \\r | \\n                           # escaped line breaks
    """,
    re.VERBOSE,
)
PLACEHOLDER_RE = re.compile(r"_\s*_\s*K\s*A\s*G\s*_\s*(\d+)\s*_\s*_", re.IGNORECASE)
_HAS_WORD = re.compile(r"[A-Za-z]")


def has_words(masked: str) -> bool:
    """Latin letters outside the ``__KAG_n__`` placeholders (which contain letters themselves)."""
    return bool(_HAS_WORD.search(PLACEHOLDER_RE.sub("", masked)))


def _scan_tag(text: str, start: int, quotes: bool = True) -> Optional[int]:
    """End (exclusive) of the KAG tag opening at ``text[start] == '['``.

    Quoted attribute values may contain brackets (``tx='[[[Note]]]'``); brackets outside
    quotes nest (``exp="f.a[0]"``). Returns None when the tag is not closed."""
    depth = 0
    quote = ""
    for i in range(start, len(text)):
        c = text[i]
        if quote:
            if c == quote:
                quote = ""
        elif quotes and c in "'\"":
            quote = c
        elif c == "[":
            depth += 1
        elif c == "]":
            depth -= 1
            if depth == 0:
                return i + 1
    return None


def iter_kag_tokens(text: str) -> Iterator[Tuple[int, int]]:
    """(start, end) of every KAG tag, %param, &expression and line break, left to right."""
    pos = 0
    n = len(text)
    while pos < n:
        if text[pos] == "[":
            end = _scan_tag(text, pos)
            if end is None:
                end = _scan_tag(text, pos, quotes=False)  # unbalanced quote: bracket depth only
            if end is not None:
                yield pos, end
                pos = end
                continue
        m = _OTHER_TOKEN_RE.match(text, pos)
        if m and m.end() > pos:
            yield pos, m.end()
            pos = m.end()
            continue
        pos += 1


def kag_tokens(text: str) -> List[str]:
    return [text[a:b] for a, b in iter_kag_tokens(text)]


def mask_kag_tokens(text: str) -> Tuple[str, List[str]]:
    tokens: List[str] = []
    parts: List[str] = []
    pos = 0
    for a, b in iter_kag_tokens(text):
        parts.append(text[pos:a])
        tokens.append(text[a:b])
        parts.append(PLACEHOLDER_FMT.format(len(tokens) - 1))
        pos = b
    parts.append(text[pos:])
    return "".join(parts), tokens


def _edge_runs(masked: str) -> Tuple[List[int], List[int]]:
    """Placeholder indices forming the leading / trailing run (only whitespace in between)."""
    items: List[object] = []
    pos = 0
    for m in PLACEHOLDER_RE.finditer(masked):
        if m.start() > pos:
            items.append(masked[pos:m.start()])
        items.append(int(m.group(1)))
        pos = m.end()
    if pos < len(masked):
        items.append(masked[pos:])
    leading: List[int] = []
    for item in items:
        if isinstance(item, int):
            leading.append(item)
        elif str(item).strip():
            break
    trailing: List[int] = []
    for item in reversed(items):
        if isinstance(item, int):
            trailing.insert(0, item)
        elif str(item).strip():
            break
    return leading, trailing


def unmask_kag_tokens(translated: str, tokens: List[str], masked_source: str) -> Optional[str]:
    """Restores placeholders. Returns None when 1:1 token integrity is violated."""
    found = [int(m.group(1)) for m in PLACEHOLDER_RE.finditer(translated)]
    if sorted(found) != list(range(len(tokens))):
        return None
    # Click waits / page breaks at the end (or start) of a unit must stay where they were.
    src_lead, src_trail = _edge_runs(masked_source)
    dst_lead, dst_trail = _edge_runs(translated)
    if src_trail and dst_trail[-len(src_trail):] != src_trail:
        return None
    if src_lead and dst_lead[: len(src_lead)] != src_lead:
        return None
    if "[" in PLACEHOLDER_RE.sub("", translated) or "]" in PLACEHOLDER_RE.sub("", translated):
        return None  # the translator introduced stray brackets that would break KAG parsing
    return PLACEHOLDER_RE.sub(lambda m: tokens[int(m.group(1))], translated)


# Human-readable text inside tags: macro attributes such as [tx_img tx1='Name:'],
# [tx_list tx='...'], [ptext text='...'] or [button hint='...'].
TRANSLATABLE_ATTRIBUTES = frozenset({"tx1", "tx2", "tx", "text", "hint"})

_TAG_NAME_RE = re.compile(r"\[\s*[^\s\[\]=]+")
_ATTR_RE = re.compile(r"""([A-Za-z_][\w\-]*)\s*=\s*(?:'([^']*)'|"([^"]*)"|([^\s\]'"]+))""")
_JS_STRING_RE = re.compile(r"""^&?(['"])((?:(?!\1)[^\\])*)\1$""")
_JS_PATH_RE = re.compile(r"^[A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*|\[[^\]]*\])+$")
_NUMBER_RE = re.compile(r"^[-+]?(?:\d+\.?\d*|\.\d+)(?:%|px)?$")
_COLOR_RE = re.compile(r"^(?:0x|#)[0-9A-Fa-f]{3,8}$")
_ASSET_RE = re.compile(r"\.(?:png|jpe?g|gif|webp|bmp|ogg|m4a|mp3|wav|opus|mp4|webm|ogv|ks|js|json|css|html?|txt|ttf|otf|woff2?)$",
                       re.IGNORECASE)
_PATH_RE = re.compile(r"^[\w.\-]+(?:/[\w.\-]+)+/?$")
_KEYWORDS = frozenset({"true", "false", "none", "null", "undefined", "default", "auto"})
# Inside literals: bracket runs, Japanese quotes / bullets and line breaks stay verbatim.
_LITERAL_TOKEN_RE = re.compile(
    r"\[+|\]+|[「」『』【】・]|%[A-Za-z_][\w.]*|&[A-Za-z_$][\w$.]*|<br\s*/?>|\r\n|\r|\n|\\r\\n|\\r|\\n")


def tag_attribute_spans(tag: str) -> List[Tuple[str, int, int, str]]:
    """``(name, value_start, value_end, quote)`` of every ``key=value`` attribute of a tag."""
    m = _TAG_NAME_RE.match(tag)
    if not m or not tag.endswith("]"):
        return []
    out: List[Tuple[str, int, int, str]] = []
    pos = m.end()
    end = len(tag) - 1
    while pos < end:
        if tag[pos].isspace():
            pos += 1
            continue
        a = _ATTR_RE.match(tag, pos, end)
        if a:
            for group, quote in ((2, "'"), (3, '"'), (4, "")):
                if a.group(group) is not None:
                    out.append((a.group(1), a.start(group), a.end(group), quote))
                    break
            pos = a.end()
            continue
        nxt = pos
        while nxt < end and not tag[nxt].isspace():
            nxt += 1
        pos = max(nxt, pos + 1)
    return out


def is_human_text(value: str) -> bool:
    """False for dynamic or technical values: numbers, colours, JS paths, files, keywords."""
    t = value.strip()
    if not _HAS_WORD.search(t) or t.lower() in _KEYWORDS:
        return False
    if _NUMBER_RE.match(t) or _COLOR_RE.match(t) or _JS_PATH_RE.match(t):
        return False
    if _ASSET_RE.search(t) or _PATH_RE.match(t) or re.fullmatch(r"\*\w+", t):
        return False
    return True


def translatable_span(value: str) -> Optional[Tuple[int, int, str]]:
    """``(start, end, js_quote)`` of the human text inside an attribute value.

    Plain text translates whole; a single JavaScript string literal (``&'Trust '`` or
    ``'Text'``) translates only its body. ``%param``, other ``&expressions`` and anything
    technical are left alone (None)."""
    if not value.strip():
        return None
    m = _JS_STRING_RE.match(value)
    if m:
        if not is_human_text(m.group(2)):
            return None
        return m.start(2), m.end(2), m.group(1)
    if value.startswith(("&", "%")) or not is_human_text(value):
        return None
    return 0, len(value), ""


def mask_literal(text: str) -> Tuple[str, List[str]]:
    tokens: List[str] = []

    def repl(m: re.Match) -> str:
        tokens.append(m.group(0))
        return PLACEHOLDER_FMT.format(len(tokens) - 1)

    return _LITERAL_TOKEN_RE.sub(repl, text), tokens


def split_literal_edges(text: str) -> Tuple[str, str, str]:
    """``(prefix, core, suffix)``: protected tokens and spaces at either end of a literal
    (``[[[``, ``「``, ``・``...) are kept out of the translation request entirely."""
    edge = r"(?:\s|" + _LITERAL_TOKEN_RE.pattern + r")*"
    lead = re.match(edge, text)
    start = lead.end() if lead else 0
    end = len(text)
    while end > start:
        m = re.search(r"(?:\s|" + _LITERAL_TOKEN_RE.pattern + r")$", text[start:end])
        if not m or m.start() == m.end():
            break
        end = start + m.start()
    return text[:start], text[start:end], text[end:]


def fit_quotes(text: str, attr_quote: str, js_quote: str) -> Optional[str]:
    """Makes a translation safe inside its quotes (typographic quotes replace delimiters)."""
    for q in {attr_quote, js_quote}:
        if q:
            text = text.replace(q, "’" if q == "'" else "”")
    if js_quote:
        text = text.replace("\\", "/")
    if not attr_quote and re.search(r"[\s\[\]'\"]", text):
        return None  # an unquoted value cannot hold spaces or quotes
    return text


def tag_skeleton(tag: str) -> str:
    """The tag with every translatable literal blanked: equal skeletons mean the KAG syntax,
    attribute names, quoting and dynamic values were preserved by the translation."""
    pieces: List[str] = []
    pos = 0
    for name, vs, ve, _quote in tag_attribute_spans(tag):
        if name.lower() not in TRANSLATABLE_ATTRIBUTES:
            continue
        span = translatable_span(tag[vs:ve])
        if span is None:
            continue
        pieces.append(tag[pos:vs + span[0]])
        pieces.append("…")
        pos = vs + span[1]
    pieces.append(tag[pos:])
    return "".join(pieces)


_LATAM_LEXICON = {
    "ordenador": "computadora",
    "ordenadores": "computadoras",
    "móvil": "celular",
    "móviles": "celulares",
    "coche": "auto",
    "coches": "autos",
    "zumo": "jugo",
    "zumos": "jugos",
    "patata": "papa",
    "patatas": "papas",
    "gafas": "lentes",
    "aparcar": "estacionar",
    "aparcamiento": "estacionamiento",
    "melocotón": "durazno",
    "melocotones": "duraznos",
    "vosotros": "ustedes",
    "vosotras": "ustedes",
    "billete": "boleto",
    "billetes": "boletos",
    "cacahuete": "maní",
    "cacahuetes": "maníes",
}
_LATAM_RE = re.compile(r"\b(" + "|".join(sorted(map(re.escape, _LATAM_LEXICON), key=len, reverse=True)) + r")\b", re.IGNORECASE)


def to_latam_spanish(text: str) -> str:
    def repl(m: re.Match) -> str:
        word = m.group(0)
        target = _LATAM_LEXICON[word.lower()]
        if word.isupper():
            return target.upper()
        if word[0].isupper():
            return target[0].upper() + target[1:]
        return target

    return _LATAM_RE.sub(repl, text)


class TranslationCache:
    VERSION = 2

    def __init__(self, path: Optional[str]):
        self.path = path
        self.lock = threading.Lock()
        self.entries: Dict[str, str] = {}
        self.dirty = False
        self.invalidated = 0
        if path and os.path.isfile(path):
            try:
                with open(path, "r", encoding="utf-8") as fh:
                    data = json.load(fh)
                if isinstance(data, dict) and isinstance(data.get("entries"), dict):
                    self.entries = {str(k): str(v) for k, v in data["entries"].items()}
                    if int(data.get("version") or 1) < self.VERSION:
                        self._drop_untranslated()
            except (OSError, ValueError) as exc:
                warn(f"ignoring unreadable translation cache {path}: {exc}")

    def _drop_untranslated(self) -> None:
        """Caches written before tag attributes were translated may hold values identical to
        their English source (whole [tx_img] / [tx_list] / [btn/] units were masked as one
        opaque token). Those are dropped once so they are requested again; every real
        translation is kept."""
        prefix = self.key("")
        for key in list(self.entries):
            if not key.startswith(prefix):
                continue
            source = key[len(prefix):]
            if _HAS_WORD.search(source) and " ".join(self.entries[key].split()) == " ".join(source.split()):
                del self.entries[key]
                self.invalidated += 1
        self.dirty = True

    @staticmethod
    def key(text: str) -> str:
        return f"en>{TARGET_LANG}|{text}"

    def get(self, text: str) -> Optional[str]:
        with self.lock:
            return self.entries.get(self.key(text))

    def put(self, text: str, value: str) -> None:
        with self.lock:
            self.entries[self.key(text)] = value
            self.dirty = True

    def flush(self) -> None:
        if not self.path:
            return
        with self.lock:
            if not self.dirty:
                return
            payload = {"version": self.VERSION, "target": TARGET_LANG, "entries": self.entries}
            directory = os.path.dirname(os.path.abspath(self.path))
            os.makedirs(directory, exist_ok=True)
            fd, tmp = tempfile.mkstemp(prefix=".translation_cache.", dir=directory)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(payload, fh, ensure_ascii=False, indent=1, sort_keys=True)
            os.replace(tmp, self.path)
            self.dirty = False


BatchTranslator = Callable[[List[str]], List[Optional[str]]]

_NETWORK_ERROR_NAMES = {"TooManyRequests", "RequestError", "ServerException", "ConnectionError", "Timeout",
                        "ReadTimeout", "ConnectTimeout", "ProxyError", "SSLError"}


def is_network_error(exc: BaseException) -> bool:
    if isinstance(exc, (OSError, TimeoutError)):
        return True
    return type(exc).__name__ in _NETWORK_ERROR_NAMES


_CLIENTS5_GATE = threading.Lock()
_CLIENTS5_LAST_TS = 0.0


def _clients5_translate_batch(texts: List[str], timeout: float = 20.0) -> List[Optional[str]]:
    global _CLIENTS5_LAST_TS
    if not texts:
        return []
    payload = urllib.parse.urlencode([("q", t) for t in texts]).encode("utf-8")
    for attempt in range(4):
        with _CLIENTS5_GATE:
            wait = 0.22 - (time.monotonic() - _CLIENTS5_LAST_TS)
            if wait > 0:
                time.sleep(wait)
            _CLIENTS5_LAST_TS = time.monotonic()
        req = urllib.request.Request(
            "https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=en&tl=es",
            data=payload,
            headers={"User-Agent": "Mozilla/5.0", "Content-Type": "application/x-www-form-urlencoded;charset=UTF-8"},
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                data = json.loads(resp.read().decode("utf-8"))
            break
        except urllib.error.HTTPError as exc:
            if exc.code == 429 and attempt < 3:
                time.sleep(2.5 * (attempt + 1))
                continue
            raise
    if isinstance(data, list) and len(data) == len(texts):
        out: List[Optional[str]] = []
        for item in data:
            if isinstance(item, str):
                out.append(item)
            elif isinstance(item, list) and item and isinstance(item[0], str):
                out.append(item[0])
            else:
                out.append(None)
        return out
    raise RuntimeError("unexpected clients5 response shape")


def _gtx_translate_one(text: str, timeout: float = 15.0) -> str:
    query = urllib.parse.urlencode({"client": "gtx", "sl": "en", "tl": "es", "dt": "t", "q": text})
    req = urllib.request.Request(
        "https://translate.googleapis.com/translate_a/single?" + query,
        headers={"User-Agent": "kag-pack-assets/1.0"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = json.loads(resp.read().decode("utf-8"))
    return "".join(seg[0] for seg in data[0] if seg and seg[0])


def make_backend(name: str) -> Optional[BatchTranslator]:
    """Returns a batch translator callable or None when translation is impossible."""
    if name == "offline":
        return None
    if name == "clients5":
        return _clients5_translate_batch
    if name == "auto":
        def auto_batch(texts: List[str]) -> List[Optional[str]]:
            try:
                return _clients5_translate_batch(texts)
            except Exception:
                return [_gtx_translate_one(t) for t in texts]
        return auto_batch
    if name == "deep-translator":
        try:
            from deep_translator import GoogleTranslator  # type: ignore

            def deep_batch(texts: List[str]) -> List[Optional[str]]:
                translator = GoogleTranslator(source="en", target="es")
                out = translator.translate_batch(texts)
                return [o if isinstance(o, str) else None for o in out]

            return deep_batch
        except Exception as exc:  # ImportError or deep-translator init issues
            warn(f"deep-translator unavailable ({exc}); falling back to the GTX endpoint")

    def gtx_batch(texts: List[str]) -> List[Optional[str]]:
        return [_gtx_translate_one(t) for t in texts]

    return gtx_batch


class Translator:
    """Batch, concurrent, cached en-US -> es-419 translation with placeholder validation."""

    def __init__(self, backend: Optional[BatchTranslator], cache: TranslationCache, jobs: int = 4,
                 batch_size: int = 25, retries: int = 3):
        self.backend = backend
        self.cache = cache
        self.jobs = max(1, jobs)
        self.batch_size = max(1, batch_size)
        self.retries = max(1, retries)
        self.offline = backend is None
        self.stats = {"cached": 0, "translated": 0, "segment_fallback": 0, "failed": 0}
        self._offline_lock = threading.Lock()

    # -- raw API access with retry + cache ---------------------------------------------

    def _call_backend(self, texts: List[str]) -> List[Optional[str]]:
        if self.offline or self.backend is None:
            return [None] * len(texts)
        delay = 1.0
        last_exc: Optional[BaseException] = None
        for attempt in range(self.retries):
            if self.offline:
                return [None] * len(texts)
            try:
                result = self.backend(list(texts))
                if len(result) != len(texts):
                    raise RuntimeError("translator returned a different number of strings")
                return list(result)
            except Exception as exc:  # network errors, HTTP 429, length limits, parse errors
                last_exc = exc
                if attempt < self.retries - 1:
                    time.sleep(delay)
                    delay *= 2
        if last_exc is not None and is_network_error(last_exc):
            with self._offline_lock:
                if not self.offline:
                    warn(f"translation backend unreachable ({last_exc}); untranslated entries fall back to en-US")
                self.offline = True
            return [None] * len(texts)
        if len(texts) > 1:  # isolate the problematic string(s) instead of failing the whole batch
            return [self._call_backend([t])[0] for t in texts]
        warn(f"could not translate {texts[0][:60]!r}: {last_exc}")
        return [None]

    def translate_plain(self, texts: Sequence[str]) -> Dict[str, Optional[str]]:
        """Translates raw strings (already masked or plain segments) using the cache."""
        result: Dict[str, Optional[str]] = {}
        pending: List[str] = []
        for t in dict.fromkeys(texts):
            cached = self.cache.get(t)
            if cached is not None:
                result[t] = cached
                self.stats["cached"] += 1
            else:
                pending.append(t)
        batches = [pending[i:i + self.batch_size] for i in range(0, len(pending), self.batch_size)]
        if not batches:
            return result
        with futures.ThreadPoolExecutor(max_workers=self.jobs) as pool:
            jobs = {pool.submit(self._call_backend, batch): batch for batch in batches}
            # Each flush rewrites the entire JSON file. Checkpoint long runs and
            # save completed batches even if the user interrupts the translation.
            checkpoint = time.monotonic() + 5
            try:
                for fut in futures.as_completed(jobs):
                    batch = jobs[fut]
                    for src, dst in zip(batch, fut.result()):
                        if isinstance(dst, str) and dst.strip():
                            result[src] = dst
                            self.cache.put(src, dst)
                        else:
                            result[src] = None
                    if time.monotonic() >= checkpoint:
                        self.cache.flush()
                        checkpoint = time.monotonic() + 5
            finally:
                self.cache.flush()
        return result

    # -- KAG-aware translation ----------------------------------------------------------

    @staticmethod
    def _split_segments(text: str) -> List[Tuple[bool, str]]:
        """Splits text into (is_token, piece) items."""
        items: List[Tuple[bool, str]] = []
        pos = 0
        for a, b in iter_kag_tokens(text):
            if a > pos:
                items.append((False, text[pos:a]))
            items.append((True, text[a:b]))
            pos = b
        if pos < len(text):
            items.append((False, text[pos:]))
        return items

    def translate_tag_attributes(self, tags: Iterable[str]) -> Dict[str, str]:
        """Translates the human text in ``tx1`` / ``tx2`` / ``tx`` / ``text`` / ``hint``
        attributes. Only the literal changes: tag name, attribute order, quotes, the
        ``reduce.tagToString`` spacing and every dynamic value stay byte-identical."""
        plans: Dict[str, List[Tuple[int, int, str, str, List[str], str, str]]] = {}  # tag -> literal edits
        literals: List[str] = []
        for tag in dict.fromkeys(tags):
            edits = []
            for name, vs, ve, quote in tag_attribute_spans(tag):
                if name.lower() not in TRANSLATABLE_ATTRIBUTES:
                    continue
                span = translatable_span(tag[vs:ve])
                if span is None:
                    continue
                start, end = vs + span[0], vs + span[1]
                prefix, core, suffix = split_literal_edges(tag[start:end])
                masked, tokens = mask_literal(core)
                if not has_words(masked):
                    continue
                edits.append((start + len(prefix), end - len(suffix), core, masked, tokens, quote, span[2]))
                literals.append(masked)
            if edits:
                plans[tag] = edits
        translated = self.translate_plain(literals) if literals else {}
        out: Dict[str, str] = {}
        for tag, edits in plans.items():
            new = tag
            for start, end, core, masked, tokens, quote, js_quote in sorted(edits, key=lambda e: -e[0]):
                dst = translated.get(masked)
                if dst is None:
                    continue
                restored = unmask_kag_tokens(to_latam_spanish(dst.strip()), tokens, masked)
                restored = fit_quotes(restored, quote, js_quote) if restored is not None else None
                if restored is None or not restored.strip():
                    continue
                new = new[:start] + restored + new[end:]
            if new != tag:
                out[tag] = new
        return out

    def translate_units(self, sources: Sequence[str]) -> Dict[str, Optional[str]]:
        masked_map: Dict[str, Tuple[str, List[str]]] = {}
        for src in dict.fromkeys(sources):
            masked_map[src] = mask_kag_tokens(src)
        translated = self.translate_plain([m for m, _ in masked_map.values() if has_words(m)])
        # Tags keep their syntax; only human text in their attributes is translated.
        tag_tr = self.translate_tag_attributes(
            tok for _, tokens in masked_map.values() for tok in tokens if tok.startswith("["))

        def translated_tokens(tokens: List[str]) -> List[str]:
            return [tag_tr.get(tok, tok) for tok in tokens]

        out: Dict[str, Optional[str]] = {}
        fallback: List[str] = []
        for src, (masked, tokens) in masked_map.items():
            new_tokens = translated_tokens(tokens)
            if not has_words(masked):
                # Only tags / punctuation outside the tags: the attribute literals carry the text.
                out[src] = PLACEHOLDER_RE.sub(lambda m: new_tokens[int(m.group(1))], masked)
                continue
            dst = translated.get(masked)
            if dst is None:
                out[src] = None
                continue
            # LatAm lexicon runs on the masked text so KAG tokens (asset names...) stay intact.
            restored = unmask_kag_tokens(to_latam_spanish(dst), new_tokens, masked)
            if restored is None:
                fallback.append(src)
            else:
                out[src] = restored

        if fallback:
            # Segment mode: translate only the text between tokens -> guaranteed 1:1 tokens.
            seg_texts: List[str] = []
            for src in fallback:
                for is_tok, piece in self._split_segments(src):
                    if not is_tok and _HAS_WORD.search(piece):
                        seg_texts.append(piece.strip())
            seg_tr = self.translate_plain(seg_texts)
            for src in fallback:
                pieces: List[str] = []
                ok = True
                for is_tok, piece in self._split_segments(src):
                    if is_tok:
                        pieces.append(tag_tr.get(piece, piece))
                        continue
                    if not _HAS_WORD.search(piece):
                        pieces.append(piece)
                        continue
                    core = piece.strip()
                    dst = seg_tr.get(core)
                    if dst is None:
                        ok = False
                        break
                    lead = piece[: len(piece) - len(piece.lstrip())]
                    trail = piece[len(piece.rstrip()):]
                    clean = to_latam_spanish(dst.strip()).replace("[", "(").replace("]", ")")
                    pieces.append(lead + clean + trail)
                if ok:
                    out[src] = "".join(pieces)
                    self.stats["segment_fallback"] += 1
                else:
                    out[src] = None
        for src, dst in out.items():
            if dst is None:
                self.stats["failed"] += 1
            elif dst != src:
                self.stats["translated"] += 1
        return out


def apply_translation(texts: Dict[str, str], translator: Translator) -> Dict[str, object]:
    """Runs the dictionary translation pass on the decoded text map (mutates ``texts``)."""
    report: Dict[str, object] = {"enabled": True}
    cfg_key = "others/translate/assets/config.json"
    if cfg_key not in texts:
        warn("--translate-es: data/others/translate/assets/config.json not found; skipping")
        report["enabled"] = False
        return report
    try:
        config = json.loads(texts[cfg_key])
    except ValueError as exc:
        warn(f"--translate-es: invalid translate config.json ({exc}); skipping")
        report["enabled"] = False
        return report
    tcfg = config.setdefault("translate", {})
    dict_file = str(tcfg.get("file") or "").strip()
    if not dict_file:
        warn("--translate-es: translate.file is empty; skipping")
        report["enabled"] = False
        return report
    dict_key = normalize_key("others/translate/assets/" + dict_file)
    if dict_key not in texts:
        warn(f"--translate-es: dictionary {dict_file!r} not found in the staged data; skipping")
        report["enabled"] = False
        return report
    dictionary = json.loads(texts[dict_key])

    pending: Dict[str, List[dict]] = {}
    for section in TRANSLATABLE_SECTIONS:
        for entry in dictionary.get(section) or []:
            if not isinstance(entry, dict):
                continue
            en = entry.get(SOURCE_LANG)
            if not isinstance(en, str) or not en.strip():
                continue
            existing = entry.get(TARGET_LANG)
            # An es-419 identical to en-US is the old masked-tag fallback, not a translation.
            if isinstance(existing, str) and existing.strip() and existing != en:
                continue
            pending.setdefault(en, []).append(entry)

    protected_before = json.dumps({s: dictionary.get(s) for s in PROTECTED_SECTIONS}, sort_keys=True, ensure_ascii=False)
    results = translator.translate_units(list(pending)) if pending else {}
    applied = 0
    for en, entries in pending.items():
        dst = results.get(en)
        if dst is None:
            continue
        for entry in entries:
            entry[TARGET_LANG] = dst
            applied += 1
    protected_after = json.dumps({s: dictionary.get(s) for s in PROTECTED_SECTIONS}, sort_keys=True, ensure_ascii=False)
    if protected_before != protected_after:  # defensive: must never happen
        raise RuntimeError("internal error: protected dictionary sections were modified")

    langs = [l for l in (tcfg.get("langs") or []) if isinstance(l, str)]
    tcfg["langs"] = [TARGET_LANG, SOURCE_LANG] + [l for l in langs if l not in (TARGET_LANG, SOURCE_LANG)]
    texts[cfg_key] = json.dumps(config, ensure_ascii=False, indent=2) + "\n"
    texts[dict_key] = json.dumps(dictionary, ensure_ascii=False, indent=2) + "\n"
    report.update({
        "dictionary": dict_key,
        "pending": len(pending),
        "applied": applied,
        "offline": translator.offline,
        "cache_invalidated": translator.cache.invalidated,
        **translator.stats,
    })
    return report


# --------------------------------------------------------------------------------------
# PNG alpha trimming (lossless)
# --------------------------------------------------------------------------------------


@dataclass
class ImageInfo:
    orig_w: int
    orig_h: int
    crop_x: int
    crop_y: int
    crop_w: int
    crop_h: int
    trimmed: bool


def png_header(data: bytes) -> Optional[Tuple[int, int, int, int, int]]:
    if len(data) < 33 or not data.startswith(PNG_SIGNATURE) or data[12:16] != b"IHDR":
        return None
    w, h, depth, ctype, _comp, _filt, interlace = struct.unpack(">IIBBBBB", data[16:29])
    return w, h, depth, ctype, interlace


def image_dimensions(data: bytes) -> Optional[Tuple[int, int]]:
    hdr = png_header(data)
    if hdr:
        return hdr[0], hdr[1]
    if data[:2] == b"\xff\xd8":  # JPEG: scan for SOFn marker
        i = 2
        while i + 9 < len(data):
            if data[i] != 0xFF:
                i += 1
                continue
            marker = data[i + 1]
            if marker == 0xFF:  # fill byte
                i += 1
                continue
            if marker in (0xD8, 0x01) or 0xD0 <= marker <= 0xD7:
                i += 2
                continue
            seg_len = struct.unpack(">H", data[i + 2:i + 4])[0]
            if marker in (0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD, 0xCE, 0xCF):
                h, w = struct.unpack(">HH", data[i + 5:i + 9])
                return w, h
            i += 2 + seg_len
        return None
    if data[:6] in (b"GIF87a", b"GIF89a"):
        w, h = struct.unpack("<HH", data[6:10])
        return w, h
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP" and HAVE_PIL:
        try:
            with Image.open(io.BytesIO(data)) as im:
                return im.size
        except Exception:
            return None
    if data[:2] == b"BM" and len(data) >= 26:
        w, h = struct.unpack("<ii", data[18:26])
        return w, abs(h)
    return None


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def _decode_png_zlib(data: bytes):
    """Minimal pure-zlib PNG decoder for 8-bit, non-interlaced images (Pillow fallback).

    Returns (width, height, channels, rows) with RGBA/LA/RGB/L rows or None if unsupported.
    """
    hdr = png_header(data)
    if not hdr:
        return None
    w, h, depth, ctype, interlace = hdr
    if depth != 8 or interlace != 0 or ctype not in (0, 2, 3, 4, 6):
        return None
    pos = 8
    idat = bytearray()
    palette = b""
    trns = b""
    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        tag = data[pos + 4:pos + 8]
        body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if tag == b"IDAT":
            idat.extend(body)
        elif tag == b"PLTE":
            palette = body
        elif tag == b"tRNS":
            trns = body
        elif tag == b"IEND":
            break
    raw = zlib.decompress(bytes(idat))
    bpp = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[ctype]
    stride = w * bpp
    rows: List[bytearray] = []
    prev = bytearray(stride)
    off = 0
    for _ in range(h):
        ftype = raw[off]
        line = bytearray(raw[off + 1:off + 1 + stride])
        off += 1 + stride
        if ftype == 1:
            for i in range(bpp, stride):
                line[i] = (line[i] + line[i - bpp]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                line[i] = (line[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = line[i - bpp] if i >= bpp else 0
                line[i] = (line[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                left = line[i - bpp] if i >= bpp else 0
                upleft = prev[i - bpp] if i >= bpp else 0
                line[i] = (line[i] + _paeth(left, prev[i], upleft)) & 0xFF
        rows.append(line)
        prev = line
    if ctype == 3:  # expand palette to RGBA
        out_rows = []
        for line in rows:
            o = bytearray()
            for idx in line:
                o.extend(palette[idx * 3:idx * 3 + 3])
                o.append(trns[idx] if idx < len(trns) else 255)
            out_rows.append(o)
        return w, h, 4, out_rows
    if ctype in (0, 2) and trns:  # colour-key transparency -> add alpha
        key = trns
        out_rows = []
        for line in rows:
            o = bytearray()
            for i in range(0, len(line), bpp):
                px = bytes(line[i:i + bpp])
                if ctype == 0:
                    a = 0 if struct.pack(">H", px[0])[1:] == key[1:2] else 255
                else:
                    a = 0 if px == bytes([key[1], key[3], key[5]]) else 255
                o.extend(px)
                o.append(a)
            out_rows.append(o)
        return w, h, bpp + 1, out_rows
    return w, h, bpp, rows


def _alpha_bbox_rows(w: int, h: int, channels: int, rows) -> Optional[Tuple[int, int, int, int]]:
    if channels not in (2, 4):
        return (0, 0, w, h)
    x0, y0, x1, y1 = w, h, -1, -1
    for y, line in enumerate(rows):
        alpha = line[channels - 1::channels]
        if not any(alpha):
            continue
        first = next(i for i, a in enumerate(alpha) if a)
        last = len(alpha) - 1 - next(i for i, a in enumerate(reversed(alpha)) if a)
        x0, x1 = min(x0, first), max(x1, last)
        y0 = min(y0, y)
        y1 = y
    if x1 < 0:
        return None
    return x0, y0, x1 + 1, y1 + 1


def trim_png(data: bytes) -> Tuple[bytes, ImageInfo]:
    """Losslessly crops a PNG to its non-zero alpha bounding box."""
    hdr = png_header(data)
    if not hdr:
        raise ValueError("not a PNG")
    w, h, depth, ctype, interlace = hdr
    full = ImageInfo(w, h, 0, 0, w, h, False)
    if depth == 16:
        return data, full  # Pillow cannot round-trip 16-bit RGBA losslessly; keep original.

    if HAVE_PIL:
        with Image.open(io.BytesIO(data)) as im:
            has_alpha = im.mode in ("RGBA", "LA", "PA") or "transparency" in im.info
            if not has_alpha:
                return data, full
            icc = im.info.get("icc_profile")
            # Pillow's getbbox uses only alpha for RGBA and LA. Avoid copying
            # the full canvas and allocating a second image for its alpha band.
            work = im if im.mode in ("RGBA", "LA") else im.convert("RGBA")
            bbox = work.getbbox()
            if bbox is None:
                return TRANSPARENT_1X1_PNG, ImageInfo(w, h, 0, 0, 1, 1, True)
            if bbox == (0, 0, w, h):
                return data, full
            cropped = work.crop(bbox)
            out = io.BytesIO()
            kwargs = {"format": "PNG", "compress_level": 6}
            if icc:
                kwargs["icc_profile"] = icc
            cropped.save(out, **kwargs)
            x0, y0, x1, y1 = bbox
            return out.getvalue(), ImageInfo(w, h, x0, y0, x1 - x0, y1 - y0, True)

    decoded = _decode_png_zlib(data)
    if decoded is None:
        return data, full
    dw, dh, channels, rows = decoded
    if channels not in (2, 4):
        return data, full
    bbox = _alpha_bbox_rows(dw, dh, channels, rows)
    if bbox is None:
        return TRANSPARENT_1X1_PNG, ImageInfo(w, h, 0, 0, 1, 1, True)
    if bbox == (0, 0, dw, dh):
        return data, full
    x0, y0, x1, y1 = bbox
    crop_rows = [bytes(r[x0 * channels:x1 * channels]) for r in rows[y0:y1]]
    return encode_png_rgba(x1 - x0, y1 - y0, crop_rows, channels), ImageInfo(w, h, x0, y0, x1 - x0, y1 - y0, True)


def _image_worker(task: Tuple[str, bytes, bool]):
    """Returns (key, payload, info-dict, error)."""
    key, data, do_trim = task
    try:
        if do_trim:
            payload, info = trim_png(data)
            return key, payload, info.__dict__, None
        dims = image_dimensions(data)
        if dims:
            w, h = dims
            return key, data, ImageInfo(w, h, 0, 0, w, h, False).__dict__, None
        return key, data, None, None
    except Exception as exc:  # corrupt image: keep the original bytes untouched
        return key, data, None, f"{type(exc).__name__}: {exc}"


# --------------------------------------------------------------------------------------
# Media transcoding
# --------------------------------------------------------------------------------------


def find_ffmpeg() -> Optional[str]:
    override = os.environ.get("KAG_FFMPEG")
    if override:
        return override if os.path.isfile(override) or shutil.which(override) else None
    found = shutil.which("ffmpeg")
    if found:
        return found
    try:
        import imageio_ffmpeg  # type: ignore

        exe = imageio_ffmpeg.get_ffmpeg_exe()
        if exe and os.path.isfile(exe):
            return exe
    except Exception:
        pass
    return None


def transcode(ffmpeg: str, source: Source, src_ext: str, dst_ext: str, workdir: str, key: str) -> Tuple[Optional[str], Optional[str]]:
    safe = hashlib.sha1(key.encode("utf-8")).hexdigest()
    in_path = os.path.join(workdir, safe + "_in" + src_ext)
    out_path = os.path.join(workdir, safe + dst_ext)
    if source.kind == "fs":
        in_path = source.path
    else:
        with open(in_path, "wb") as fh:
            fh.write(source.read())
    if dst_ext == ".m4a":
        cmd = [ffmpeg, "-nostdin", "-y", "-v", "error", "-i", in_path, "-vn", "-map_metadata", "-1",
               "-c:a", "aac", "-b:a", "160k", "-ac", "2", "-movflags", "+faststart", out_path]
    else:
        cmd = [ffmpeg, "-nostdin", "-y", "-v", "error", "-i", in_path, "-map_metadata", "-1",
               "-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p",
               "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
               "-c:a", "aac", "-b:a", "160k", "-ac", "2", "-movflags", "+faststart", out_path]
    try:
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=3600)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, str(exc)
    finally:
        if source.kind != "fs" and os.path.exists(in_path):
            os.remove(in_path)
    if proc.returncode != 0 or not os.path.isfile(out_path) or os.path.getsize(out_path) == 0:
        return None, proc.stderr.decode("utf-8", "replace").strip()[-400:]
    return out_path, None


# --------------------------------------------------------------------------------------
# Classification helpers
# --------------------------------------------------------------------------------------


def classify(logical: str) -> str:
    lower = logical.lower()
    ext = os.path.splitext(lower)[1]
    if ext == ".ks":
        return "scenario"
    if ext == ".tjs":
        return "config"
    if ext == ".json":
        return "json"
    if ext in IMAGE_EXTENSIONS:
        return "image"
    if ext in AUDIO_EXTENSIONS:
        return "audio"
    if ext in VIDEO_EXTENSIONS:
        return "video"
    if ext in FONT_EXTENSIONS:
        return "font"
    if ext == ".js":
        return "script"
    if ext in TEXT_EXTENSIONS:
        return "text"
    return "binary"


def should_trim(key: str) -> bool:
    return key.startswith(TRIM_FOLDERS)


# --------------------------------------------------------------------------------------
# PAK writer
# --------------------------------------------------------------------------------------


class PakWriter:
    def __init__(self, path: str):
        self.path = path
        self.tmp_path = path + ".partial"
        self.fh = open(self.tmp_path, "wb")
        self.fh.write(b"\x00" * HEADER_SIZE)
        self._pad()
        self.entries: Dict[str, dict] = {}
        self.by_hash: Dict[str, Tuple[int, int]] = {}
        self.payload_bytes = 0
        self.deduplicated = 0

    def _pad(self) -> None:
        pos = self.fh.tell()
        rem = pos % ALIGNMENT
        if rem:
            self.fh.write(b"\x00" * (ALIGNMENT - rem))

    def add_bytes(self, key: str, data: bytes, meta: dict) -> dict:
        digest = hashlib.sha256(data).hexdigest()
        if digest in self.by_hash:
            offset, length = self.by_hash[digest]
            self.deduplicated += 1
        else:
            self._pad()
            offset = self.fh.tell()
            self.fh.write(data)
            length = len(data)
            self.by_hash[digest] = (offset, length)
            self.payload_bytes += length
        entry = {"offset": offset, "length": length, **meta}
        self.entries[key] = entry
        return entry

    def add_stream(self, key: str, stream, meta: dict) -> dict:
        self._pad()
        offset = self.fh.tell()
        hasher = hashlib.sha256()
        length = 0
        while True:
            chunk = stream.read(COPY_CHUNK)
            if not chunk:
                break
            hasher.update(chunk)
            self.fh.write(chunk)
            length += len(chunk)
        digest = hasher.hexdigest()
        if digest in self.by_hash:
            self.fh.truncate(offset)
            self.fh.seek(offset)
            offset, length = self.by_hash[digest]
            self.deduplicated += 1
        else:
            self.by_hash[digest] = (offset, length)
            self.payload_bytes += length
        entry = {"offset": offset, "length": length, **meta}
        self.entries[key] = entry
        return entry

    def alias(self, key: str, target_key: str, extra: dict) -> None:
        entry = dict(self.entries[target_key])
        entry.update(extra)
        self.entries[key] = entry

    def finish(self, meta: dict) -> Tuple[int, int]:
        self._pad()
        toc_offset = self.fh.tell()
        toc = {
            "format": "KAGPAK01",
            "version": PAK_VERSION,
            "generator": "tools/pack_assets.py",
            "createdAt": _dt.datetime.now(_dt.timezone.utc).replace(microsecond=0).isoformat(),
            "meta": meta,
            "entries": {k: self.entries[k] for k in sorted(self.entries)},
        }
        blob = json.dumps(toc, ensure_ascii=False, separators=(",", ":"), sort_keys=False).encode("utf-8")
        self.fh.write(blob)
        self.fh.seek(0)
        self.fh.write(HEADER_STRUCT.pack(PAK_MAGIC, PAK_VERSION, len(self.entries), toc_offset, len(blob)))
        self.fh.close()
        os.replace(self.tmp_path, self.path)
        return toc_offset, len(blob)

    def abort(self) -> None:
        try:
            self.fh.close()
        finally:
            if os.path.exists(self.tmp_path):
                os.remove(self.tmp_path)


# --------------------------------------------------------------------------------------
# Main build
# --------------------------------------------------------------------------------------


@dataclass
class BuildOptions:
    app_dir: str
    output: str
    patch_zip: Optional[str] = None
    translate_es: bool = False
    translation_cache: Optional[str] = ".translation_cache.json"
    translator_backend: str = "auto"
    translator: Optional[BatchTranslator] = None  # injected by tests
    jobs: int = 0
    trim: bool = True
    transcode: bool = True
    quiet: bool = False


@dataclass
class BuildReport:
    entries: int = 0
    files: int = 0
    payload_bytes: int = 0
    toc_bytes: int = 0
    patched: List[str] = field(default_factory=list)
    encodings: Dict[str, str] = field(default_factory=dict)
    trimmed: int = 0
    transparent: int = 0
    vram_before: int = 0
    vram_after: int = 0
    transcoded: int = 0
    transcode_skipped: int = 0
    warnings: List[str] = field(default_factory=list)
    translation: Dict[str, object] = field(default_factory=dict)


def build(opts: BuildOptions) -> BuildReport:
    report = BuildReport()
    say = (lambda m: None) if opts.quiet else log

    data_dir = resolve_data_dir(opts.app_dir)
    staged = stage_app_dir(data_dir)
    say(f"staged {len(staged)} files from {data_dir}")
    if opts.patch_zip:
        if not os.path.isfile(opts.patch_zip):
            raise SystemExit(f"error: --patch-zip {opts.patch_zip!r} does not exist")
        report.patched = overlay_patch_zip(staged, opts.patch_zip)
        say(f"patch overlay: {len(report.patched)} entries from {opts.patch_zip}")
        for line in report.patched:
            say(f"  {line}")

    # Stage 2: text normalisation ------------------------------------------------------
    texts: Dict[str, str] = {}
    for key, sf in staged.items():
        if sf.ext in TEXT_EXTENSIONS:
            text, enc = decode_text(sf.source.read())
            text = normalize_text(text)
            if "�" in text:
                msg = f"{sf.logical}: source text already contains U+FFFD replacement characters"
                warn(msg)
                report.warnings.append(msg)
            texts[key] = text
            report.encodings[sf.logical] = enc
            if enc not in ("utf-8", "utf-8-sig"):
                say(f"normalised {sf.logical} from {enc} to UTF-8")

    # Stage 3: dictionary translation --------------------------------------------------
    if opts.translate_es:
        cache = TranslationCache(opts.translation_cache)
        backend = opts.translator if opts.translator is not None else make_backend(opts.translator_backend)
        translator = Translator(backend, cache, jobs=4)
        report.translation = apply_translation(texts, translator)
        cache.flush()
        say(f"translation: {json.dumps(report.translation, ensure_ascii=False)}")

    os.makedirs(os.path.dirname(os.path.abspath(opts.output)) or ".", exist_ok=True)
    writer = PakWriter(opts.output)
    meta_extra: Dict[str, object] = {}
    try:
        # Text payloads ------------------------------------------------------------------
        for key in sorted(texts):
            sf = staged[key]
            payload = texts[key].encode("utf-8")
            writer.add_bytes(key, payload, {
                "kind": classify(sf.logical),
                "realPath": sf.logical,
                "encoding": report.encodings.get(sf.logical, "utf-8"),
            })

        # Media payloads (transcoded through ffmpeg when available) ---------------------
        ffmpeg = find_ffmpeg() if opts.transcode else None
        media_jobs: List[Tuple[str, StagedFile, str]] = []
        for key, sf in staged.items():
            ext = sf.ext
            dst_ext = AUDIO_TRANSCODE.get(ext) or VIDEO_TRANSCODE.get(ext)
            if dst_ext:
                native_key = key[: -len(ext)] + dst_ext
                if native_key in staged:
                    continue  # the game already ships the hardware-friendly format
                media_jobs.append((key, sf, dst_ext))
        if media_jobs and not ffmpeg:
            msg = (f"ffmpeg not found: {len(media_jobs)} .ogg/.webm files stored untranscoded "
                   "(install ffmpeg for AAC/H.264 output)")
            warn(msg)
            report.warnings.append(msg)
        media_done: Dict[str, Tuple[Optional[str], Optional[str]]] = {}
        workdir = tempfile.mkdtemp(prefix="kagpak_media_")
        try:
            if ffmpeg and media_jobs:
                with futures.ThreadPoolExecutor(max_workers=max(1, min(4, os.cpu_count() or 2))) as pool:
                    fut_map = {pool.submit(transcode, ffmpeg, sf.source, sf.ext, dst, workdir, key): key
                               for key, sf, dst in media_jobs}
                    for fut in futures.as_completed(fut_map):
                        media_done[fut_map[fut]] = fut.result()

            transcoded_keys = set()
            for key, sf, dst_ext in sorted(media_jobs, key=lambda t: t[0]):
                out_path, err = media_done.get(key, (None, None))
                if out_path:
                    new_logical = sf.logical[: -len(sf.ext)] + dst_ext
                    new_key = normalize_key(new_logical)
                    with open(out_path, "rb") as fh:
                        writer.add_stream(new_key, fh, {
                            "kind": classify(new_logical),
                            "realPath": new_logical,
                            "sourcePath": sf.logical,
                            "codec": "aac" if dst_ext == ".m4a" else "h264",
                        })
                    writer.alias(key, new_key, {"alias": True})
                    transcoded_keys.add(key)
                    report.transcoded += 1
                    os.remove(out_path)
                else:
                    if err:
                        msg = f"ffmpeg failed for {sf.logical}: {err}"
                        warn(msg)
                        report.warnings.append(msg)
                    report.transcode_skipped += 1
        finally:
            shutil.rmtree(workdir, ignore_errors=True)

        # Native-format aliases: foo.ogg -> foo.m4a when the game already ships both, so the
        # Ogg payload is never stored and script references resolve to the AAC/H.264 file.
        native_alias: Dict[str, str] = {}
        for key, sf in staged.items():
            ext = sf.ext
            dst_ext = AUDIO_TRANSCODE.get(ext) or VIDEO_TRANSCODE.get(ext)
            if dst_ext and (key[: -len(ext)] + dst_ext) in staged:
                native_alias[key] = key[: -len(ext)] + dst_ext

        # Images --------------------------------------------------------------------------
        image_keys = sorted(k for k, sf in staged.items() if classify(sf.logical) == "image" and k not in writer.entries)
        jobs = opts.jobs if opts.jobs > 0 else max(1, min(8, (os.cpu_count() or 2)))
        duplicates: Dict[str, str] = {}
        image_errors: Dict[str, str] = {}
        transparent = set()

        def unique_images() -> Iterator[Tuple[str, bytes, bool]]:
            # Identical layers may occur under many character paths. Deduplicate
            # before decoding, retaining only hashes and keys outside the window.
            originals: Dict[bytes, str] = {}
            for key in image_keys:
                source = staged[key].source
                try:
                    data = source.read()
                except Exception as exc:
                    # Preserve the original worker's best-effort read fallback.
                    try:
                        data = source.read()
                    except Exception as retry:
                        data, exc = b"", retry
                    store_image((key, data, None, f"{type(exc).__name__}: {exc}"))
                    continue
                do_trim = opts.trim and should_trim(key) and data.startswith(PNG_SIGNATURE)
                if do_trim:
                    digest = hashlib.sha256(data).digest()
                    if digest in originals:
                        duplicates[key] = originals[digest]
                        continue
                    originals[digest] = key
                yield key, data, do_trim

        def store_image(result) -> None:
            key, payload, info, err = result
            sf = staged[key]
            meta: Dict[str, object] = {"kind": "image", "realPath": sf.logical}
            if err:
                image_errors[key] = err
            if info:
                meta.update({
                    "origW": info["orig_w"], "origH": info["orig_h"],
                    "cropX": info["crop_x"], "cropY": info["crop_y"],
                    "cropW": info["crop_w"], "cropH": info["crop_h"],
                })
                if info["trimmed"]:
                    meta["trimmed"] = True
                    if payload == TRANSPARENT_1X1_PNG:
                        transparent.add(key)
            writer.add_bytes(key, payload, meta)

        if jobs <= 1 or len(image_keys) < 16:
            for task in unique_images():
                store_image(_image_worker(task))
        else:
            # Pillow runs the expensive PNG codec in native code. Threads avoid
            # serializing image buffers. The Python decoder still needs processes.
            executor = futures.ThreadPoolExecutor if HAVE_PIL else futures.ProcessPoolExecutor
            window = jobs * 4
            with executor(max_workers=jobs) as pool:
                it = unique_images()
                pending = set()
                for task in it:
                    pending.add(pool.submit(_image_worker, task))
                    if len(pending) >= window:
                        break
                while pending:
                    done, pending = futures.wait(pending, return_when=futures.FIRST_COMPLETED)
                    for fut in done:
                        store_image(fut.result())
                    for task in it:
                        pending.add(pool.submit(_image_worker, task))
                        if len(pending) >= window:
                            break

        # Account for every logical layer, even when the payload is shared.
        for key in image_keys:
            original = duplicates.get(key, key)
            if original != key:
                writer.alias(key, original, {"realPath": staged[key].logical})
                writer.deduplicated += 1
            if original in image_errors:
                msg = f"{staged[key].logical}: image left untouched ({image_errors[original]})"
                warn(msg)
                report.warnings.append(msg)
            entry = writer.entries[key]
            if "origW" in entry:
                report.trimmed += int(entry.get("trimmed", False))
                report.transparent += int(original in transparent)
                report.vram_before += entry["origW"] * entry["origH"] * 4
                report.vram_after += entry["cropW"] * entry["cropH"] * 4

        # Everything else (fonts, untranscoded media, binaries) streamed as-is ------------
        for key in sorted(staged):
            if key in writer.entries or key in native_alias:
                continue
            sf = staged[key]
            meta = {"kind": classify(sf.logical), "realPath": sf.logical}
            with sf.source.open_stream() as stream:
                writer.add_stream(key, stream, meta)
        for key, native in sorted(native_alias.items()):
            if native in writer.entries:
                writer.alias(key, native, {"alias": True, "sourcePath": staged[key].logical})

        meta_extra = {
            "dataRoot": "data",
            "files": len(staged),
            "patched": len(report.patched),
            "trimmed": report.trimmed,
            "transcoded": report.transcoded,
            "translation": report.translation.get("enabled", False) and TARGET_LANG or None,
            "languages": [TARGET_LANG, SOURCE_LANG] if opts.translate_es else [SOURCE_LANG],
        }
        toc_offset, toc_size = writer.finish(meta_extra)
    except BaseException:
        writer.abort()
        raise

    report.entries = len(writer.entries)
    report.files = len(staged)
    report.payload_bytes = writer.payload_bytes
    report.toc_bytes = toc_size
    say(f"wrote {opts.output}: {report.entries} TOC entries, {report.files} files, "
        f"{report.payload_bytes / 1048576:.2f} MiB payload, TOC {toc_size} bytes at offset {toc_offset}, "
        f"{writer.deduplicated} deduplicated")
    if report.vram_before:
        saved = 100.0 * (1 - report.vram_after / report.vram_before)
        say(f"alpha trimming: {report.trimmed} PNGs trimmed ({report.transparent} fully transparent), "
            f"decoded texture memory {report.vram_before / 1048576:.1f} MiB -> "
            f"{report.vram_after / 1048576:.1f} MiB ({saved:.1f}% less)")
    if report.transcoded or report.transcode_skipped:
        say(f"media: {report.transcoded} transcoded, {report.transcode_skipped} stored untranscoded")
    return report


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Compile a TyranoScript game into a KAGPAK01 asset container.")
    p.add_argument("--app-dir", required=True, help="path to resources/app (the folder containing data/)")
    p.add_argument("--patch-zip", help="optional patch zip overlaid non-destructively on top of --app-dir")
    p.add_argument("--translate-es", action="store_true", help="machine-translate untranslated en-US dictionary entries to es-419")
    p.add_argument("--output", required=True, help="output .pak path")
    p.add_argument("--translation-cache", default=".translation_cache.json", help="translation cache file (default: %(default)s)")
    p.add_argument("--translator-backend", default="auto", choices=("auto", "clients5", "deep-translator", "gtx", "offline"),
                   help="translation backend (default: %(default)s)")
    p.add_argument("--jobs", type=int, default=0, help="image workers (default: CPU count, max 8)")
    p.add_argument("--no-trim", action="store_true", help="disable PNG alpha trimming")
    p.add_argument("--no-transcode", action="store_true", help="disable ffmpeg transcoding")
    p.add_argument("--quiet", action="store_true", help="only print warnings")
    return p.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    opts = BuildOptions(
        app_dir=args.app_dir,
        output=args.output,
        patch_zip=args.patch_zip,
        translate_es=args.translate_es,
        translation_cache=args.translation_cache,
        translator_backend=args.translator_backend,
        jobs=args.jobs,
        trim=not args.no_trim,
        transcode=not args.no_transcode,
        quiet=args.quiet,
    )
    build(opts)
    return 0


if __name__ == "__main__":
    sys.exit(main())
