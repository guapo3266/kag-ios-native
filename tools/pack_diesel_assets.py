#!/usr/bin/env python3
"""Packs a Diesel (Squirrel 2.2.4) game into a single SQPAK01 archive for the iOS app.

Sources:

* ``--game-dir DIR --npk-key HEX``: NPK3 v1 archives (``system.npk``, ``script.npk``, ``font.npk``,
  ``cg.npk``, ``dx.npk``, ``sound.npk``, ``voice.npk``, ``particle.npk`` then ``patch/*.npk``
  alphabetically; later archives override earlier ones). The 256-bit AES key is given on the
  command line (64 hex characters) or through ``DIESEL_NPK_KEY``; it is never stored anywhere.
* ``--loose-dir DIR``: an already extracted tree (``setting.ini`` + ``media/...``).

Output (``-o game.pak``): ``SQPAK01`` = 32-byte header ``<8sIIQQ>`` (magic ``SQPAK01\\0``, version 1,
entry count, TOC offset, TOC size), payloads aligned to 64 bytes, UTF-8 JSON TOC at the end::

    {"format": "SQPAK01", "version": 1, "game": {...},
     "entries": [{"key", "offset", "length", "kind", "realFormat", "sourcePath",
                  "origW", "origH", "cropX", "cropY", "cropW", "cropH", "trimmed", "alias"}]}

Keys are normalised (lowercase, ``/``, ``.``/``..`` resolved) exactly like DieselCore's
``SQPakArchive::normalize``. Images keep their original key and record the real format found by
magic bytes (``RIFF..WEBP``, ``\\x89PNG``, JPEG), ``.nut`` scripts are stored verbatim (``SCRP``
bytecode or text), ``.wmv``/``.webm``/``.ogv`` movies are transcoded to H.264 + AAC ``.mp4`` (with
an alias entry under the original path), ``.ogg`` stays Ogg Vorbis (decoded on device) unless
``--transcode-audio``, and compiled shaders (``.cso``) are omitted.
"""

from __future__ import annotations

import argparse
import concurrent.futures as futures
import hashlib
import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import zlib
from dataclasses import dataclass, field
from typing import Callable, Dict, Iterable, Iterator, List, Optional, Sequence, Tuple

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

from pack_assets import HAVE_PIL, trim_png  # noqa: E402  (shared, unchanged helpers)

if HAVE_PIL:
    from PIL import Image  # type: ignore

SQPAK_MAGIC = b"SQPAK01\x00"
SQPAK_VERSION = 1
HEADER = struct.Struct("<8sIIQQ")
HEADER_SIZE = HEADER.size  # 32
ALIGNMENT = 64

NPK_MAGIC = b"NPK3"
NPK_HEADER = struct.Struct("<4sI16sII")  # magic, version, iv, entry_count, toc_length
NPK_SEGMENT = struct.Struct("<QIII")      # offset, enc_len, comp_len, raw_len
MOUNT_ORDER = ("system", "script", "font", "cg", "dx", "sound", "voice", "particle")

SCRIPT_EXTENSIONS = {".nut"}
CONFIG_EXTENSIONS = {".ini", ".cfg", ".txt", ".csv", ".json", ".xml"}
IMAGE_EXTENSIONS = {".png", ".webp", ".jpg", ".jpeg", ".bmp", ".tga", ".dds"}
SOUND_EXTENSIONS = {".ogg", ".wav", ".mp3", ".m4a", ".aac", ".opus"}
MOVIE_EXTENSIONS = {".wmv", ".webm", ".ogv", ".mp4", ".mov", ".m4v", ".avi", ".mpg", ".mpeg"}
MOVIE_TRANSCODE = {".wmv", ".webm", ".ogv", ".avi", ".mpg", ".mpeg"}
FONT_EXTENSIONS = {".ttf", ".otf", ".ttc", ".fnt"}
OMIT_EXTENSIONS = {".cso", ".fxo"}
TRIM_FOLDERS = ("media/image/", "media/cg/", "media/chara/", "media/stand/", "media/fg/", "media/face/")


def log(msg: str) -> None:
    print(f"[diesel-pack] {msg}", flush=True)


def warn(msg: str) -> None:
    print(f"[diesel-pack] AVISO: {msg}", file=sys.stderr, flush=True)


# --------------------------------------------------------------------------------------
# Keys
# --------------------------------------------------------------------------------------


def normalize_key(path: str) -> str:
    """Mirror of DieselCore SQPakArchive::normalize (ASCII lowercase, '/', '.'/'..' resolved)."""
    p = path.replace("\\", "/")
    p = "".join(chr(ord(c) + 32) if "A" <= c <= "Z" else c for c in p).strip(" \t\r\n")
    parts: List[str] = []
    for comp in p.split("/"):
        if comp in ("", "."):
            continue
        if comp == "..":
            if parts:
                parts.pop()
            continue
        parts.append(comp)
    return "/".join(parts)


def logical_name(raw: str, archive_stem: str, prefix_mode: str) -> str:
    """Maps a name stored in an NPK3 archive to the logical path scripts use (media/...)."""
    name = raw.replace("\\", "/").lstrip("/")
    lower = name.lower()
    if prefix_mode == "never" or lower.startswith("media/"):
        return name
    root_file = "/" not in name and os.path.splitext(lower)[1] in (".ini", ".cfg")
    if root_file:
        return name
    if prefix_mode == "always":
        return "media/" + name
    # auto: bare names inside a known archive live in media/<archive>/
    if "/" not in name and archive_stem in MOUNT_ORDER and archive_stem != "system":
        return f"media/{archive_stem}/{name}"
    return "media/" + name


# --------------------------------------------------------------------------------------
# AES-256-CBC (decrypt for NPK3; encrypt is used by the tests to build archives)
# --------------------------------------------------------------------------------------


def _xtime(a: int) -> int:
    a <<= 1
    return (a ^ 0x11B) if a & 0x100 else a


def _gmul(a: int, b: int) -> int:
    r = 0
    while b:
        if b & 1:
            r ^= a
        a = _xtime(a)
        b >>= 1
    return r


def _build_aes_tables():
    sbox = [0] * 256
    p = q = 1
    while True:  # p runs over GF(2^8)* (generator 3), q = p^-1
        p ^= ((p << 1) & 0xFF) ^ (0x1B if p & 0x80 else 0)
        q ^= (q << 1) & 0xFF
        q ^= (q << 2) & 0xFF
        q ^= (q << 4) & 0xFF
        if q & 0x80:
            q ^= 0x09
        rot = lambda x, s: ((x << s) | (x >> (8 - s))) & 0xFF  # noqa: E731
        sbox[p] = q ^ rot(q, 1) ^ rot(q, 2) ^ rot(q, 3) ^ rot(q, 4) ^ 0x63
        if p == 1:
            break
    sbox[0] = 0x63
    inv = [0] * 256
    for i, s in enumerate(sbox):
        inv[s] = i

    def ror(x: int) -> int:
        return ((x >> 8) | (x << 24)) & 0xFFFFFFFF

    te0 = [(_gmul(s, 2) << 24) | (s << 16) | (s << 8) | _gmul(s, 3) for s in sbox]
    td0 = [(_gmul(s, 14) << 24) | (_gmul(s, 9) << 16) | (_gmul(s, 13) << 8) | _gmul(s, 11) for s in inv]
    te = [te0]
    td = [td0]
    for _ in range(3):
        te.append([ror(x) for x in te[-1]])
        td.append([ror(x) for x in td[-1]])
    return sbox, inv, te, td


_SBOX, _INV_SBOX, _TE, _TD = _build_aes_tables()


class PureAES256:
    """Small table-driven AES-256 (FIPS-197). Slow (pure Python): last-resort backend."""

    ROUNDS = 14

    def __init__(self, key: bytes):
        if len(key) != 32:
            raise ValueError("AES-256 needs a 32-byte key")
        sbox = _SBOX
        w = list(struct.unpack(">8I", key))
        rcon = 1
        for i in range(8, 4 * (self.ROUNDS + 1)):
            t = w[i - 1]
            if i % 8 == 0:
                t = ((t << 8) & 0xFFFFFFFF) | (t >> 24)
                t = (sbox[t >> 24] << 24) | (sbox[(t >> 16) & 255] << 16) | (sbox[(t >> 8) & 255] << 8) | sbox[t & 255]
                t ^= rcon << 24
                rcon = _xtime(rcon) & 0xFF
            elif i % 8 == 4:
                t = (sbox[t >> 24] << 24) | (sbox[(t >> 16) & 255] << 16) | (sbox[(t >> 8) & 255] << 8) | sbox[t & 255]
            w.append(w[i - 8] ^ t)
        self.ek = w
        td0, td1, td2, td3 = _TD
        dk = list(w[4 * self.ROUNDS:4 * self.ROUNDS + 4])
        for r in range(1, self.ROUNDS):
            for x in w[4 * (self.ROUNDS - r):4 * (self.ROUNDS - r) + 4]:
                dk.append(td0[sbox[x >> 24]] ^ td1[sbox[(x >> 16) & 255]] ^ td2[sbox[(x >> 8) & 255]] ^ td3[sbox[x & 255]])
        dk.extend(w[0:4])
        self.dk = dk

    def encrypt_block(self, block: bytes) -> bytes:
        te0, te1, te2, te3 = _TE
        sbox = _SBOX
        k = self.ek
        s0, s1, s2, s3 = struct.unpack(">4I", block)
        s0 ^= k[0]
        s1 ^= k[1]
        s2 ^= k[2]
        s3 ^= k[3]
        for r in range(1, self.ROUNDS):
            i = 4 * r
            t0 = te0[s0 >> 24] ^ te1[(s1 >> 16) & 255] ^ te2[(s2 >> 8) & 255] ^ te3[s3 & 255] ^ k[i]
            t1 = te0[s1 >> 24] ^ te1[(s2 >> 16) & 255] ^ te2[(s3 >> 8) & 255] ^ te3[s0 & 255] ^ k[i + 1]
            t2 = te0[s2 >> 24] ^ te1[(s3 >> 16) & 255] ^ te2[(s0 >> 8) & 255] ^ te3[s1 & 255] ^ k[i + 2]
            t3 = te0[s3 >> 24] ^ te1[(s0 >> 16) & 255] ^ te2[(s1 >> 8) & 255] ^ te3[s2 & 255] ^ k[i + 3]
            s0, s1, s2, s3 = t0, t1, t2, t3
        i = 4 * self.ROUNDS
        o0 = ((sbox[s0 >> 24] << 24) | (sbox[(s1 >> 16) & 255] << 16) | (sbox[(s2 >> 8) & 255] << 8) | sbox[s3 & 255]) ^ k[i]
        o1 = ((sbox[s1 >> 24] << 24) | (sbox[(s2 >> 16) & 255] << 16) | (sbox[(s3 >> 8) & 255] << 8) | sbox[s0 & 255]) ^ k[i + 1]
        o2 = ((sbox[s2 >> 24] << 24) | (sbox[(s3 >> 16) & 255] << 16) | (sbox[(s0 >> 8) & 255] << 8) | sbox[s1 & 255]) ^ k[i + 2]
        o3 = ((sbox[s3 >> 24] << 24) | (sbox[(s0 >> 16) & 255] << 16) | (sbox[(s1 >> 8) & 255] << 8) | sbox[s2 & 255]) ^ k[i + 3]
        return struct.pack(">4I", o0, o1, o2, o3)

    def decrypt_block(self, block: bytes) -> bytes:
        td0, td1, td2, td3 = _TD
        inv = _INV_SBOX
        k = self.dk
        s0, s1, s2, s3 = struct.unpack(">4I", block)
        s0 ^= k[0]
        s1 ^= k[1]
        s2 ^= k[2]
        s3 ^= k[3]
        for r in range(1, self.ROUNDS):
            i = 4 * r
            t0 = td0[s0 >> 24] ^ td1[(s3 >> 16) & 255] ^ td2[(s2 >> 8) & 255] ^ td3[s1 & 255] ^ k[i]
            t1 = td0[s1 >> 24] ^ td1[(s0 >> 16) & 255] ^ td2[(s3 >> 8) & 255] ^ td3[s2 & 255] ^ k[i + 1]
            t2 = td0[s2 >> 24] ^ td1[(s1 >> 16) & 255] ^ td2[(s0 >> 8) & 255] ^ td3[s3 & 255] ^ k[i + 2]
            t3 = td0[s3 >> 24] ^ td1[(s2 >> 16) & 255] ^ td2[(s1 >> 8) & 255] ^ td3[s0 & 255] ^ k[i + 3]
            s0, s1, s2, s3 = t0, t1, t2, t3
        i = 4 * self.ROUNDS
        o0 = ((inv[s0 >> 24] << 24) | (inv[(s3 >> 16) & 255] << 16) | (inv[(s2 >> 8) & 255] << 8) | inv[s1 & 255]) ^ k[i]
        o1 = ((inv[s1 >> 24] << 24) | (inv[(s0 >> 16) & 255] << 16) | (inv[(s3 >> 8) & 255] << 8) | inv[s2 & 255]) ^ k[i + 1]
        o2 = ((inv[s2 >> 24] << 24) | (inv[(s1 >> 16) & 255] << 16) | (inv[(s0 >> 8) & 255] << 8) | inv[s3 & 255]) ^ k[i + 2]
        o3 = ((inv[s3 >> 24] << 24) | (inv[(s2 >> 16) & 255] << 16) | (inv[(s1 >> 8) & 255] << 8) | inv[s0 & 255]) ^ k[i + 3]
        return struct.pack(">4I", o0, o1, o2, o3)


def _xor16(a: bytes, b: bytes) -> bytes:
    return (int.from_bytes(a, "big") ^ int.from_bytes(b, "big")).to_bytes(16, "big")


def pure_cbc_encrypt(key: bytes, iv: bytes, data: bytes) -> bytes:
    if len(data) % 16:
        raise ValueError("CBC data must be a multiple of 16 bytes")
    aes = PureAES256(key)
    out = bytearray()
    prev = iv
    for i in range(0, len(data), 16):
        prev = aes.encrypt_block(_xor16(data[i:i + 16], prev))
        out += prev
    return bytes(out)


def pure_cbc_decrypt(key: bytes, iv: bytes, data: bytes) -> bytes:
    if len(data) % 16:
        raise ValueError("CBC data must be a multiple of 16 bytes")
    aes = PureAES256(key)
    out = bytearray()
    prev = iv
    for i in range(0, len(data), 16):
        block = data[i:i + 16]
        out += _xor16(aes.decrypt_block(block), prev)
        prev = block
    return bytes(out)


class CbcBackend:
    name = "pure-python"

    def __init__(self, key: bytes):
        self.key = key

    def decrypt(self, iv: bytes, data: bytes) -> bytes:
        return pure_cbc_decrypt(self.key, iv, data)


class _CryptographyBackend(CbcBackend):
    name = "cryptography"

    def __init__(self, key: bytes):
        super().__init__(key)
        from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes  # type: ignore

        self._make = lambda iv: Cipher(algorithms.AES(key), modes.CBC(iv)).decryptor()

    def decrypt(self, iv: bytes, data: bytes) -> bytes:
        d = self._make(iv)
        return d.update(data) + d.finalize()


class _PyCryptodomeBackend(CbcBackend):
    name = "pycryptodome"

    def __init__(self, key: bytes):
        super().__init__(key)
        from Crypto.Cipher import AES  # type: ignore

        self._aes = AES

    def decrypt(self, iv: bytes, data: bytes) -> bytes:
        return self._aes.new(self.key, self._aes.MODE_CBC, iv).decrypt(data)


class _BCryptBackend(CbcBackend):
    """Windows CNG (bcrypt.dll) through ctypes: no third-party package needed."""

    name = "bcrypt.dll"

    def __init__(self, key: bytes):
        super().__init__(key)
        import ctypes

        self._ct = ctypes
        lib = ctypes.WinDLL("bcrypt.dll")  # type: ignore[attr-defined]
        vp = ctypes.c_void_p
        lib.BCryptOpenAlgorithmProvider.argtypes = [ctypes.POINTER(vp), ctypes.c_wchar_p, ctypes.c_wchar_p, ctypes.c_ulong]
        lib.BCryptSetProperty.argtypes = [vp, ctypes.c_wchar_p, ctypes.c_void_p, ctypes.c_ulong, ctypes.c_ulong]
        lib.BCryptGenerateSymmetricKey.argtypes = [vp, ctypes.POINTER(vp), vp, ctypes.c_ulong, ctypes.c_char_p,
                                                   ctypes.c_ulong, ctypes.c_ulong]
        lib.BCryptDecrypt.argtypes = [vp, ctypes.c_char_p, ctypes.c_ulong, vp, ctypes.c_char_p, ctypes.c_ulong,
                                      ctypes.c_char_p, ctypes.c_ulong, ctypes.POINTER(ctypes.c_ulong), ctypes.c_ulong]
        lib.BCryptDestroyKey.argtypes = [vp]
        lib.BCryptCloseAlgorithmProvider.argtypes = [vp, ctypes.c_ulong]
        self._lib = lib
        self._alg = vp()
        self._check(lib.BCryptOpenAlgorithmProvider(ctypes.byref(self._alg), "AES", None, 0), "OpenAlgorithmProvider")
        mode = ctypes.create_unicode_buffer("ChainingModeCBC")
        self._check(lib.BCryptSetProperty(self._alg, "ChainingMode", ctypes.cast(mode, vp),
                                          ctypes.sizeof(mode), 0), "SetProperty")
        self._key = vp()
        self._check(lib.BCryptGenerateSymmetricKey(self._alg, ctypes.byref(self._key), None, 0, key, len(key), 0),
                    "GenerateSymmetricKey")
        self._lock = threading.Lock()

    @staticmethod
    def _check(status: int, what: str) -> None:
        if status != 0:
            raise OSError(f"bcrypt {what} falló (0x{status & 0xFFFFFFFF:08x})")

    def decrypt(self, iv: bytes, data: bytes) -> bytes:
        ct = self._ct
        out = ct.create_string_buffer(len(data))
        ivbuf = ct.create_string_buffer(bytes(iv), 16)  # BCryptDecrypt updates the IV in place
        done = ct.c_ulong(0)
        with self._lock:
            self._check(self._lib.BCryptDecrypt(self._key, data, len(data), None, ivbuf, 16, out, len(data),
                                                ct.byref(done), 0), "Decrypt")
        return out.raw[:done.value]

    def __del__(self):
        try:
            self._lib.BCryptDestroyKey(self._key)
            self._lib.BCryptCloseAlgorithmProvider(self._alg, 0)
        except Exception:
            pass


class _CommonCryptoBackend(CbcBackend):
    """macOS CommonCrypto through ctypes (Codemagic / local Mac without extra packages)."""

    name = "CommonCrypto"

    def __init__(self, key: bytes):
        super().__init__(key)
        import ctypes

        self._ct = ctypes
        lib = ctypes.CDLL("/usr/lib/system/libcommonCrypto.dylib")
        lib.CCCrypt.restype = ctypes.c_int32
        lib.CCCrypt.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_char_p, ctypes.c_size_t,
                                ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t,
                                ctypes.POINTER(ctypes.c_size_t)]
        self._lib = lib

    def decrypt(self, iv: bytes, data: bytes) -> bytes:
        ct = self._ct
        out = ct.create_string_buffer(len(data))
        moved = ct.c_size_t(0)
        status = self._lib.CCCrypt(1, 0, 0, self.key, len(self.key), bytes(iv), data, len(data), out, len(data),
                                   ct.byref(moved))
        if status != 0:
            raise OSError(f"CCCrypt falló ({status})")
        return out.raw[:moved.value]


def make_backend(key: bytes, prefer: Optional[str] = None) -> CbcBackend:
    """Fastest available AES-256-CBC: cryptography, pycryptodome, bcrypt.dll, CommonCrypto, pure Python."""
    order: List[Callable[[bytes], CbcBackend]] = [_CryptographyBackend, _PyCryptodomeBackend]
    if os.name == "nt":
        order.append(_BCryptBackend)
    if sys.platform == "darwin":
        order.append(_CommonCryptoBackend)
    order.append(CbcBackend)
    if prefer:
        order = [b for b in order if getattr(b, "name", "") == prefer] or order
    probe_iv = bytes(range(16))
    probe = pure_cbc_encrypt(key, probe_iv, b"diesel-npk-probe")
    for cls in order:
        try:
            backend = cls(key)
            if backend.decrypt(probe_iv, probe) == b"diesel-npk-probe":
                return backend
        except Exception:
            continue
    return CbcBackend(key)


def parse_key(text: str) -> bytes:
    cleaned = "".join(text.split()).lower()
    if cleaned.startswith("0x"):
        cleaned = cleaned[2:]
    if len(cleaned) != 64:
        raise ValueError("la clave NPK debe tener 64 caracteres hexadecimales (AES-256)")
    try:
        return bytes.fromhex(cleaned)
    except ValueError as exc:
        raise ValueError("la clave NPK no es hexadecimal") from exc


# --------------------------------------------------------------------------------------
# Decompression
# --------------------------------------------------------------------------------------


def _zstd_decompress(data: bytes, raw_len: int) -> bytes:
    try:
        from compression import zstd  # type: ignore  # Python 3.14+

        return zstd.decompress(data)
    except ImportError:
        pass
    try:
        import zstandard  # type: ignore

        return zstandard.ZstdDecompressor().decompress(data, max_output_size=max(raw_len, 1))
    except ImportError as exc:
        raise RuntimeError("el segmento usa zstd: instala 'zstandard' (Python < 3.14)") from exc


def decompress_segment(data: bytes, raw_len: int) -> bytes:
    if len(data) == raw_len:
        return data  # stored
    if data[:4] == b"\x28\xb5\x2f\xfd":
        return _zstd_decompress(data, raw_len)
    if len(data) >= 2 and data[0] & 0x0F == 8 and ((data[0] << 8) | data[1]) % 31 == 0:
        try:
            return zlib.decompress(data)
        except zlib.error:
            pass
    return zlib.decompress(data, -15)  # raw deflate


# --------------------------------------------------------------------------------------
# NPK3
# --------------------------------------------------------------------------------------


@dataclass
class NpkSegment:
    offset: int
    enc_len: int
    comp_len: int
    raw_len: int


@dataclass
class NpkEntry:
    type: int
    name: str
    size: int
    sha256: bytes
    segments: List[NpkSegment]


class NpkArchive:
    def __init__(self, path: str, backend: CbcBackend):
        self.path = path
        self.backend = backend
        self.stem = os.path.splitext(os.path.basename(path))[0].lower()
        self.entries: List[NpkEntry] = []
        with open(path, "rb") as fh:
            head = fh.read(NPK_HEADER.size)
            if len(head) < NPK_HEADER.size:
                raise ValueError(f"{path}: archivo demasiado corto")
            magic, version, iv, count, toc_len = NPK_HEADER.unpack(head)
            if magic != NPK_MAGIC:
                raise ValueError(f"{path}: no es NPK3")
            if version != 1:
                raise ValueError(f"{path}: versión NPK3 no soportada ({version})")
            if toc_len % 16 or toc_len == 0:
                raise ValueError(f"{path}: TOC con tamaño inválido")
            self.iv = iv
            enc = fh.read(toc_len)
            if len(enc) != toc_len:
                raise ValueError(f"{path}: TOC truncado")
            self.file_size = os.fstat(fh.fileno()).st_size
        toc = backend.decrypt(iv, enc)
        self._parse_toc(toc, count)

    def _parse_toc(self, toc: bytes, count: int) -> None:
        pos = 0
        for _ in range(count):
            if pos + 3 > len(toc):
                raise ValueError(f"{self.path}: TOC dañado (¿clave incorrecta?)")
            etype = toc[pos]
            (name_len,) = struct.unpack_from("<H", toc, pos + 1)
            pos += 3
            raw_name = toc[pos:pos + name_len]
            pos += name_len
            try:
                name = raw_name.decode("utf-8")
            except UnicodeDecodeError:
                name = raw_name.decode("cp932", errors="replace")
            if pos + 4 + 32 + 4 > len(toc):
                raise ValueError(f"{self.path}: TOC dañado (¿clave incorrecta?)")
            (size,) = struct.unpack_from("<I", toc, pos)
            sha = toc[pos + 4:pos + 36]
            (nseg,) = struct.unpack_from("<I", toc, pos + 36)
            pos += 40
            if nseg > 1 << 20 or pos + nseg * NPK_SEGMENT.size > len(toc):
                raise ValueError(f"{self.path}: TOC dañado (¿clave incorrecta?)")
            segs = []
            for _s in range(nseg):
                off, enc_len, comp_len, raw_len = NPK_SEGMENT.unpack_from(toc, pos)
                pos += NPK_SEGMENT.size
                if off + enc_len > self.file_size or comp_len > enc_len:
                    raise ValueError(f"{self.path}: segmento fuera del archivo en {name!r}")
                segs.append(NpkSegment(off, enc_len, comp_len, raw_len))
            self.entries.append(NpkEntry(etype, name, size, sha, segs))

    def read(self, entry: NpkEntry, fh=None) -> bytes:
        own = fh is None
        if own:
            fh = open(self.path, "rb")
        try:
            chunks = []
            for seg in entry.segments:
                fh.seek(seg.offset)
                enc = fh.read(seg.enc_len)
                plain = self.backend.decrypt(self.iv, enc) if seg.enc_len % 16 == 0 else enc
                chunks.append(decompress_segment(plain[:seg.comp_len], seg.raw_len))
            data = b"".join(chunks)
        finally:
            if own:
                fh.close()
        if len(data) != entry.size:
            raise ValueError(f"{entry.name}: tamaño {len(data)} != {entry.size}")
        if any(entry.sha256) and hashlib.sha256(data).digest() != entry.sha256:
            # Some NPK3 archives hash the source image (e.g. .png) before converting the stored
            # payload to another format (e.g. WebP); accept when the decrypted payload is a valid
            # image of a different format than the filename extension.
            ext = os.path.splitext(entry.name)[1].lower().lstrip(".")
            real_img = sniff_image(data)
            if not (real_img and ext and real_img != ext):
                raise ValueError(f"{entry.name}: sha256 no coincide (¿clave incorrecta?)")
        return data


def discover_npks(game_dir: str) -> List[str]:
    """Mount order: unknown top-level archives (base layers), the known ones, then patch/*.npk."""
    def listing(folder: str) -> Dict[str, str]:
        out = {}
        if os.path.isdir(folder):
            for name in os.listdir(folder):
                full = os.path.join(folder, name)
                if name.lower().endswith(".npk") and os.path.isfile(full):
                    out[name.lower()] = full
        return out

    def path_identity(path: str):
        try:
            st = os.stat(path)
            if st.st_ino:
                return ("ino", st.st_dev, st.st_ino)
        except OSError:
            pass
        return ("path", os.path.normcase(os.path.realpath(path)))

    raw_roots = [game_dir] + [os.path.join(game_dir, d) for d in ("data", "Data", "media") if os.path.isdir(os.path.join(game_dir, d))]
    roots: List[str] = []
    seen_roots = set()
    for r in raw_roots:
        rid = path_identity(r)
        if rid not in seen_roots:
            seen_roots.add(rid)
            roots.append(r)

    top: Dict[str, str] = {}
    for r in roots:
        for k, v in listing(r).items():
            top.setdefault(k, v)
    known = [f"{n}.npk" for n in MOUNT_ORDER]
    ordered = [top[k] for k in sorted(top) if k not in known]
    ordered += [top[k] for k in known if k in top]
    for r in roots:
        for patch_dir in ("patch", "Patch"):
            pd = os.path.join(r, patch_dir)
            if os.path.isdir(pd):
                ordered += [v for _k, v in sorted(listing(pd).items())]
    seen = set()
    unique = []
    for p in ordered:
        pid = path_identity(p)
        if pid not in seen:
            seen.add(pid)
            unique.append(p)
    return unique


# --------------------------------------------------------------------------------------
# Content analysis
# --------------------------------------------------------------------------------------


def sniff_image(data: bytes) -> Optional[str]:
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "webp"
    if data[:3] == b"\xff\xd8\xff":
        return "jpg"
    if data[:2] == b"BM":
        return "bmp"
    if data[:4] == b"DDS ":
        return "dds"
    return None


def webp_size(data: bytes) -> Optional[Tuple[int, int]]:
    if len(data) < 30 or data[:4] != b"RIFF" or data[8:12] != b"WEBP":
        return None
    chunk = data[12:16]
    if chunk == b"VP8X":
        w = 1 + int.from_bytes(data[24:27], "little")
        h = 1 + int.from_bytes(data[27:30], "little")
        return w, h
    if chunk == b"VP8L" and data[20] == 0x2F:
        bits = int.from_bytes(data[21:25], "little")
        return (bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1
    if chunk == b"VP8 " and data[23:26] == b"\x9d\x01\x2a":
        w = int.from_bytes(data[26:28], "little") & 0x3FFF
        h = int.from_bytes(data[28:30], "little") & 0x3FFF
        return w, h
    return None


def image_size(data: bytes, fmt: str) -> Optional[Tuple[int, int]]:
    if fmt == "png" and len(data) >= 24:
        return struct.unpack(">II", data[16:24])
    if fmt == "webp":
        return webp_size(data)
    if fmt == "bmp" and len(data) >= 26:
        w, h = struct.unpack("<ii", data[18:26])
        return w, abs(h)
    if fmt == "jpg":
        i = 2
        while i + 9 < len(data):
            if data[i] != 0xFF:
                i += 1
                continue
            marker = data[i + 1]
            if marker == 0xFF:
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
    if fmt == "dds" and len(data) >= 20:
        h, w = struct.unpack("<II", data[12:20])
        return w, h
    return None


def script_format(data: bytes) -> str:
    if data[:4] == b"SCRP":
        return "scrp"
    if data[:2] == b"\xfa\xfa":
        return "bytecode"
    return "nut"


def classify(key: str) -> str:
    ext = os.path.splitext(key)[1]
    if ext in SCRIPT_EXTENSIONS:
        return "script"
    if ext in IMAGE_EXTENSIONS:
        return "image"
    if ext in SOUND_EXTENSIONS:
        return "sound"
    if ext in MOVIE_EXTENSIONS:
        return "movie"
    if ext in FONT_EXTENSIONS:
        return "font"
    if ext in CONFIG_EXTENSIONS:
        return "config"
    return "data"


def trim_webp_lossless(data: bytes) -> Optional[Tuple[bytes, Tuple[int, int, int, int, int, int]]]:
    """Crops transparent margins of a lossless (VP8L) WebP without changing any pixel."""
    if not HAVE_PIL or data[12:16] not in (b"VP8L", b"VP8X"):
        return None
    if data[12:16] == b"VP8X" and b"VP8L" not in data[30:64]:
        return None
    with Image.open(io.BytesIO(data)) as im:
        if im.mode not in ("RGBA", "LA"):
            return None
        w, h = im.size
        bbox = im.getbbox()
        if bbox is None or bbox == (0, 0, w, h):
            return None
        out = io.BytesIO()
        im.crop(bbox).save(out, format="WEBP", lossless=True, quality=100, method=4, exact=True)
        x0, y0, x1, y1 = bbox
        return out.getvalue(), (w, h, x0, y0, x1 - x0, y1 - y0)


# --------------------------------------------------------------------------------------
# ffmpeg
# --------------------------------------------------------------------------------------


def find_ffmpeg() -> Optional[str]:
    for var in ("DIESEL_FFMPEG", "KAG_FFMPEG"):
        override = os.environ.get(var)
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


def transcode_movie(ffmpeg: str, data: bytes, src_ext: str, workdir: str, audio_only: bool = False) -> Tuple[Optional[bytes], str]:
    tag = hashlib.sha1(data[:65536] + str(len(data)).encode()).hexdigest()
    src = os.path.join(workdir, tag + src_ext)
    dst = os.path.join(workdir, tag + (".m4a" if audio_only else ".mp4"))
    with open(src, "wb") as fh:
        fh.write(data)
    if audio_only:
        cmd = [ffmpeg, "-nostdin", "-y", "-v", "error", "-i", src, "-vn", "-map_metadata", "-1", "-c:a", "aac",
               "-b:a", "160k", "-movflags", "+faststart", dst]
    else:
        cmd = [ffmpeg, "-nostdin", "-y", "-v", "error", "-i", src, "-map_metadata", "-1", "-c:v", "libx264",
               "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p", "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
               "-c:a", "aac", "-b:a", "160k", "-ac", "2", "-movflags", "+faststart", dst]
    try:
        proc = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=3600)
        if proc.returncode != 0 or not os.path.isfile(dst) or os.path.getsize(dst) == 0:
            return None, proc.stderr.decode("utf-8", "replace").strip()[-400:]
        with open(dst, "rb") as fh:
            return fh.read(), ""
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, str(exc)
    finally:
        for p in (src, dst):
            if os.path.exists(p):
                os.remove(p)


# --------------------------------------------------------------------------------------
# Sources
# --------------------------------------------------------------------------------------


@dataclass
class SourceFile:
    key: str            # normalised logical key
    source_path: str    # original path (case preserved)
    origin: str         # archive or directory it came from
    loader: Callable[[], bytes]


def _read_file(path: str) -> bytes:
    with open(path, "rb") as fh:
        return fh.read()


def loose_sources(root: str) -> Dict[str, SourceFile]:
    out: Dict[str, SourceFile] = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            key = normalize_key(rel)
            out[key] = SourceFile(key, rel, root, (lambda p=full: _read_file(p)))
    return out


def npk_sources(game_dir: str, key: bytes, prefix_mode: str, backend_name: Optional[str] = None
                ) -> Tuple[Dict[str, SourceFile], List[str], str]:
    backend = make_backend(key, backend_name)
    archives = discover_npks(game_dir)
    if not archives:
        raise SystemExit(f"no se encontraron archivos .npk en {game_dir}")
    out: Dict[str, SourceFile] = {}
    for path in archives:
        arc = NpkArchive(path, backend)
        files = 0
        for entry in arc.entries:
            if entry.name.endswith("/") or (not entry.segments and entry.size == 0 and entry.type != 0):
                continue
            logical = logical_name(entry.name, arc.stem, prefix_mode)
            k = normalize_key(logical)
            if not k:
                continue
            out[k] = SourceFile(k, logical, os.path.basename(path), (lambda a=arc, e=entry: a.read(e)))
            files += 1
        log(f"montado {os.path.relpath(path, game_dir)}: {files} archivos")
    return out, archives, backend.name


# --------------------------------------------------------------------------------------
# Writer
# --------------------------------------------------------------------------------------


class SQPakWriter:
    def __init__(self, path: str):
        self.path = path
        self.tmp = path + ".partial"
        self.fh = open(self.tmp, "wb")
        self.fh.write(b"\x00" * HEADER_SIZE)
        self.pos = HEADER_SIZE
        self.entries: List[dict] = []
        self.by_hash: Dict[bytes, Tuple[int, int]] = {}
        self.dedup_bytes = 0

    def _align(self) -> None:
        pad = (-self.pos) % ALIGNMENT
        if pad:
            self.fh.write(b"\x00" * pad)
            self.pos += pad

    def add(self, entry: dict, payload: bytes, dedup: bool = True) -> dict:
        digest = hashlib.sha256(payload).digest()
        if dedup and digest in self.by_hash and payload:
            offset, length = self.by_hash[digest]
            self.dedup_bytes += length
        else:
            self._align()
            offset, length = self.pos, len(payload)
            self.fh.write(payload)
            self.pos += length
            self.by_hash[digest] = (offset, length)
        entry = dict(entry)
        entry["offset"] = offset
        entry["length"] = length
        self.entries.append(entry)
        return entry

    def alias(self, target: dict, key: str, source_path: str) -> None:
        entry = dict(target)
        entry["key"] = key
        entry["sourcePath"] = source_path
        entry["alias"] = True
        self.entries.append(entry)

    def finish(self, game: dict) -> None:
        self._align()
        self.entries.sort(key=lambda e: e["key"])
        toc = json.dumps({"format": "SQPAK01", "version": SQPAK_VERSION, "game": game, "entries": self.entries},
                         ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        toc_offset = self.pos
        self.fh.write(toc)
        self.fh.seek(0)
        self.fh.write(HEADER.pack(SQPAK_MAGIC, SQPAK_VERSION, len(self.entries), toc_offset, len(toc)))
        self.fh.close()
        os.replace(self.tmp, self.path)

    def abort(self) -> None:
        try:
            self.fh.close()
        finally:
            if os.path.exists(self.tmp):
                os.remove(self.tmp)


# --------------------------------------------------------------------------------------
# Build
# --------------------------------------------------------------------------------------


@dataclass
class BuildOptions:
    output: str
    game_dir: Optional[str] = None
    loose_dir: Optional[str] = None
    npk_key: Optional[bytes] = None
    trim: bool = False
    transcode_audio: bool = False
    transcode_video: bool = True
    prefix_mode: str = "auto"
    jobs: int = 0
    backend: Optional[str] = None
    report: Optional[str] = None


@dataclass
class BuildReport:
    entries: int = 0
    aliases: int = 0
    omitted: List[str] = field(default_factory=list)
    trimmed: int = 0
    transcoded: int = 0
    dedup_bytes: int = 0
    warnings: List[str] = field(default_factory=list)
    kinds: Dict[str, int] = field(default_factory=dict)
    archives: List[str] = field(default_factory=list)
    aes_backend: str = ""
    seconds: float = 0.0
    output_bytes: int = 0


def _prepare(item: SourceFile, opts: BuildOptions) -> Tuple[SourceFile, Optional[bytes], dict, List[str]]:
    """Worker: loads one file and computes its payload + TOC metadata (no output I/O)."""
    notes: List[str] = []
    data = item.loader()
    ext = os.path.splitext(item.key)[1]
    kind = classify(item.key)
    entry = {"key": item.key, "kind": kind, "realFormat": ext.lstrip("."), "sourcePath": item.source_path}
    if kind == "script":
        entry["realFormat"] = script_format(data)
    elif kind == "config" and item.key.endswith(".ini") and not data.startswith(b"\xef\xbb\xbf"):
        try:
            data.decode("utf-8")
        except UnicodeDecodeError:
            data = data.decode("cp932", errors="replace").encode("utf-8")
            notes.append(f"{item.key}: convertido de CP932 a UTF-8")
    real = sniff_image(data)
    if real and kind in ("image", "data"):
        kind = "image"
        entry["kind"] = kind
        entry["realFormat"] = real
        size = image_size(data, real)
        if size:
            w, h = size
            entry.update(origW=w, origH=h, cropX=0, cropY=0, cropW=w, cropH=h, trimmed=False)
        if opts.trim and size and item.key.startswith(TRIM_FOLDERS):
            if real == "png":
                try:
                    new, info = trim_png(data)
                    if info.trimmed:
                        data = new
                        entry.update(origW=info.orig_w, origH=info.orig_h, cropX=info.crop_x, cropY=info.crop_y,
                                     cropW=info.crop_w, cropH=info.crop_h, trimmed=True)
                except ValueError:
                    pass
            elif real == "webp":
                res = trim_webp_lossless(data)
                if res:
                    data, (ow, oh, cx, cy, cw, ch) = res
                    entry.update(origW=ow, origH=oh, cropX=cx, cropY=cy, cropW=cw, cropH=ch, trimmed=True)
    elif kind == "image" and not real:
        notes.append(f"{item.key}: formato de imagen desconocido")
    return item, data, entry, notes


def build(opts: BuildOptions) -> BuildReport:
    started = time.time()
    report = BuildReport()
    if bool(opts.game_dir) == bool(opts.loose_dir):
        raise SystemExit("indica --game-dir (NPK3) o --loose-dir")
    if opts.game_dir:
        if not opts.npk_key:
            raise SystemExit("--game-dir necesita --npk-key (o DIESEL_NPK_KEY)")
        sources, archives, backend = npk_sources(opts.game_dir, opts.npk_key, opts.prefix_mode, opts.backend)
        report.archives = [os.path.relpath(a, opts.game_dir) for a in archives]
        report.aes_backend = backend
        if backend == "pure-python":
            warn("AES en Python puro: lento con juegos grandes (instala 'cryptography' para acelerar)")
    else:
        sources = loose_sources(opts.loose_dir)  # type: ignore[arg-type]
    if not any(k.endswith("setting.ini") for k in sources):
        report.warnings.append("no hay setting.ini: se usarán 1024x576 por defecto")
    if "media/script/main.nut" not in sources:
        report.warnings.append("no existe media/script/main.nut (punto de entrada)")

    items = []
    for key in sorted(sources):
        if os.path.splitext(key)[1] in OMIT_EXTENSIONS:
            report.omitted.append(key)
            continue
        items.append(sources[key])

    ffmpeg = find_ffmpeg()
    out_dir = os.path.dirname(os.path.abspath(opts.output))
    os.makedirs(out_dir, exist_ok=True)
    writer = SQPakWriter(opts.output)
    workdir = tempfile.mkdtemp(prefix="diesel_pack_")
    game_info: dict = {}
    try:
        jobs = opts.jobs or min(8, (os.cpu_count() or 2))
        with futures.ThreadPoolExecutor(max_workers=jobs) as pool:
            window = jobs * 4
            pending: List[futures.Future] = []
            it = iter(items)

            def pump():
                while len(pending) < window:
                    try:
                        nxt = next(it)
                    except StopIteration:
                        return
                    pending.append(pool.submit(_prepare, nxt, opts))

            pump()
            while pending:
                fut = pending.pop(0)
                pump()
                item, data, entry, notes = fut.result()
                report.warnings.extend(notes)
                ext = os.path.splitext(item.key)[1]
                if entry["kind"] == "movie" and ext in MOVIE_TRANSCODE:
                    if opts.transcode_video and ffmpeg:
                        mp4, err = transcode_movie(ffmpeg, data, ext, workdir)
                        if mp4 is None:
                            report.warnings.append(f"{item.key}: no se pudo convertir ({err}); se guarda original")
                        else:
                            new_key = item.key[: -len(ext)] + ".mp4"
                            entry = dict(entry, key=new_key, realFormat="mp4",
                                         sourcePath=item.source_path[: -len(ext)] + ".mp4")
                            stored = writer.add(entry, mp4)
                            writer.alias(stored, item.key, item.source_path)
                            report.transcoded += 1
                            report.aliases += 1
                            report.kinds["movie"] = report.kinds.get("movie", 0) + 1
                            continue
                    else:
                        report.warnings.append(f"{item.key}: sin ffmpeg (DIESEL_FFMPEG/KAG_FFMPEG); iOS no reproduce {ext}")
                if entry["kind"] == "sound" and ext == ".ogg" and opts.transcode_audio and ffmpeg:
                    m4a, err = transcode_movie(ffmpeg, data, ext, workdir, audio_only=True)
                    if m4a is not None:
                        new_key = item.key[:-4] + ".m4a"
                        entry = dict(entry, key=new_key, realFormat="m4a", sourcePath=item.source_path[:-4] + ".m4a")
                        stored = writer.add(entry, m4a)
                        writer.alias(stored, item.key, item.source_path)
                        report.transcoded += 1
                        report.aliases += 1
                        report.kinds["sound"] = report.kinds.get("sound", 0) + 1
                        continue
                    report.warnings.append(f"{item.key}: no se pudo convertir el audio ({err})")
                if entry.get("trimmed"):
                    report.trimmed += 1
                if item.key.endswith("setting.ini") and not game_info:
                    game_info = parse_setting(data)
                writer.add(entry, data)
                report.kinds[entry["kind"]] = report.kinds.get(entry["kind"], 0) + 1
        game_info.setdefault("engine", "diesel")
        writer.finish(game_info)
    except BaseException:
        writer.abort()
        raise
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    report.entries = len(writer.entries)
    report.dedup_bytes = writer.dedup_bytes
    report.seconds = round(time.time() - started, 2)
    report.output_bytes = os.path.getsize(opts.output)
    if opts.report:
        with open(opts.report, "w", encoding="utf-8") as fh:
            json.dump(report.__dict__, fh, ensure_ascii=False, indent=2)
    return report


def parse_setting(data: bytes) -> dict:
    """Minimal [Init]/[App] reader for the TOC 'game' block (the app shows it in the library)."""
    text = data.decode("utf-8-sig", errors="replace")
    section = ""
    values: Dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith(";") or line.startswith("#"):
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip().lower()
            continue
        if "=" in line:
            k, v = line.split("=", 1)
            values[f"{section}.{k.strip().lower()}"] = v.strip().strip('"')
    info: Dict[str, object] = {}
    if values.get("init.window_name"):
        info["name"] = values["init.window_name"]
    for key, field_name in (("init.screen_width", "width"), ("init.screen_height", "height")):
        try:
            info[field_name] = int(values.get(key, ""))
        except ValueError:
            pass
    if values.get("app.version"):
        info["version"] = values["app.version"]
    if values.get("app.save_path"):
        info["savePath"] = values["app.save_path"]
    return info


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--game-dir", help="carpeta del juego con archivos NPK3 (.npk)")
    src.add_argument("--loose-dir", help="carpeta ya extraída (setting.ini + media/...)")
    ap.add_argument("--npk-key", help="clave AES-256 de los NPK3 (64 hex); o la variable DIESEL_NPK_KEY")
    ap.add_argument("-o", "--output", required=True, help="archivo SQPAK01 de salida (.pak)")
    ap.add_argument("--trim", action="store_true", help="recorta márgenes transparentes sin pérdida (PNG / WebP lossless)")
    ap.add_argument("--transcode-audio", action="store_true", help="convierte .ogg a AAC .m4a (por defecto se conserva Ogg)")
    ap.add_argument("--no-video-transcode", action="store_true", help="no convierte .wmv/.webm/.ogv")
    ap.add_argument("--prefix", choices=("auto", "always", "never"), default="auto",
                    help="cómo añadir 'media/' a los nombres de los NPK3 (por defecto: auto)")
    ap.add_argument("--aes-backend", choices=("cryptography", "pycryptodome", "bcrypt.dll", "CommonCrypto", "pure-python"))
    ap.add_argument("--jobs", type=int, default=0)
    ap.add_argument("--report", help="escribe un informe JSON")
    return ap.parse_args(argv)


def main(argv: Optional[Sequence[str]] = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    args = parse_args(argv)
    key = None
    if args.game_dir:
        text = args.npk_key or os.environ.get("DIESEL_NPK_KEY", "")
        if not text:
            print("error: --game-dir necesita --npk-key (o DIESEL_NPK_KEY)", file=sys.stderr)
            return 2
        try:
            key = parse_key(text)
        except ValueError as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
    opts = BuildOptions(output=args.output, game_dir=args.game_dir, loose_dir=args.loose_dir, npk_key=key,
                        trim=args.trim, transcode_audio=args.transcode_audio,
                        transcode_video=not args.no_video_transcode, prefix_mode=args.prefix, jobs=args.jobs,
                        backend=args.aes_backend, report=args.report)
    try:
        report = build(opts)
    except (ValueError, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    for w in report.warnings:
        warn(w)
    kinds = ", ".join(f"{k}={v}" for k, v in sorted(report.kinds.items()))
    log(f"{opts.output}: {report.entries} entradas ({kinds}), {report.aliases} alias, {report.trimmed} recortadas, "
        f"{report.transcoded} convertidas, {len(report.omitted)} omitidas, {report.dedup_bytes} bytes deduplicados, "
        f"{report.output_bytes} bytes en {report.seconds}s" + (f", AES: {report.aes_backend}" if report.aes_backend else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
