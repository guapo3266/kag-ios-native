"""Unit tests for tools/pack_diesel_assets.py and tools/verify_sqpak.py
(run: python -m unittest discover -s tools/tests).

NPK3 archives are generated inside the tests with a random key (os.urandom): the repository
contains no keys."""

from __future__ import annotations

import hashlib
import io
import json
import os
import shutil
import struct
import sys
import tempfile
import unittest
import zlib
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)
REPO = os.path.dirname(TOOLS)
sys.path.insert(0, TOOLS)

import pack_diesel_assets as pd  # noqa: E402
import verify_sqpak  # noqa: E402

FIXTURE = os.path.join(REPO, "fixtures", "demo-diesel")

try:
    from compression import zstd as _zstd  # type: ignore

    def zstd_compress(data: bytes) -> bytes:
        return _zstd.compress(data)
except ImportError:  # pragma: no cover - depends on the interpreter
    try:
        import zstandard  # type: ignore

        def zstd_compress(data: bytes) -> bytes:
            return zstandard.ZstdCompressor().compress(data)
    except ImportError:
        zstd_compress = None  # type: ignore


def compress(data: bytes, method: str) -> bytes:
    if method == "stored":
        return data
    if method == "zlib":
        return zlib.compress(data, 9)
    if method == "deflate":
        c = zlib.compressobj(9, zlib.DEFLATED, -15)
        return c.compress(data) + c.flush()
    if method == "zstd":
        return zstd_compress(data)  # type: ignore[misc]
    raise ValueError(method)


def build_npk(path: str, key: bytes, files, segment_size: int = 0, iv: bytes = None, corrupt_sha: str = "") -> None:
    """Writes an NPK3 v1 archive: header, AES-256-CBC TOC, AES-256-CBC segments (header IV)."""
    iv = iv or os.urandom(16)

    def pad16(b: bytes) -> bytes:
        return b + b"\x00" * ((-len(b)) % 16)

    prepared = []
    for name, data, method in files:
        chunks = [data[i:i + segment_size] for i in range(0, len(data), segment_size)] if segment_size else [data]
        if not chunks:
            chunks = [b""]
        segs = []
        for chunk in chunks:
            comp = compress(chunk, method)
            enc = pd.pure_cbc_encrypt(key, iv, pad16(comp)) if comp else b""
            segs.append((enc, len(comp), len(chunk)))
        digest = hashlib.sha256(data).digest()
        if name == corrupt_sha:
            digest = bytes(32 - 1) + b"\x01"
        prepared.append((name.encode("utf-8"), len(data), digest, segs))

    def toc_bytes(offsets):
        out = bytearray()
        k = 0
        for name, size, digest, segs in prepared:
            out += struct.pack("<BH", 0, len(name)) + name + struct.pack("<I", size) + digest + struct.pack("<I", len(segs))
            for enc, comp_len, raw_len in segs:
                out += pd.NPK_SEGMENT.pack(offsets[k], len(enc), comp_len, raw_len)
                k += 1
        return pad16(bytes(out))

    nseg = sum(len(p[3]) for p in prepared)
    toc_len = len(toc_bytes([0] * nseg))
    pos = pd.NPK_HEADER.size + toc_len
    offsets = []
    blobs = []
    for _name, _size, _digest, segs in prepared:
        for enc, _c, _r in segs:
            offsets.append(pos)
            blobs.append(enc)
            pos += len(enc)
    toc = toc_bytes(offsets)
    with open(path, "wb") as fh:
        fh.write(pd.NPK_HEADER.pack(b"NPK3", 1, iv, len(prepared), len(toc)))
        fh.write(pd.pure_cbc_encrypt(key, iv, toc))
        for b in blobs:
            fh.write(b)


def read_pak(path: str):
    with open(path, "rb") as fh:
        data = fh.read()
    magic, version, count, toc_off, toc_len = struct.unpack_from("<8sIIQQ", data)
    toc = json.loads(data[toc_off:toc_off + toc_len])
    entries = {e["key"]: e for e in toc["entries"]}
    return data, toc, entries


def payload(data: bytes, entry: dict) -> bytes:
    return data[entry["offset"]:entry["offset"] + entry["length"]]


class AesTests(unittest.TestCase):
    KEY = bytes(range(32))
    PLAIN = bytes.fromhex("00112233445566778899aabbccddeeff")
    CIPHER = bytes.fromhex("8ea2b7ca516745bfeafc49904b496089")  # FIPS-197 C.3

    def test_fips197_vector_pure_python(self):
        aes = pd.PureAES256(self.KEY)
        self.assertEqual(aes.encrypt_block(self.PLAIN), self.CIPHER)
        self.assertEqual(aes.decrypt_block(self.CIPHER), self.PLAIN)

    def test_sbox_is_the_standard_one(self):
        self.assertEqual(pd._SBOX[0x00], 0x63)
        self.assertEqual(pd._SBOX[0x01], 0x7C)
        self.assertEqual(pd._SBOX[0x53], 0xED)
        self.assertEqual(pd._SBOX[0xFF], 0x16)
        self.assertEqual(sorted(pd._SBOX), list(range(256)))

    def test_cbc_roundtrip_and_best_backend_agree(self):
        key = os.urandom(32)
        iv = os.urandom(16)
        data = os.urandom(16 * 37)
        enc = pd.pure_cbc_encrypt(key, iv, data)
        self.assertEqual(pd.pure_cbc_decrypt(key, iv, enc), data)
        backend = pd.make_backend(key)
        self.assertEqual(backend.decrypt(iv, enc), data)
        if os.name == "nt":
            self.assertIn(backend.name, ("cryptography", "pycryptodome", "bcrypt.dll"))

    def test_parse_key(self):
        hexkey = os.urandom(32).hex()
        self.assertEqual(pd.parse_key(hexkey.upper()), bytes.fromhex(hexkey))
        self.assertEqual(pd.parse_key("0x" + hexkey), bytes.fromhex(hexkey))
        with self.assertRaises(ValueError):
            pd.parse_key("abcd")
        with self.assertRaises(ValueError):
            pd.parse_key("zz" * 32)


class HelperTests(unittest.TestCase):
    def test_normalize_matches_dieselcore(self):
        cases = {
            "Media\\Script\\Main.nut": "media/script/main.nut",
            "./media//image/../image/BG.PNG": "media/image/bg.png",
            "  setting.ini ": "setting.ini",
            "../x/y": "x/y",
            "media/漢字/A.png": "media/漢字/a.png",
            "media/cg/Test３Ｐa.PNG": "media/cg/test３Ｐa.png",
        }
        for raw, want in cases.items():
            self.assertEqual(pd.normalize_key(raw), want, raw)

    def test_logical_name_prefix(self):
        self.assertEqual(pd.logical_name("setting.ini", "system", "auto"), "setting.ini")
        self.assertEqual(pd.logical_name("script/main.nut", "script", "auto"), "media/script/main.nut")
        self.assertEqual(pd.logical_name("Media/cg/a.png", "cg", "auto"), "Media/cg/a.png")
        self.assertEqual(pd.logical_name("bg01.webp", "cg", "auto"), "media/cg/bg01.webp")
        self.assertEqual(pd.logical_name("x/y.png", "cg", "never"), "x/y.png")

    def test_image_sniffing_and_sizes(self):
        with open(os.path.join(FIXTURE, "media", "image", "button.png"), "rb") as fh:
            webp = fh.read()
        self.assertEqual(pd.sniff_image(webp), "webp")
        self.assertEqual(pd.webp_size(webp), (128, 80))
        with open(os.path.join(FIXTURE, "media", "image", "chara.png"), "rb") as fh:
            png = fh.read()
        self.assertEqual(pd.sniff_image(png), "png")
        self.assertEqual(pd.image_size(png, "png"), (200, 300))
        # Lossy VP8 header
        vp8 = b"RIFF" + b"\0" * 4 + b"WEBPVP8 " + b"\0" * 7 + b"\x9d\x01\x2a" + struct.pack("<HH", 320, 240) + b"\0" * 8
        self.assertEqual(pd.webp_size(vp8), (320, 240))
        self.assertEqual(pd.script_format(b"SCRP\x10\0\0\0"), "scrp")
        self.assertEqual(pd.script_format(b"\xfa\xfaRIQS"), "bytecode")
        self.assertEqual(pd.script_format(b"print(1);"), "nut")

    def test_decompress_variants(self):
        raw = b"diesel " * 300
        for method in ("stored", "zlib", "deflate"):
            self.assertEqual(pd.decompress_segment(compress(raw, method), len(raw)), raw, method)
        if zstd_compress:
            self.assertEqual(pd.decompress_segment(compress(raw, "zstd"), len(raw)), raw)


class PackTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="diesel_pack_test_")

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def fixture_files(self):
        out = []
        for dirpath, _dirs, files in os.walk(FIXTURE):
            for name in files:
                full = os.path.join(dirpath, name)
                rel = os.path.relpath(full, FIXTURE).replace(os.sep, "/")
                with open(full, "rb") as fh:
                    out.append((rel, fh.read()))
        return sorted(out)

    def test_loose_fixture_pack_and_verify(self):
        out = os.path.join(self.tmp, "demo.pak")
        rc = pd.main(["--loose-dir", FIXTURE, "-o", out, "--trim"])
        self.assertEqual(rc, 0)
        res = verify_sqpak.verify(out)
        self.assertEqual(res.errors, [])
        data, toc, entries = read_pak(out)
        self.assertEqual(toc["format"], "SQPAK01")
        self.assertEqual(toc["game"]["name"], "Demo Diesel")
        self.assertEqual(toc["game"]["width"], 1024)
        self.assertIn("media/script/main.nut", entries)
        self.assertIn("media/script/system/util.nut", entries)  # key normalised
        self.assertEqual(entries["media/script/system/util.nut"]["sourcePath"], "media/script/system/Util.nut")
        self.assertNotIn("media/shader/blur.cso", entries)        # omitted
        self.assertEqual(entries["media/image/button.png"]["realFormat"], "webp")
        chara = entries["media/image/chara.png"]
        self.assertTrue(chara["trimmed"])
        self.assertEqual((chara["origW"], chara["origH"]), (200, 300))
        self.assertLess(chara["cropW"], 200)
        compiled = entries["media/script/compiled.nut"]
        self.assertEqual(compiled["realFormat"], "scrp")
        body = payload(data, compiled)
        self.assertEqual(body[:4], b"SCRP")
        self.assertEqual(body[16:22], b"\xfa\xfaRIQS")
        for e in toc["entries"]:
            self.assertEqual(e["offset"] % 64, 0, e["key"])
        with open(os.path.join(FIXTURE, "media", "script", "main.nut"), "rb") as fh:
            self.assertEqual(payload(data, entries["media/script/main.nut"]), fh.read())

    def test_trimmed_displacement_map_retains_channels_and_canvas(self):
        folder = os.path.join(self.tmp, "maps")
        shutil.copytree(FIXTURE, folder)
        key = "media/image/map.png"
        image = pd.Image.new("RGBA", (64, 32))
        image.paste((190, 61, 128, 255), (13, 7, 38, 24))
        image.save(os.path.join(folder, key))
        out = os.path.join(self.tmp, "maps.pak")
        self.assertEqual(pd.main(["--loose-dir", folder, "--trim", "-o", out]), 0)
        data, _, entries = read_pak(out)
        entry = entries[key]
        self.assertEqual(tuple(entry[k] for k in ("origW", "origH", "cropX", "cropY", "cropW", "cropH")),
                         (64, 32, 13, 7, 25, 17))
        with pd.Image.open(io.BytesIO(payload(data, entry))) as stored:
            self.assertEqual(stored.convert("RGBA").getpixel((0, 0)), (190, 61, 128, 255))

    def test_multilingual_layout_source_keeps_spaces_tags_and_breaks(self):
        folder = os.path.join(self.tmp, "text")
        shutil.copytree(FIXTURE, folder)
        script = "media/script/main.nut"
        source = 'local t = SQText(); t.print("Ágil  <COLOR=#abcdef>acción</COLOR><br>文字");\r\n'.encode()
        with open(os.path.join(folder, script), "wb") as stream:
            stream.write(source)
        out = os.path.join(self.tmp, "text.pak")
        self.assertEqual(pd.main(["--loose-dir", folder, "-o", out]), 0)
        self.assertEqual(verify_sqpak.verify(out).errors, [])
        data, _, entries = read_pak(out)
        self.assertEqual(payload(data, entries[script]), source)

    def test_npk3_mount_order_patch_and_compression(self):
        key = os.urandom(32)
        game = os.path.join(self.tmp, "game")
        os.makedirs(os.path.join(game, "patch"))
        files = self.fixture_files()
        system = [(n, d, "zlib") for n, d in files if n == "setting.ini"]
        script_method = "zstd" if zstd_compress else "deflate"
        script = [(n, d, script_method) for n, d in files if n.startswith("media/script/")]
        cg = [(n, d, "stored") for n, d in files if n.startswith(("media/image/", "media/rule/"))]
        build_npk(os.path.join(game, "system.npk"), key, system)
        build_npk(os.path.join(game, "script.npk"), key, script, segment_size=128)
        build_npk(os.path.join(game, "cg.npk"), key, cg + [("media/shader/blur.cso", b"x", "stored")])
        build_npk(os.path.join(game, "patch", "b_fix.npk"), key, [("media/data/patched.txt", b"B", "deflate")])
        build_npk(os.path.join(game, "patch", "a_fix.npk"), key,
                  [("media/data/patched.txt", b"A", "zlib"), ("Media/Script/main.nut", b"// patched\nprint(\"p\");\n", "zlib")])
        order = [os.path.relpath(p, game).replace(os.sep, "/") for p in pd.discover_npks(game)]
        self.assertEqual(order, ["system.npk", "script.npk", "cg.npk", "patch/a_fix.npk", "patch/b_fix.npk"])
        out = os.path.join(self.tmp, "npk.pak")
        with mock.patch.dict(os.environ, {"DIESEL_NPK_KEY": key.hex()}):
            rc = pd.main(["--game-dir", game, "-o", out])
        self.assertEqual(rc, 0)
        self.assertEqual(verify_sqpak.verify(out).errors, [])
        data, _toc, entries = read_pak(out)
        self.assertEqual(payload(data, entries["media/data/patched.txt"]), b"B")  # later patch wins
        self.assertEqual(payload(data, entries["media/script/main.nut"]), b"// patched\nprint(\"p\");\n")
        self.assertNotIn("media/shader/blur.cso", entries)
        originals = dict(files)
        for name in ("media/script/compiled.nut", "media/script/system/Util.nut", "media/image/chara.png", "setting.ini"):
            self.assertEqual(payload(data, entries[pd.normalize_key(name)]), originals[name], name)

    def test_npk3_wrong_key_and_bad_hash_fail(self):
        key = os.urandom(32)
        game = os.path.join(self.tmp, "game")
        os.makedirs(game)
        build_npk(os.path.join(game, "script.npk"), key, [("media/script/main.nut", b"x <- 1;\n" * 40, "zlib")])
        out = os.path.join(self.tmp, "bad.pak")
        rc = pd.main(["--game-dir", game, "--npk-key", os.urandom(32).hex(), "-o", out])
        self.assertNotEqual(rc, 0)
        self.assertFalse(os.path.exists(out))
        self.assertFalse(os.path.exists(out + ".partial"))
        build_npk(os.path.join(game, "script.npk"), key, [("media/script/main.nut", b"y", "stored")],
                  corrupt_sha="media/script/main.nut")
        rc = pd.main(["--game-dir", game, "--npk-key", key.hex(), "-o", out])
        self.assertNotEqual(rc, 0)
        self.assertEqual(pd.main(["--game-dir", game, "-o", out]), 2)  # no key
        # Pre-conversion SHA-256 on a .png carrying a valid WebP payload is accepted
        fake_webp = b"RIFF\x18\x00\x00\x00WEBPVP8L\x0c\x00\x00\x00\x2f\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
        build_npk(os.path.join(game, "cg.npk"), key, [("media/cg/img.png", fake_webp, "stored")],
                  corrupt_sha="media/cg/img.png")
        arc = pd.NpkArchive(os.path.join(game, "cg.npk"), pd.make_backend(key))
        self.assertEqual(arc.read(arc.entries[0]), fake_webp)

    def test_movies_are_transcoded_with_alias(self):
        loose = os.path.join(self.tmp, "loose")
        shutil.copytree(FIXTURE, loose)
        os.makedirs(os.path.join(loose, "media", "movie"))
        with open(os.path.join(loose, "media", "movie", "OP.wmv"), "wb") as fh:
            fh.write(b"0&\xb2u" + b"\0" * 64)
        fake_mp4 = b"\0\0\0\x18ftypmp42" + b"\0" * 32
        out = os.path.join(self.tmp, "movie.pak")
        with mock.patch.object(pd, "find_ffmpeg", return_value="ffmpeg"), \
                mock.patch.object(pd, "transcode_movie", return_value=(fake_mp4, "")) as tm:
            rc = pd.main(["--loose-dir", loose, "-o", out])
        self.assertEqual(rc, 0)
        tm.assert_called_once()
        data, _toc, entries = read_pak(out)
        mp4 = entries["media/movie/op.mp4"]
        alias = entries["media/movie/op.wmv"]
        self.assertEqual(mp4["realFormat"], "mp4")
        self.assertTrue(alias["alias"])
        self.assertEqual((alias["offset"], alias["length"]), (mp4["offset"], mp4["length"]))
        self.assertEqual(alias["sourcePath"], "media/movie/OP.wmv")
        self.assertEqual(payload(data, mp4), fake_mp4)
        self.assertEqual(verify_sqpak.verify(out).errors, [])

    def test_movie_without_ffmpeg_is_kept_with_warning(self):
        loose = os.path.join(self.tmp, "loose")
        shutil.copytree(FIXTURE, loose)
        os.makedirs(os.path.join(loose, "media", "movie"))
        with open(os.path.join(loose, "media", "movie", "ed.webm"), "wb") as fh:
            fh.write(b"\x1aE\xdf\xa3" + b"\0" * 16)
        out = os.path.join(self.tmp, "nomovie.pak")
        with mock.patch.object(pd, "find_ffmpeg", return_value=None):
            report = pd.build(pd.BuildOptions(output=out, loose_dir=loose))
        self.assertTrue(any("ffmpeg" in w for w in report.warnings))
        _data, _toc, entries = read_pak(out)
        self.assertEqual(entries["media/movie/ed.webm"]["realFormat"], "webm")

    def test_dedup_shares_payload(self):
        loose = os.path.join(self.tmp, "loose")
        shutil.copytree(FIXTURE, loose)
        shutil.copy(os.path.join(loose, "media", "image", "bg.png"), os.path.join(loose, "media", "image", "bg_copy.png"))
        out = os.path.join(self.tmp, "dedup.pak")
        report = pd.build(pd.BuildOptions(output=out, loose_dir=loose))
        self.assertGreater(report.dedup_bytes, 0)
        _data, _toc, entries = read_pak(out)
        self.assertEqual(entries["media/image/bg.png"]["offset"], entries["media/image/bg_copy.png"]["offset"])
        self.assertEqual(verify_sqpak.verify(out).errors, [])
        strict = verify_sqpak.verify(out, check_payloads=True)
        self.assertEqual(strict.errors, [])
        self.assertEqual(strict.stats["imagePayloadsChecked"], len({
            (e["offset"], e["length"]) for e in entries.values() if e["kind"] == "image"
        }))

    def test_payload_checks_detect_bad_crc_and_out_of_range_chunk(self):
        out = os.path.join(self.tmp, "image.pak")
        pd.build(pd.BuildOptions(output=out, loose_dir=FIXTURE, trim=True))
        self.assertEqual(verify_sqpak.main([out, "--check-payloads", "--quiet"]), 0)
        data, _, entries = read_pak(out)
        image = entries["media/image/chara.png"]
        index = image["offset"] + payload(data, image).index(b"IDAT")
        broken = bytearray(data)
        broken[index + 4] ^= 1
        with open(out, "wb") as fh:
            fh.write(broken)
        self.assertEqual(verify_sqpak.verify(out).errors, [])
        errors = verify_sqpak.verify(out, check_payloads=True).errors
        self.assertTrue(any("CRC" in e and "IDAT" in e for e in errors), errors)
        self.assertEqual(verify_sqpak.main([out, "--check-payloads", "--quiet"]), 1)
        struct.pack_into(">I", broken, index - 4, image["length"])
        with open(out, "wb") as fh:
            fh.write(broken)
        errors = verify_sqpak.verify(out, check_payloads=True).errors
        self.assertTrue(any("fuera del payload" in e for e in errors), errors)

    def test_payload_checks_image_dimensions_and_riff_length(self):
        out = os.path.join(self.tmp, "headers.pak")
        pd.build(pd.BuildOptions(output=out, loose_dir=FIXTURE))
        data, _, entries = read_pak(out)
        webp = entries["media/image/button.png"]
        png = entries["media/image/chara.png"]
        broken = bytearray(data)
        broken[webp["offset"] + 4] ^= 1
        start = png["offset"]
        struct.pack_into(">I", broken, start + 16, 201)
        struct.pack_into(">I", broken, start + 29, zlib.crc32(broken[start + 12:start + 29]))
        with open(out, "wb") as fh:
            fh.write(broken)
        self.assertEqual(verify_sqpak.verify(out).errors, [])
        errors = verify_sqpak.verify(out, check_payloads=True).errors
        self.assertTrue(any("dimensiones" in e for e in errors), errors)
        self.assertTrue(any("RIFF" in e for e in errors), errors)

    def test_payload_dimensions_for_bitmap_jpeg_and_dds(self):
        bmp = bytearray(60)
        bmp[:2] = b"BM"
        struct.pack_into("<Iii", bmp, 14, 40, 9, -7)
        dds = b"DDS " + struct.pack("<IIII", 124, 0, 7, 9) + bytes(108)
        jpg = io.BytesIO()
        pd.Image.new("RGB", (9, 7)).save(jpg, "JPEG")
        for fmt, blob in [("bmp", bmp), ("jpg", jpg.getvalue()), ("dds", dds)]:
            with self.subTest(fmt=fmt):
                result = verify_sqpak._image_dimensions(io.BytesIO(blob), 0, len(blob), fmt, blob[:64])
                self.assertEqual(result, (9, 7))
                with self.assertRaises(ValueError):
                    verify_sqpak._image_dimensions(io.BytesIO(blob), 0, 10, fmt, blob[:10])

    def test_verifier_detects_corruption(self):
        out = os.path.join(self.tmp, "demo.pak")
        pd.build(pd.BuildOptions(output=out, loose_dir=FIXTURE))
        data, toc, entries = read_pak(out)
        # Break the SCRP header of compiled.nut
        e = entries["media/script/compiled.nut"]
        broken = bytearray(data)
        broken[e["offset"] + 16] = 0
        bad = os.path.join(self.tmp, "bad.pak")
        with open(bad, "wb") as fh:
            fh.write(broken)
        errors = verify_sqpak.verify(bad).errors
        self.assertTrue(any("0xFAFA" in x for x in errors), errors)
        # Misaligned entry
        toc["entries"][0]["offset"] += 1
        new_toc = json.dumps(toc).encode("utf-8")
        _m, _v, count, toc_off, _l = struct.unpack_from("<8sIIQQ", data)
        rebuilt = bytearray(data[:toc_off]) + new_toc
        rebuilt[:32] = struct.pack("<8sIIQQ", b"SQPAK01\0", 1, count, toc_off, len(new_toc))
        with open(bad, "wb") as fh:
            fh.write(rebuilt)
        self.assertTrue(any("alineado" in x for x in verify_sqpak.verify(bad).errors))
        self.assertEqual(verify_sqpak.main([bad, "--quiet"]), 1)
        with open(bad, "wb") as fh:
            fh.write(b"KAGPAK01" + b"\0" * 40)
        self.assertTrue(verify_sqpak.verify(bad).errors)

    def test_verifier_scrp_const_trailer(self):
        loose = os.path.join(self.tmp, "loose_const")
        shutil.copytree(FIXTURE, loose)
        # Build a valid SCRP with a constant-table trailer (int + string + null)
        body = b"\xfa\xfaRIQS" + b"\x00" * 24
        const_off = 16 + len(body)
        trailer = bytearray()
        trailer += struct.pack("<I", 3)
        name1 = b"CONST_A\x00"
        trailer += struct.pack("<H", len(name1)) + name1 + struct.pack("<Ii", 0x05000002, 42)
        name2 = b"CONST_B\x00"
        val2 = b"ok"
        trailer += struct.pack("<H", len(name2)) + name2 + struct.pack("<II", 0x08000010, len(val2)) + val2
        name3 = b"CONST_C\x00"
        trailer += struct.pack("<H", len(name3)) + name3 + struct.pack("<I", 0x01000001)
        scrp_ok = b"SCRP" + struct.pack("<III", 16, len(body), const_off) + body + bytes(trailer)
        target = os.path.join(loose, "media", "script", "consts.nut")
        with open(target, "wb") as fh:
            fh.write(scrp_ok)
        pak_ok = os.path.join(self.tmp, "const_ok.pak")
        pd.build(pd.BuildOptions(output=pak_ok, loose_dir=loose))
        self.assertEqual(verify_sqpak.verify(pak_ok).errors, [])
        # Truncated trailer must be rejected
        with open(target, "wb") as fh:
            fh.write(scrp_ok[:-5])
        pak_bad = os.path.join(self.tmp, "const_bad.pak")
        pd.build(pd.BuildOptions(output=pak_bad, loose_dir=loose))
        self.assertTrue(any("SCRP" in e for e in verify_sqpak.verify(pak_bad).errors))


if __name__ == "__main__":
    unittest.main()
