"""Unit tests for tools/pack_assets.py (run: python -m unittest discover -s tools/tests)."""

from __future__ import annotations

import io
import json
import os
import re
import shutil
import sys
import tempfile
import unittest
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.dirname(HERE)
REPO = os.path.dirname(TOOLS)
sys.path.insert(0, TOOLS)

import pack_assets as pa  # noqa: E402
import verify_pak  # noqa: E402

APP_DIR = os.path.join(REPO, "fixtures", "demo-game", "resources", "app")
PATCH_ZIP = os.path.join(REPO, "fixtures", "demo-spanish-patch.zip")


def fake_spanish(texts):
    """Deterministic offline 'translator' that keeps placeholders untouched."""
    table = {
        "Hello": "Hola",
        "System": "Sistema",
        "This is a secondary scene for": "Esta es una escena secundaria para",
        "that must auto-translate to neutral Spanish.": "que debe traducirse automáticamente al español neutro.",
    }
    out = []
    for t in texts:
        s = t
        for en, es in table.items():
            s = s.replace(en, es)
        out.append(s)
    return out


def placeholder_eater(texts):
    """Simulates a translator that destroys placeholders (forces segment fallback)."""
    return [re.sub(r"__KAG_\d+__", "", t) + " (traducido)" for t in texts]


def offline_backend(texts):
    raise OSError("network is unreachable")


class DecodeTests(unittest.TestCase):
    def test_utf8_bom(self):
        text, enc = pa.decode_text("﻿[p]こんにちは".encode("utf-8"))
        self.assertEqual(enc, "utf-8-sig")
        self.assertEqual(pa.normalize_text(text), "[p]こんにちは")

    def test_cp1252_spanish(self):
        raw = "¡Hola! ¿Qué tal? Año, canción, pingüino".encode("cp1252")
        text, enc = pa.decode_text(raw)
        self.assertEqual(enc, "cp1252")
        self.assertEqual(text, "¡Hola! ¿Qué tal? Año, canción, pingüino")
        self.assertNotIn("�", text)

    def test_cp932_japanese(self):
        raw = "こんにちは、世界。[p]テストメッセージです。".encode("cp932")
        text, enc = pa.decode_text(raw)
        self.assertEqual(enc, "cp932")
        self.assertEqual(text, "こんにちは、世界。[p]テストメッセージです。")

    def test_ambiguous_prefers_spanish(self):
        # "¡Sí!" is valid in both CP1252 and CP932 (half-width katakana); Spanish must win.
        raw = "¡Sí! ¿Ya?".encode("cp1252")
        text, enc = pa.decode_text(raw)
        self.assertEqual(text, "¡Sí! ¿Ya?")

    def test_undefined_cp1252_bytes_are_lossless(self):
        raw = b"caf\xe9 \x81\x8d"
        text, _enc = pa.decode_text(raw)
        self.assertNotIn("�", text)
        self.assertTrue(text.startswith("café"))

    def test_crlf_normalised(self):
        self.assertEqual(pa.normalize_text("a\r\nb\rc"), "a\nb\nc")


class MaskTests(unittest.TestCase):
    def test_mask_round_trip(self):
        src = "Hello, [name].[p_]\nUse %item and &f.player.name [font color=\"0xff0000\"]now[resetfont]"
        masked, tokens = pa.mask_kag_tokens(src)
        self.assertNotIn("[", masked)
        self.assertIn("__KAG_0__", masked)
        self.assertEqual(tokens[0], "[name]")
        self.assertIn("\n", tokens)
        self.assertIn("%item", tokens)
        self.assertIn("&f.player.name", tokens)
        restored = pa.unmask_kag_tokens(masked, tokens, masked)
        self.assertEqual(restored, src)

    def test_nested_brackets_are_one_token(self):
        masked, tokens = pa.mask_kag_tokens("A [emb exp=\"f.arr[0]\"] B")
        self.assertEqual(tokens, ['[emb exp="f.arr[0]"]'])
        self.assertEqual(masked, "A __KAG_0__ B")

    def test_spaced_placeholders_are_recovered(self):
        masked, tokens = pa.mask_kag_tokens("Hello, [name].[p_]")
        mangled = "Hola, __ KAG_0 __.__KAG_1__"
        self.assertEqual(pa.unmask_kag_tokens(mangled, tokens, masked), "Hola, [name].[p_]")

    def test_missing_or_moved_trailing_placeholder_rejected(self):
        masked, tokens = pa.mask_kag_tokens("Hello, [name].[p_]")
        self.assertIsNone(pa.unmask_kag_tokens("Hola, __KAG_0__.", tokens, masked))
        self.assertIsNone(pa.unmask_kag_tokens("__KAG_1__ Hola, __KAG_0__.", tokens, masked))
        self.assertIsNone(pa.unmask_kag_tokens("Hola, __KAG_0__ __KAG_0__.__KAG_1__", tokens, masked))

    def test_latam_lexicon_skips_tokens(self):
        tr = pa.Translator(lambda ts: ["Sube al coche __KAG_0__" for _ in ts], pa.TranslationCache(None))
        out = tr.translate_units(['Get in the car [button graphic="coche.png"]'])
        self.assertEqual(out['Get in the car [button graphic="coche.png"]'], 'Sube al auto [button graphic="coche.png"]')


class TranslationPassTests(unittest.TestCase):
    def _texts(self):
        data = os.path.join(APP_DIR, "data", "others", "translate", "assets")
        with open(os.path.join(data, "config.json"), encoding="utf-8") as fh:
            cfg = fh.read()
        with open(os.path.join(data, "demo_dict.json"), encoding="utf-8") as fh:
            dic = fh.read()
        return {"others/translate/assets/config.json": cfg, "others/translate/assets/demo_dict.json": dic}

    def test_translates_only_display_sections(self):
        texts = self._texts()
        original = json.loads(texts["others/translate/assets/demo_dict.json"])
        tr = pa.Translator(fake_spanish, pa.TranslationCache(None))
        report = pa.apply_translation(texts, tr)
        self.assertTrue(report["enabled"])
        dic = json.loads(texts["others/translate/assets/demo_dict.json"])
        self.assertEqual(dic["text"][0]["es-419"], "Hola, [name].[p_]")
        self.assertTrue(dic["text"][1]["es-419"].startswith("Esta es una escena secundaria para [name]"))
        self.assertTrue(dic["text"][1]["es-419"].endswith("[p_]"))
        self.assertEqual(dic["chara"][0]["es-419"], "Sistema")
        for section in ("branch", "eval", "script"):
            self.assertEqual(dic[section], original[section], section)
            for entry in dic[section]:
                self.assertNotIn("es-419", entry)
        cfg = json.loads(texts["others/translate/assets/config.json"])
        self.assertEqual(cfg["translate"]["langs"][:2], ["es-419", "en-US"])

    def test_segment_fallback_preserves_tokens(self):
        texts = self._texts()
        tr = pa.Translator(placeholder_eater, pa.TranslationCache(None))
        pa.apply_translation(texts, tr)
        dic = json.loads(texts["others/translate/assets/demo_dict.json"])
        es = dic["text"][0]["es-419"]
        self.assertEqual(pa.TOKEN_RE.findall(es), ["[name]", "[p_]"])
        self.assertTrue(es.endswith("[p_]"))
        self.assertGreater(tr.stats["segment_fallback"], 0)

    def test_offline_falls_back_to_english(self):
        texts = self._texts()
        tr = pa.Translator(offline_backend, pa.TranslationCache(None), retries=1)
        report = pa.apply_translation(texts, tr)
        self.assertTrue(report["offline"])
        dic = json.loads(texts["others/translate/assets/demo_dict.json"])
        self.assertNotIn("es-419", dic["text"][0])
        cfg = json.loads(texts["others/translate/assets/config.json"])
        self.assertIn("en-US", cfg["translate"]["langs"])

    def test_disk_cache_resumes(self):
        tmp = tempfile.mkdtemp()
        try:
            path = os.path.join(tmp, ".translation_cache.json")
            calls = []

            def counting(texts):
                calls.append(list(texts))
                return fake_spanish(texts)

            pa.apply_translation(self._texts(), pa.Translator(counting, pa.TranslationCache(path)))
            self.assertTrue(os.path.isfile(path))
            first_calls = len(calls)
            texts2 = self._texts()
            pa.apply_translation(texts2, pa.Translator(counting, pa.TranslationCache(path)))
            self.assertEqual(len(calls), first_calls, "second run must be served from the cache")
            dic = json.loads(texts2["others/translate/assets/demo_dict.json"])
            self.assertEqual(dic["text"][0]["es-419"], "Hola, [name].[p_]")
        finally:
            shutil.rmtree(tmp)


class TrimTests(unittest.TestCase):
    def _rows_png(self, w, h, rect):
        x0, y0, x1, y1 = rect
        rows = []
        for y in range(h):
            row = bytearray()
            for x in range(w):
                if x0 <= x < x1 and y0 <= y < y1:
                    row.extend((x % 256, y % 256, 7, 200))
                else:
                    row.extend((0, 0, 0, 0))
            rows.append(bytes(row))
        return pa.encode_png_rgba(w, h, rows)

    def test_trim_bounds(self):
        data = self._rows_png(40, 30, (5, 7, 25, 19))
        payload, info = pa.trim_png(data)
        self.assertEqual((info.orig_w, info.orig_h, info.crop_x, info.crop_y, info.crop_w, info.crop_h), (40, 30, 5, 7, 20, 12))
        self.assertEqual(pa.png_header(payload)[:2], (20, 12))

    def test_fully_transparent_becomes_1x1(self):
        data = self._rows_png(16, 16, (0, 0, 0, 0))
        payload, info = pa.trim_png(data)
        self.assertEqual(payload, pa.TRANSPARENT_1X1_PNG)
        self.assertEqual((info.crop_x, info.crop_y, info.crop_w, info.crop_h), (0, 0, 1, 1))
        self.assertEqual((info.orig_w, info.orig_h), (16, 16))

    def test_zlib_fallback_matches(self):
        data = self._rows_png(24, 20, (3, 4, 10, 18))
        saved = pa.HAVE_PIL
        try:
            pa.HAVE_PIL = False
            payload, info = pa.trim_png(data)
        finally:
            pa.HAVE_PIL = saved
        self.assertEqual((info.crop_x, info.crop_y, info.crop_w, info.crop_h), (3, 4, 7, 14))
        w, h, ch, rows = pa._decode_png_zlib(payload)
        self.assertEqual((w, h, ch), (7, 14, 4))
        self.assertEqual(rows[0][:4], bytes((3, 4, 7, 200)))


class EndToEndTests(unittest.TestCase):
    def test_pack_fixture_with_patch_and_translation(self):
        tmp = tempfile.mkdtemp()
        try:
            out = os.path.join(tmp, "demo.pak")
            report = pa.build(pa.BuildOptions(
                app_dir=APP_DIR, output=out, patch_zip=PATCH_ZIP, translate_es=True,
                translation_cache=os.path.join(tmp, "cache.json"), translator=fake_spanish,
                jobs=1, quiet=True))
            self.assertEqual(report.patched, ["replace scenario/demo/scene1.ks"])
            self.assertEqual(report.encodings["scenario/demo/scene1.ks"], "cp1252")
            errors = verify_pak.verify(
                out, APP_DIR, PATCH_ZIP,
                expect={"scenario/demo/scene1.ks": ["¡Hola, [name]! ¿Qué tal funciona la codificación ANSI en español?[p_]"]},
                check_translation=True, verbose=False)
            self.assertEqual(errors, [])
            reader = verify_pak.PakReader(out)
            base = reader.entries["fgimage/demo/base.png"]
            self.assertEqual((base["origW"], base["origH"], base["cropX"], base["cropY"], base["cropW"], base["cropH"]),
                             (1500, 1600, 500, 200, 500, 1300))
            self.assertEqual(reader.entries["scenario/all/pre/macro_bace.ks"]["realPath"], "scenario/ALL/pre/macro_bace.ks")
            # --app-dir must never be modified
            with open(os.path.join(APP_DIR, "data", "scenario", "demo", "scene1.ks"), "rb") as fh:
                self.assertIn("こんにちは".encode("utf-8"), fh.read())
        finally:
            shutil.rmtree(tmp)

    def test_parallel_image_pool(self):
        tmp = tempfile.mkdtemp()
        try:
            app = os.path.join(tmp, "app")
            shutil.copytree(APP_DIR, app)
            src = os.path.join(app, "data", "fgimage", "demo", "eyes.png")
            for i in range(20):
                shutil.copy(src, os.path.join(app, "data", "fgimage", "demo", f"eyes_{i:02d}.png"))
            out = os.path.join(tmp, "p.pak")
            report = pa.build(pa.BuildOptions(app_dir=app, output=out, jobs=2, quiet=True))
            self.assertGreaterEqual(report.trimmed, 26)
            self.assertEqual(verify_pak.verify(out, app, verbose=False), [])
        finally:
            shutil.rmtree(tmp)

    def test_patch_paths(self):
        self.assertEqual(pa.patch_logical_path("resources/app/data/scenario/a.ks"), "scenario/a.ks")
        self.assertEqual(pa.patch_logical_path("data/image/x.png"), "image/x.png")
        self.assertEqual(pa.patch_logical_path("MyPatch/resources/app/data/bgm/x.ogg"), "bgm/x.ogg")
        self.assertIsNone(pa.patch_logical_path("readme.txt"))
        self.assertEqual(pa.normalize_key("./data/FgImage\\Demo/../demo/Eyes.PNG"), "fgimage/demo/eyes.png")


if __name__ == "__main__":
    unittest.main()
