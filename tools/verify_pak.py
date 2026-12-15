#!/usr/bin/env python3
"""Independent verifier for KAGPAK01 containers produced by tools/pack_assets.py.

Checks performed:
  * 32-byte header (magic, version, entry count, TOC offset/size inside the file)
  * TOC JSON structure, 64-byte payload alignment, payload bounds
  * every text payload is strict BOM-less UTF-8 without U+FFFD
  * optional expected substrings (e.g. Spanish CP1252 patch text)
  * every trimmed PNG decodes to (cropW, cropH) and, when --app-dir is given, reconstructs the
    original full canvas pixel-for-pixel (alpha everywhere, RGB wherever alpha > 0)
  * optional translation dictionary invariants (es-419 present for text/chara/graphic/hint, branch/eval/script
    untouched)

Exit status is 0 when every check passes, 1 otherwise.
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import struct
import sys
from typing import BinaryIO, Dict, List, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pack_assets as pa  # noqa: E402

try:
    from PIL import Image  # type: ignore
except Exception:  # pragma: no cover
    Image = None  # type: ignore


class PakReader:
    def __init__(self, path: str):
        self.path = path
        self.size = os.path.getsize(path)
        with open(path, "rb") as fh:
            header = fh.read(pa.HEADER_SIZE)
            if len(header) != pa.HEADER_SIZE:
                raise ValueError("file shorter than the 32-byte header")
            self.magic, self.version, self.count, self.toc_offset, self.toc_size = pa.HEADER_STRUCT.unpack(header)
            if self.toc_offset + self.toc_size > self.size:
                raise ValueError("TOC lies outside the file")
            fh.seek(self.toc_offset)
            self.toc = json.loads(fh.read(self.toc_size).decode("utf-8"))
        self.entries: Dict[str, dict] = self.toc["entries"]

    def read(self, key: str) -> bytes:
        entry = self.entries[key]
        with open(self.path, "rb") as fh:
            fh.seek(entry["offset"])
            return fh.read(entry["length"])


def _compare_crop(src: bytes, data: bytes, ow: int, oh: int, cx: int, cy: int, cw: int, ch: int) -> Optional[str]:
    """Check alpha outside the crop and compare visible pixels inside it."""
    with Image.open(io.BytesIO(src)) as orig_im, Image.open(io.BytesIO(data)) as crop_im:
        if orig_im.size != (ow, oh):
            return f"TOC orig size {ow}x{oh} != source {orig_im.size}"
        orig = orig_im if orig_im.mode == "RGBA" else orig_im.convert("RGBA")
        bounds = orig.getbbox()
        if bounds and (bounds[0] < cx or bounds[1] < cy or bounds[2] > cx + cw or bounds[3] > cy + ch):
            return "alpha channel differs after reconstruction"
        # A transparent canvas would be identical outside the crop. Compare
        # just the stored rectangle in C, and only scan pixels on a mismatch.
        before = orig.crop((cx, cy, cx + cw, cy + ch)).tobytes()
        after = crop_im.convert("RGBA").tobytes()
        if before != after:
            if before[3::4] != after[3::4]:
                return "alpha channel differs after reconstruction"
            for i in range(0, len(before), 4):
                if before[i + 3] and before[i:i + 4] != after[i:i + 4]:
                    y, x = divmod(i // 4, cw)
                    return f"visible pixel {(y + cy) * ow + x + cx} differs after reconstruction"
    return None


def verify(pak_path: str, app_dir: Optional[str] = None, patch_zip: Optional[str] = None,
           expect: Optional[Dict[str, List[str]]] = None, check_translation: bool = False,
           verbose: bool = True) -> List[str]:
    try:
        pak = PakReader(pak_path)
    except Exception as exc:
        return [f"cannot read container: {exc}"]
    with open(pak_path, "rb") as stream:
        return _verify(pak, stream, app_dir, patch_zip, expect, check_translation, verbose)


def _verify(pak: PakReader, stream: BinaryIO, app_dir: Optional[str], patch_zip: Optional[str],
            expect: Optional[Dict[str, List[str]]], check_translation: bool, verbose: bool) -> List[str]:
    errors: List[str] = []
    say = print if verbose else (lambda *a, **k: None)
    if pak.magic != pa.PAK_MAGIC:
        errors.append(f"bad magic {pak.magic!r}")
    if pak.version != pa.PAK_VERSION:
        errors.append(f"unexpected version {pak.version}")
    if pak.count != len(pak.entries):
        errors.append(f"header entry count {pak.count} != TOC entries {len(pak.entries)}")
    if pak.toc.get("format") != "KAGPAK01":
        errors.append("TOC format field is not KAGPAK01")
    say(f"header: magic={pak.magic.decode()} version={pak.version} entries={pak.count} "
        f"toc_offset={pak.toc_offset} toc_size={pak.toc_size} file_size={pak.size}")

    text_count = 0
    png_checked = 0
    sources = None
    verified_crops = set()

    def source_bytes(logical: str) -> Optional[bytes]:
        # Index the source tree once instead of walking it for each sprite.
        nonlocal sources
        if sources is None:
            sources = pa.stage_app_dir(pa.resolve_data_dir(app_dir)) if app_dir else {}
            if patch_zip:
                pa.overlay_patch_zip(sources, patch_zip)
        staged = sources.get(pa.normalize_key(logical))
        return staged.source.read() if staged else None

    for key, entry in sorted(pak.entries.items()):
        if key != pa.normalize_key(key):
            errors.append(f"{key}: TOC key is not normalised")
        off, length = entry.get("offset"), entry.get("length")
        if not isinstance(off, int) or not isinstance(length, int):
            errors.append(f"{key}: missing offset/length")
            continue
        if off % pa.ALIGNMENT:
            errors.append(f"{key}: payload offset {off} is not {pa.ALIGNMENT}-byte aligned")
        if off < pa.HEADER_SIZE or length < 0 or off + length > pak.toc_offset:
            errors.append(f"{key}: payload [{off}, {off + length}) outside the payload area")
            continue
        for required in ("kind", "realPath"):
            if required not in entry:
                errors.append(f"{key}: missing '{required}'")
        ext = os.path.splitext(key)[1]
        is_text = ext in pa.TEXT_EXTENSIONS
        is_image = entry.get("kind") == "image" and "cropW" in entry
        if not is_text and not is_image:
            continue
        # Only the 33-byte PNG header is needed unless reconstructing pixels.
        check_pixels = (app_dir or patch_zip) and Image is not None and entry.get("trimmed")
        stream.seek(off)
        data = stream.read(length if is_text or check_pixels else min(length, 33))
        if is_text:
            text_count += 1
            if data.startswith(b"\xef\xbb\xbf"):
                errors.append(f"{key}: UTF-8 BOM was not stripped")
            try:
                text = data.decode("utf-8")
            except UnicodeDecodeError as exc:
                errors.append(f"{key}: not valid UTF-8 ({exc})")
                continue
            if "�" in text:
                errors.append(f"{key}: contains U+FFFD replacement characters")
            if "\r" in text:
                errors.append(f"{key}: CR line endings were not normalised")
        if is_image and data.startswith(pa.PNG_SIGNATURE):
            hdr = pa.png_header(data)
            if not hdr:
                errors.append(f"{key}: invalid PNG header")
                continue
            w, h = hdr[0], hdr[1]
            ow, oh, cx, cy, cw, ch = (entry[k] for k in ("origW", "origH", "cropX", "cropY", "cropW", "cropH"))
            if (w, h) != (cw, ch):
                errors.append(f"{key}: PNG is {w}x{h} but TOC crop is {cw}x{ch}")
                continue
            if cx < 0 or cy < 0 or cx + cw > ow or cy + ch > oh:
                errors.append(f"{key}: crop rect ({cx},{cy},{cw},{ch}) exceeds original {ow}x{oh}")
                continue
            if check_pixels:
                src = source_bytes(entry["realPath"])
                if src is None:
                    errors.append(f"{key}: original source not found for pixel comparison")
                    continue
                # Repeated payloads may have different placements or originals.
                identity = (off, length, ow, oh, cx, cy, cw, ch, hashlib.sha256(src).digest())
                if identity not in verified_crops:
                    error = _compare_crop(src, data, ow, oh, cx, cy, cw, ch)
                    if error:
                        errors.append(f"{key}: {error}")
                        continue
                    verified_crops.add(identity)
                png_checked += 1
                say(f"  png {key}: orig {ow}x{oh} -> crop ({cx},{cy}) {cw}x{ch} "
                    f"({100.0 * (1 - (cw * ch) / float(ow * oh)):.1f}% fewer texels) lossless OK")

    for key, needles in (expect or {}).items():
        nkey = pa.normalize_key(key)
        if nkey not in pak.entries:
            errors.append(f"expected entry {key} missing")
            continue
        text = pak.read(nkey).decode("utf-8", "replace")
        for needle in needles:
            if needle not in text:
                errors.append(f"{key}: expected text {needle!r} not found")
            else:
                say(f"  text {key}: found {needle!r}")

    if check_translation:
        cfg_key = "others/translate/assets/config.json"
        if cfg_key not in pak.entries:
            errors.append("translation: config.json missing")
        else:
            cfg = json.loads(pak.read(cfg_key).decode("utf-8"))
            langs = cfg.get("translate", {}).get("langs", [])
            if langs[:2] != ["es-419", "en-US"]:
                errors.append(f"translation: langs should start with es-419, en-US (got {langs})")
            dict_key = pa.normalize_key("others/translate/assets/" + cfg["translate"]["file"])
            dictionary = json.loads(pak.read(dict_key).decode("utf-8"))
            for section in pa.TRANSLATABLE_SECTIONS:
                for entry in dictionary.get(section) or []:
                    if entry.get("en-US") and not entry.get("es-419"):
                        errors.append(f"translation: {section} entry {entry['key']!r} has no es-419")
                    # Tags, %params, &expressions and line breaks must all survive; inside tags only
                    # the human text of tx1/tx2/tx/text/hint attributes may differ.
                    en_tokens = sorted(pa.tag_skeleton(t) for t in pa.kag_tokens(entry.get("en-US") or ""))
                    es_tokens = sorted(pa.tag_skeleton(t) for t in pa.kag_tokens(entry.get("es-419") or ""))
                    if entry.get("es-419") and en_tokens != es_tokens:
                        errors.append(f"translation: KAG tokens changed in {entry['key']!r}")
            if app_dir:
                orig_dict = source_bytes("others/translate/assets/" + cfg["translate"]["file"])
                if orig_dict is not None:
                    original = json.loads(pa.normalize_text(pa.decode_text(orig_dict)[0]))
                    for section in pa.PROTECTED_SECTIONS:
                        if (original.get(section) or []) != (dictionary.get(section) or []):
                            errors.append(f"translation: protected section '{section}' was modified")
            say(f"  translation dictionary {dict_key}: langs={langs}")

    say(f"checked {len(pak.entries)} entries, {text_count} UTF-8 text payloads, {png_checked} trimmed PNGs reconstructed")
    return errors


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description="Verify a KAGPAK01 container.")
    p.add_argument("pak")
    p.add_argument("--app-dir", help="original resources/app for lossless PNG reconstruction checks")
    p.add_argument("--patch-zip", help="patch zip used when packing (for source lookup)")
    p.add_argument("--expect", action="append", default=[], metavar="PATH=TEXT",
                   help="require TEXT inside the UTF-8 payload PATH (repeatable)")
    p.add_argument("--check-translation", action="store_true", help="validate the es-419 dictionary invariants")
    args = p.parse_args(argv)
    expect: Dict[str, List[str]] = {}
    for item in args.expect:
        path, _, needle = item.partition("=")
        expect.setdefault(path, []).append(needle)
    errors = verify(args.pak, args.app_dir, args.patch_zip, expect, args.check_translation)
    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1
    print("OK: KAGPAK01 container verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
