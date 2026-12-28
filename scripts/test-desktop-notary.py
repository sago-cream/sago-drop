import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

path = Path(__file__).with_name("desktop-notary.py")
spec = importlib.util.spec_from_file_location("desktop_notary", path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


class SignatureTests(unittest.TestCase):
    def test_requirement_is_inline_and_checks_developer_id_and_team(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(mod, "run") as command:
            app = Path(tmp)
            (app / "Contents").mkdir()
            (app / "Contents/Info.plist").write_bytes(mod.plistlib.dumps({"CFBundleShortVersionString": "1.2.3"}))
            mod.verify_app(app, "1.2.3", "TEAM123")
            command.assert_called_once_with([
                "codesign", "--verify", "--deep", "--strict",
                '-R=anchor apple generic and certificate leaf[subject.OU] = "TEAM123" '
                'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists', str(app),
            ])


class NotaryStateTests(unittest.TestCase):
    def test_only_exact_signed_candidate_can_resume(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {"GITHUB_REPOSITORY": "owner/app"}):
            root = Path(tmp)
            archive, cask = root / "candidate.zip", root / "cask.rb"
            archive.write_bytes(b"original signed app")
            cask.write_text("cask")
            source = "a" * 40
            mod.record(root, "v1.2.3", source, archive, cask, "00000000-0000-0000-0000-000000000000")
            mod.validate_state(root, "v1.2.3", source)
            with self.assertRaisesRegex(SystemExit, "provenance"):
                mod.validate_state(root, "v1.2.4", source)
            with self.assertRaisesRegex(SystemExit, "provenance"):
                mod.validate_state(root, "v1.2.3", "b" * 40)
            archive.write_bytes(b"different app")
            with self.assertRaisesRegex(SystemExit, "checksum"):
                mod.validate_state(root, "v1.2.3", source)


class NotaryCredentialsTests(unittest.TestCase):
    def test_api_and_password_credentials(self):
        with tempfile.TemporaryDirectory() as t:
            key = Path(t) / "test.p8"
            key.write_text("fixture")
            with patch.dict(os.environ, {"APPLE_NOTARY_TEAM_ID": "TEAM123", "APPLE_NOTARY_KEY_PATH": str(key), "APPLE_NOTARY_KEY_ID": "KEY", "APPLE_NOTARY_ISSUER_ID": "ISSUER"}, clear=True):
                self.assertEqual(mod.credentials(), ("TEAM123", ["--key", str(key), "--key-id", "KEY", "--issuer", "ISSUER"]))
            with patch.dict(os.environ, {"APPLE_NOTARY_TEAM_ID": "TEAM123", "APPLE_NOTARY_APPLE_ID": "fixture", "APPLE_NOTARY_PASSWORD": "fixture"}, clear=True):
                self.assertEqual(mod.credentials()[1][0], "--apple-id")


if __name__ == "__main__":
    unittest.main()
