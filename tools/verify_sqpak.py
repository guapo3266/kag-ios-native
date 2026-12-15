#!/usr/bin/env python3
"""Verifies a SQPAK01 archive built by tools/pack_diesel_assets.py.

Checks: header (magic, version, counts), JSON TOC, 64-byte alignment, payload ranges (inside the
data area, aliases/deduplicated entries may share bytes, everything else must not overlap),
``setting.ini`` decodes as UTF-8, scripts carry valid ``SCRP`` / ``0xFAFA`` bytecode signatures,
images match their recorded real format and the entry point ``media/script/main.nut`` exists.

Usage: python tools/verify_sqpak.py game.pak [--json] [--quiet]
Exit code 0 = valid, 1 = errors found, 2 = unreadable file.
"""

from __future__ import annotations

import argparse
import json
import os
import struct
import sys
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


def verify(path: str) -> Result:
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
    return res


def main(argv: Optional[Sequence[str]] = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("pak")
    ap.add_argument("--json", action="store_true", help="salida JSON")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args(argv)
    try:
        res = verify(args.pak)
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
