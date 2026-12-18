"""Exercise the same local files and CLI used to prepare release builds."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts/gate"))
from gatelib import release_notes as notes  # noqa: E402


class ReleaseNotesTests(unittest.TestCase):
    def setUp(self):
        version, build = notes.project_version((ROOT / "project.yml").read_text(encoding="utf-8"))
        path = ROOT / notes.path_for(version, build)
        self.doc = notes.validate(path.read_text(encoding="utf-8"), version, build)

    def cli(self, *args):
        return subprocess.run([sys.executable, "-I", str(ROOT / "scripts/release_notes.py"), *args],
                              text=True, capture_output=True)

    def test_platform_specific_item_and_testing_instructions_never_leak(self):
        change = {"id": "remote-only", "platforms": ["TV_OS"], "kind": "feature",
                  "text": {lang: ["Remote shortcut", "Press the remote twice."] for lang in notes.LOCALES}}
        self.doc["changes"].append(change)
        store = notes.localized_text(self.doc, for_testing=False)
        beta = notes.localized_text(self.doc, for_testing=True)
        for platform in notes.PLATFORMS:
            public = notes.app_payload(self.doc, platform)
            self.assertNotIn("test", public)
            self.assertNotIn("previousBuild", public)
            self.assertEqual(len(beta[platform]), 16)
            for lang, (locale, heading) in notes.LOCALES.items():
                body = store[platform][locale]
                self.assertEqual("Remote shortcut" in body, platform == "TV_OS")
                self.assertEqual(body, notes.public_text(public["locales"][lang]))
                prompt = self.doc["test"][platform][lang]
                self.assertNotIn(prompt, body)
                self.assertEqual(beta[platform][locale], f"{body}\n\n{heading}\n{prompt}")

    def test_single_platform_readback_catches_missing_and_changed_localizations(self):
        expected = notes.localized_text(self.doc, for_testing=True)
        rows = [{"type": "betaBuildLocalizations", "attributes": {"locale": locale, "whatsNew": text}}
                for locale, text in expected["IOS"].items()]
        notes.verify_testflight(expected, {"data": rows}, "IOS")
        changed, missing = rows[0]["attributes"], rows.pop()["attributes"]
        changed["whatsNew"] = "Old notes"
        with self.assertRaises(ValueError) as caught:
            notes.verify_testflight(expected, {"data": rows}, "IOS")
        self.assertIn("IOS/" + changed["locale"], str(caught.exception))
        self.assertIn("IOS/" + missing["locale"], str(caught.exception))

    def test_export_and_verify_frozen_batch(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "test-notes.json"
            result = self.cli("testflight", "--output", path)
            self.assertEqual(result.returncode, 0, result.stderr)
            actual = json.loads(path.read_text(encoding="utf-8"))
            self.assertEqual(self.cli("testflight", "--verify", path).returncode, 0)
            actual["MAC_OS"]["zh-Hans"] = "Testing"
            path.write_text(json.dumps(actual), encoding="utf-8")
            check = self.cli("testflight", "--verify", path)
            self.assertNotEqual(check.returncode, 0)
            self.assertIn("MAC_OS/zh-Hans", check.stderr)

    def test_xcode_overrides_cannot_bundle_the_wrong_build(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "PrimuseReleaseNotes.json"
            result = self.cli("bundle", "--output", path, "--platform", "macosx",
                              "--version", self.doc["version"], "--build", "wrong")
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(path.exists())
