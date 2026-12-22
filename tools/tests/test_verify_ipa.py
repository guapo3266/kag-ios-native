"""Synthetic IPA metadata and headers only. No Apple SDK or real game is needed."""

import hashlib
import io
import plistlib
import struct
import sys
import tempfile
import unittest
import zipfile
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import verify_ipa as ipa


def binary(kind=2, platform=2, cpu=0x0100000C, minimum=16):
    commands = struct.pack("<2I", 0x1B, 24) + bytes(16)
    commands += struct.pack("<8I", 0x32, 32, platform, minimum << 16, 18 << 16, 1, 3, 0)
    return struct.pack("<8I", 0xFEEDFACF, cpu, 0, kind, 2, len(commands), 0, 0) + commands


class VerifyIPATests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "prueba local.ipa"
        self.info = {
            "CFBundleIdentifier": "com.kagengine.nativeios",
            "CFBundleExecutable": "KAGNativeiOS",
            "MinimumOSVersion": "16.0",
            "UIDeviceFamily": [1, 2],
            "UISupportedInterfaceOrientations": [
                "UIInterfaceOrientationLandscapeLeft", "UIInterfaceOrientationLandscapeRight"
            ],
        }

    def write(self, app=binary(), core=binary(kind=6), info=None, settings=ipa.CONTAINER_SETTINGS):
        if info is None:
            info = plistlib.dumps(self.info, fmt=plistlib.FMT_BINARY)
        with zipfile.ZipFile(self.path, "w") as archive:
            archive.writestr(ipa.APP + "Info.plist", info)
            archive.writestr(ipa.APP + "KAGNativeiOS", app)
            if core is not None:
                archive.writestr(ipa.CORE, core)
            if settings is not None:
                archive.writestr(ipa.APP + "LCAppInfo.plist", plistlib.dumps(settings))
            archive.writestr(ipa.APP + "sample", b"check-me")

    def test_valid_binary_and_xml_info_print_sha256_without_extraction(self):
        for info in (None, plistlib.dumps(self.info)):
            self.write(info=info)
            result = io.StringIO()
            with redirect_stdout(result):
                self.assertEqual(ipa.main([str(self.path)]), 0)
            self.assertIn(hashlib.sha256(self.path.read_bytes()).hexdigest(), result.getvalue())
            self.assertEqual(list(self.path.parent.iterdir()), [self.path])

    def test_reject_invalid_iphone_metadata(self):
        for key, value in (
            ("CFBundleIdentifier", "com.example.other"),
            ("CFBundleExecutable", "Other"),
            ("MinimumOSVersion", "16.1"),
            ("MinimumOSVersion", "invalid"),
            ("UIDeviceFamily", [2]),
            ("CFBundleSupportedPlatforms", ["iPhoneSimulator"]),
            ("UISupportedInterfaceOrientations", ["UIInterfaceOrientationLandscapeLeft"]),
            ("UISupportedInterfaceOrientations~iphone", ["UIInterfaceOrientationPortrait"]),
        ):
            with self.subTest(key=key, value=value):
                self.write(info=plistlib.dumps({**self.info, key: value}))
                with self.assertRaises(ValueError):
                    ipa.verify(self.path)

    def test_reject_missing_or_changed_container_settings(self):
        for settings in (None, {}, {**ipa.CONTAINER_SETTINGS, "LCOrientationLock": 2}):
            with self.subTest(settings=settings):
                self.write(settings=settings)
                with self.assertRaises(ValueError):
                    ipa.verify(self.path)

    def test_reject_simulator_wrong_architecture_and_malformed_builds(self):
        for options in (dict(core=None), dict(core=binary(kind=6, platform=7)),
                        dict(app=binary(platform=7)), dict(app=binary(cpu=0x01000007)),
                        dict(core=binary(kind=6, minimum=17)), dict(app=binary(kind=6)),
                        dict(app=binary()[:-3]), dict(core=b""), dict(info=b"bad plist")):
            with self.subTest(options=options):
                self.write(**options)
                with self.assertRaises(ValueError):
                    ipa.verify(self.path)

    def test_reject_multiple_app_bundles(self):
        self.write()
        with zipfile.ZipFile(self.path, "a") as archive:
            archive.writestr("Payload/Other.app/Info.plist", b"other")
        with self.assertRaisesRegex(ValueError, "una sola aplicación"):
            ipa.verify(self.path)

    def test_reject_bad_crc_even_on_unrelated_resource_and_return_error(self):
        self.write()
        self.path.write_bytes(self.path.read_bytes().replace(b"check-me", b"bad-data"))
        result = io.StringIO()
        with redirect_stderr(result):
            self.assertEqual(ipa.main([str(self.path)]), 1)
        self.assertIn("CRC", result.getvalue())


if __name__ == "__main__":
    unittest.main()
