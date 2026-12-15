#!/usr/bin/env python3
"""Verifies a SQPAK01 archive built by tools/pack_diesel_assets.py.

Checks: header (magic, version, counts), JSON TOC, 64-byte alignment, payload ranges (inside the
data area, aliases/deduplicated entries may share bytes, everything else must not overlap),
``setting.ini`` decodes as UTF-8, scripts carry valid ``SCRP`` / ``0xFAFA`` bytecode signatures,
images match their recorded real format and the entry point ``media/script/main.nut`` exists.

Usage: python tools/verify_sqpak.py game.pak [--check-payloads] [--json] [--quiet]
Exit code 0 = valid, 1 = errors found, 2 = unreadable file.
"""

from __future__ import annotations

import argparse
import json
import os
import struct
import sys
import zlib
from typing import Dict, List, Optional, Sequence

HEADER = struct.Struct("<8sIIQQ")
MAGIC = b"SQPAK01\x00"
ALIGNMENT = 64
IMAGE_MAGIC = {
    "png": lambda b: b[:8] == b"\x89PNG\r\n\x1a\n",
    "webp": lambda b: b[:4] == b"RIFF" and b[8:12] == b"WEBP",
    "jpg": lambda b: b[:3] == b"\xff\xd8\xff",
    "bmp": lambda b: b[:2] == b"BM",
    "dds": lambda b: b[:4] == b"DDS ",
}


class Result:
    def __init__(self) -> None:
        self.errors: List[str] = []
        self.warnings: List[str] = []
        self.stats: Dict[str, object] = {}

    def error(self, msg: str) -> None:
        self.errors.append(msg)

    def warn(self, msg: str) -> None:
        self.warnings.append(msg)


def _verify_scrp_const_trailer(blob: bytes, const_off: int) -> Optional[str]:
    """Validates the optional SCRP constant-table trailer starting at ``const_off``."""
    size = len(blob)
    if const_off == size:
        return None
    if const_off + 4 > size:
        return "tabla de constantes SCRP truncada"
    pos = const_off
    (count,) = struct.unpack_from("<I", blob, pos)
    pos += 4
    for i in range(count):
        if pos + 2 > size:
            return f"constante SCRP #{i} truncada (nombre)"
        (nlen,) = struct.unpack_from("<H", blob, pos)
        pos += 2 + nlen
        if pos + 4 > size:
            return f"constante SCRP #{i} truncada (tipo)"
        (tag,) = struct.unpack_from("<I", blob, pos)
        pos += 4
        if tag == 0x01000001:  # OT_NULL
            continue
        elif tag in (0x05000002, 0x05000004):  # OT_INTEGER / OT_FLOAT
            if pos + 4 > size:
                return f"constante SCRP #{i} truncada (valor)"
            pos += 4
        elif tag == 0x08000010:  # OT_STRING
            if pos + 4 > size:
                return f"constante SCRP #{i} truncada (longitud cadena)"
            (slen,) = struct.unpack_from("<I", blob, pos)
            pos += 4 + slen
            if pos > size:
                return f"constante SCRP #{i} truncada (cadena)"
        else:
            return f"tipo de constante SCRP desconocido: 0x{tag:08x}"
    return None


def _read(fh, offset: int, length: int) -> bytes:
    fh.seek(offset)
    return fh.read(length)


def _png_dimensions(fh, offset: int, length: int) -> tuple[int, int]:
    """Check each chunk inside this entry, streaming even very large IDATs."""
    pos = 8
    dimensions = None
    image_bytes = 0
    while pos + 12 <= length:
        size, tag = struct.unpack(">I4s", _read(fh, offset + pos, 8))
        if size > length - pos - 12:
            raise ValueError("chunk PNG fuera del payload")
        if tag == b"IHDR":
            if pos != 8 or size != 13:
                raise ValueError("IHDR de PNG inválido")
            dimensions = struct.unpack(">II", _read(fh, offset + pos + 8, 8))
        elif dimensions is None:
            raise ValueError("falta IHDR inicial de PNG")
        if tag == b"IDAT":
            image_bytes += size
        crc = zlib.crc32(tag)
        pos += 8
        remaining = size
        while remaining:
            chunk = _read(fh, offset + pos, min(remaining, 65536))
            if not chunk:
                raise ValueError("datos PNG truncados")
            crc = zlib.crc32(chunk, crc)
            remaining -= len(chunk)
            pos += len(chunk)
        if crc != struct.unpack(">I", _read(fh, offset + pos, 4))[0]:
            raise ValueError(f"CRC de PNG incorrecto en {tag!r}")
        pos += 4
        if tag == b"IEND":
            if size or not image_bytes or pos != length:
                raise ValueError("fin de PNG inválido o sin datos")
            return dimensions
    raise ValueError("falta IEND de PNG")


def _image_dimensions(fh, offset: int, length: int, fmt: str, head: bytes) -> tuple[int, int]:
    if fmt == "png":
        return _png_dimensions(fh, offset, length)
    if fmt == "webp" and length >= 25:
        if int.from_bytes(head[4:8], "little") + 8 != length:
            raise ValueError("longitud RIFF de WebP incoherente")
        chunk = head[12:16]
        size = int.from_bytes(head[16:20], "little")
        if size + 20 > length:
            raise ValueError("chunk WebP truncado")
        if chunk == b"VP8X" and size == 10:
            return 1 + int.from_bytes(head[24:27], "little"), 1 + int.from_bytes(head[27:30], "little")
        if chunk == b"VP8L" and size >= 5 and head[20] == 0x2F:
            bits = int.from_bytes(head[21:25], "little")
            return 1 + (bits & 0x3FFF), 1 + ((bits >> 14) & 0x3FFF)
        if chunk == b"VP8 " and size >= 10 and head[23:26] == b"\x9d\x01\x2a":
            w, h = struct.unpack_from("<HH", head, 26)
            return w & 0x3FFF, h & 0x3FFF
    if fmt == "jpg":
        pos = 2
        while pos + 4 <= length:
            prefix, marker, size = struct.unpack(">BBH", _read(fh, offset + pos, 4))
            if prefix != 0xFF or marker in (0xDA, 0xD9):
                break
            if marker == 0xFF:
                pos += 1
                continue
            if marker == 1 or 0xD0 <= marker <= 0xD7:
                pos += 2
                continue
            if size < 2 or pos + 2 + size > length:
                break
            if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC) and size >= 8:
                h, w = struct.unpack(">HH", _read(fh, offset + pos + 5, 4))
                return w, h
            pos += 2 + size
    if fmt == "bmp" and length >= 26:
        dib = int.from_bytes(head[14:18], "little")
        if dib == 12:
            return struct.unpack_from("<HH", head, 18)
        if 40 <= dib <= length - 14:
            w, h = struct.unpack_from("<ii", head, 18)
            return w, abs(h)
    if fmt == "dds" and length >= 128 and int.from_bytes(head[4:8], "little") == 124:
        h, w = struct.unpack_from("<II", head, 12)
        return w, h
    raise ValueError(f"cabecera de imagen inválida o no admitida ({fmt})")


def verify(path: str, *, check_payloads: bool = False) -> Result:
    res = Result()
    size = os.path.getsize(path)
    with open(path, "rb") as fh:
        head = fh.read(HEADER.size)
        if len(head) < HEADER.size:
            res.error("archivo más corto que la cabecera")
            return res
        magic, version, count, toc_off, toc_len = HEADER.unpack(head)
        if magic != MAGIC:
            res.error(f"magic inválido: {magic!r}")
            return res
        if version != 1:
            res.error(f"versión no soportada: {version}")
        if toc_off < HEADER.size or toc_off + toc_len != size:
            res.error(f"TOC fuera de rango (offset {toc_off}, tamaño {toc_len}, archivo {size})")
            return res
        try:
            toc = json.loads(_read(fh, toc_off, toc_len).decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as exc:
            res.error(f"TOC JSON inválido: {exc}")
            return res
        if toc.get("format") != "SQPAK01":
            res.error("el TOC no declara format=SQPAK01")
        entries = toc.get("entries")
        if not isinstance(entries, list):
            res.error("el TOC no tiene lista 'entries'")
            return res
        if len(entries) != count:
            res.error(f"la cabecera dice {count} entradas y el TOC tiene {len(entries)}")
        keys = set()
        ranges: Dict[int, int] = {}
        kinds: Dict[str, int] = {}
        aliases = 0
        checked = {}
        for e in entries:
            key = e.get("key", "")
            off = e.get("offset", -1)
            length = e.get("length", -1)
            if not key or any("A" <= c <= "Z" for c in key) or "\\" in key:
                res.error(f"clave no normalizada: {key!r}")
            if key in keys:
                res.error(f"clave duplicada: {key}")
            keys.add(key)
            if not isinstance(off, int) or not isinstance(length, int) or off < 0 or length < 0:
                res.error(f"{key}: offset/longitud inválidos")
                continue
            if length and off % ALIGNMENT:
                res.error(f"{key}: offset {off} no alineado a {ALIGNMENT}")
            if length and (off < HEADER.size or off + length > toc_off):
                res.error(f"{key}: datos fuera del área de payload")
                continue
            if e.get("alias"):
                aliases += 1
            elif length:
                prev = ranges.get(off)
                if prev is not None and prev != length:
                    res.error(f"{key}: comparte offset con otra entrada de distinto tamaño")
                ranges[off] = length
            kind = e.get("kind", "")
            kinds[kind] = kinds.get(kind, 0) + 1
            real = e.get("realFormat", "")
            head = _read(fh, off, min(length, 64)) if length else b""
            if kind == "script":
                if real == "scrp":
                    if head[:4] != b"SCRP" or len(head) < 18:
                        res.error(f"{key}: realFormat=scrp sin cabecera SCRP")
                    else:
                        body_off, body_size, const_off = struct.unpack_from("<III", head, 4)
                        if body_off != 16 or body_off + body_size != const_off or const_off > length:
                            res.error(f"{key}: cabecera SCRP incoherente ({body_off}, {body_size}, {const_off}, {length})")
                        elif head[16:18] != b"\xfa\xfa":
                            res.error(f"{key}: el cuerpo SCRP no empieza por 0xFAFA")
                        else:
                            if head[18:22] != b"RIQS":
                                res.warn(f"{key}: bytecode sin marca RIQS")
                            if const_off < length:
                                err = _verify_scrp_const_trailer(_read(fh, off, length), const_off)
                                if err:
                                    res.error(f"{key}: {err}")
                elif real == "bytecode":
                    if head[:2] != b"\xfa\xfa":
                        res.error(f"{key}: bytecode sin firma 0xFAFA")
                else:
                    try:
                        _read(fh, off, length).decode("utf-8")
                    except UnicodeDecodeError:
                        res.warn(f"{key}: script de texto no UTF-8")
            elif kind == "image":
                check = IMAGE_MAGIC.get(real)
                if check and not check(head):
                    res.error(f"{key}: el contenido no es {real}")
                ow, oh = e.get("origW", 0), e.get("origH", 0)
                cw, ch = e.get("cropW", ow), e.get("cropH", oh)
                cx, cy = e.get("cropX", 0), e.get("cropY", 0)
                if ow and (cx < 0 or cy < 0 or cx + cw > ow or cy + ch > oh):
                    res.error(f"{key}: recorte fuera de la imagen original")
                if check_payloads and (not check or check(head)):
                    identity = (off, length, real)
                    try:
                        if identity not in checked:
                            checked[identity] = _image_dimensions(fh, off, length, real, head)
                        width, height = checked[identity]
                        if not width or not height or (cw and width != cw) or (ch and height != ch):
                            res.error(f"{key}: dimensiones del payload {width}x{height} incompatibles con el TOC")
                    except (ValueError, struct.error) as exc:
                        res.error(f"{key}: {exc}")
        # Non-alias payloads must not overlap.
        last_end = 0
        for off in sorted(ranges):
            if off < last_end:
                res.error(f"payloads solapados cerca del offset {off}")
                break
            last_end = off + ranges[off]
        setting = next((e for e in entries if e.get("key", "").endswith("setting.ini")), None)
        if setting is None:
            res.warn("no hay setting.ini (se usarán los valores por defecto 1024x576)")
        else:
            raw = _read(fh, setting["offset"], setting["length"])
            try:
                raw.decode("utf-8-sig")
            except UnicodeDecodeError:
                res.error("setting.ini no es UTF-8")
        if "media/script/main.nut" not in keys:
            res.error("falta media/script/main.nut (punto de entrada)")
        if any(k.endswith(".cso") for k in keys):
            res.warn("contiene shaders .cso (no se usan en iOS)")
        res.stats = {"entries": len(entries), "aliases": aliases, "kinds": kinds, "bytes": size,
                     "game": toc.get("game", {})}
        if check_payloads:
            res.stats["imagePayloadsChecked"] = len(checked)
    return res


def main(argv: Optional[Sequence[str]] = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("pak")
    ap.add_argument("--json", action="store_true", help="salida JSON")
    ap.add_argument("--quiet", action="store_true")
    ap.add_argument("--check-payloads", action="store_true",
                    help="verifica CRC de cada chunk PNG y cabeceras y dimensiones de imágenes")
    args = ap.parse_args(argv)
    try:
        res = verify(args.pak, check_payloads=args.check_payloads)
    except OSError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps({"ok": not res.errors, "errors": res.errors, "warnings": res.warnings, "stats": res.stats},
                         ensure_ascii=False, indent=2))
    elif not args.quiet:
        for w in res.warnings:
            print(f"AVISO: {w}")
        for e in res.errors:
            print(f"ERROR: {e}")
        status = "OK" if not res.errors else f"{len(res.errors)} errores"
        print(f"{args.pak}: {status} - {res.stats.get('entries', 0)} entradas, {res.stats.get('aliases', 0)} alias, "
              f"tipos {res.stats.get('kinds', {})}")
    return 0 if not res.errors else 1


if __name__ == "__main__":
    sys.exit(main())
