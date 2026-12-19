"""Exercise the same local files and CLI used to prepare release builds."""
import copy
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

    def test_bundle_and_history_match_the_distributed_chain(self):
        current = self.doc
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "notes.json"
            for sdk, platform in (("iphoneos", "IOS"), ("macosx", "MAC_OS"), ("appletvos", "TV_OS")):
                if platform not in notes.PLATFORMS:
                    continue
                result = self.cli("bundle", "--output", path, "--platform", sdk,
                                  "--version", current["version"], "--build", current["build"])
                self.assertEqual(result.returncode, 0, result.stderr)
                payload = json.loads(path.read_text(encoding="utf-8"))
                older = payload.pop("history")
                self.assertEqual(payload, notes.app_payload(current, platform))
                history = self.cli("history", "--platform", platform)
                self.assertEqual(history.returncode, 0, history.stderr)
                self.assertEqual(json.loads(history.stdout), {platform: [payload] + older})
                if current["build"] != notes.HISTORY_START:
                    self.assertEqual(older[0]["build"], notes.previous_build(current, platform))
                    self.assertEqual(older[-1]["build"], notes.HISTORY_START)
                for release in older:
                    self.assertEqual(set(release), {"version", "build", "date", "platform", "locales"})
                    self.assertEqual(release["platform"], platform)
                    self.assertEqual(set(release["locales"]), set(notes.LOCALES))

    def test_cross_version_and_platform_gaps_do_not_import_unreleased_candidates(self):
        start = int(notes.HISTORY_START)
        base, middle, skipped, latest = (str(start + n) for n in range(4))
        files = {}

        def release(build, previous, version):
            doc = copy.deepcopy(self.doc)
            doc.update(build=build, version=version, previousBuild=previous)
            for change in doc["changes"]:
                if change["kind"] == "fix":
                    change["affectedBuild"] = str(start - 1)
                for pair in change["text"].values():
                    pair[0] += " " + build
            files[notes.path_for(version, build)] = json.dumps(doc)
            return notes.validate(json.dumps(doc), version, build)

        release(base, str(start - 1), "1.0")
        release(middle, base, "1.0")
        files[notes.path_for("2.0", skipped)] = "not a released package"
        prior = {p: middle if p == "IOS" else base for p in notes.PLATFORMS}
        current = release(latest, prior, "2.0")
        histories = notes.release_history(current, files, files.get)
        self.assertEqual([n["build"] for n in histories["IOS"]], [latest, middle, base])
        self.assertEqual([n["build"] for n in histories["MAC_OS"]], [latest, base])
        draft = notes.store_draft(histories, base)
        self.assertEqual(notes.store_draft(histories, None), notes.localized_text(current, for_testing=False))
        for platform in notes.PLATFORMS:
            for lang, (locale, _) in notes.LOCALES.items():
                old = notes.app_payload(histories["IOS"][1], platform)["locales"][lang][0]["title"]
                self.assertEqual(old in draft[platform][locale], platform == "IOS")
                self.assertNotIn(current["test"][platform][lang], draft[platform][locale])
                self.assertNotIn(old, notes.localized_text(current, for_testing=True)[platform][locale])
        with self.assertRaises(ValueError):
            notes.store_draft(histories, skipped)
        files[notes.path_for("1.1", middle)] = files[notes.path_for("1.0", middle)]
        with self.assertRaises(ValueError):
            notes.release_history(current, files, files.get)
        del files[notes.path_for("1.1", middle)]
        del files[notes.path_for("1.0", base)]
        with self.assertRaises(ValueError):
            notes.release_history(current, files, files.get)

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
