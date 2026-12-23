"""Offline helper tests. Only the build script is exercised, in an isolated copy."""

from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from scripts.lib import script_helpers as helpers

METADATA = ("org.example.echo-local", "2.0.1", "48", "v2.0.1-2-g123abc-dirty")


def make_app(app):
    binary = app / "Contents/MacOS/Echo"
    binary.parent.mkdir(parents=True)
    binary.write_bytes(b"existing artifact")
    binary.chmod(0o700)
    plist = app / "Contents/Info.plist"
    helpers.write_info_plist(plist, *METADATA)
    return binary, plist


class TemporaryFixture(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="echo script tests ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.build = self.repo / "build"
        self.app = self.build / "Echo.app"


class BuildHelperTests(TemporaryFixture):
    def test_metadata_and_display_versions(self):
        for display in (METADATA[-1], "v1.0.0 (abc123)", "v2.0.1"):
            helpers.validate_build_metadata(*METADATA[:3], display)
        invalid = {
            "BUNDLE_ID": ("", " ", ".echo", "org..echo", "a/b", "bad_id", "org.echo\n", "a&b"),
            "APP_VERSION": ("", " ", "1 2", "1\t2", "1\x00", "<x>", "1&2", '1"', "1'"),
            "BUNDLE_VERSION": ("", "0", "-1", "1.5", "2 ", "abc"),
            "BUILD_DISPLAY_VERSION": ("", "  ", "a\nb", "v1\x7f", "v" * 257),
        }
        for index, (field, values) in enumerate(invalid.items()):
            for value in values:
                args = list(METADATA)
                args[index] = value
                with self.subTest(field=field, value=value), self.assertRaisesRegex(ValueError, field):
                    helpers.validate_build_metadata(*args)

    def test_plist_matches_original_fields_and_escapes_display(self):
        plist = self.root / "Info.plist"
        display = "v2.0.1 <local> & dirty"
        helpers.write_info_plist(plist, *METADATA[:3], display)
        self.assertEqual(plistlib.loads(plist.read_bytes()), {
            "CFBundleDevelopmentRegion": "zh_CN", "CFBundleExecutable": "Echo",
            "CFBundleIdentifier": METADATA[0], "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "Echo", "CFBundleDisplayName": "Echo", "CFBundleIconFile": "AppIcon",
            "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "2.0.1", "CFBundleVersion": "48",
            "EchoBuildVersion": display, "LSMinimumSystemVersion": "14.0", "LSUIElement": True,
            "NSHighResolutionCapable": True, "NSMicrophoneUsageDescription": "Echo 需要访问麦克风以进行实时语音转文字。",
        })

    def test_verify_mismatched_or_malformed_plist(self):
        _, plist = make_app(self.app)
        helpers.verify_app_bundle(self.app, *METADATA)
        original = plistlib.loads(plist.read_bytes())
        for key in original:
            changed = dict(original, **{key: 1 if original[key] is True else "wrong"})
            plist.write_bytes(plistlib.dumps(changed))
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                helpers.verify_app_bundle(self.app, *METADATA)
        plist.write_bytes(b"<plist>")
        with self.assertRaisesRegex(ValueError, "Info.plist"):
            helpers.verify_app_bundle(self.app, *METADATA)

    def test_verify_requires_real_executable_and_plist(self):
        binary, plist = make_app(self.app)
        binary.chmod(0o600)
        with self.assertRaisesRegex(ValueError, "regular executable"):
            helpers.verify_app_bundle(self.app, *METADATA)
        binary.chmod(0o700)
        for path in (binary, plist):
            actual = path.rename(self.root / path.name)
            path.symlink_to(actual)
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "symlink"):
                helpers.verify_app_bundle(self.app, *METADATA)
            path.unlink()
            actual.rename(path)

    def test_build_paths_require_real_directories_below_repo(self):
        def validate(build):
            helpers.validate_build_paths(self.repo, build, build / "Echo.app")
        validate(self.build)
        for unsafe in (self.repo, self.root / "other", self.repo / "../other"):
            with self.subTest(path=unsafe), self.assertRaisesRegex(ValueError, "inside"):
                validate(unsafe)
        for target in (self.root, self.repo / "missing"):
            self.build.symlink_to(target)
            with self.assertRaisesRegex(ValueError, "symlink"):
                validate(self.build)
            self.build.unlink()
        self.build.mkdir()
        self.app.mkdir()
        validate(self.build)


class SyncHelperTests(TemporaryFixture):
    def test_config_strict_json_and_sections(self):
        path = self.root / "config.json"
        for valid in (b'{}', b'{"asr":{},"llm":null}', b'{"asr":null,"llm":{}}'):
            path.write_bytes(valid)
            helpers.validate_sync_config_json(path)
        for invalid in (b'\xff', b'{', b'{"v":NaN}', b'{"v":Infinity}', b'{"v":-Infinity}',
                        b'{"v":1e999}', b'null', b'[]', b'true', b'1', b'"scalar"', b'{"asr":[]}', b'{"llm":"bad"}'):
            path.write_bytes(invalid)
            with self.subTest(data=invalid), self.assertRaisesRegex(ValueError, "config.json"):
                helpers.validate_sync_config_json(path)

    def test_json_cli_rejects_without_printing_contents(self):
        path = self.root / "config.json"
        path.write_text('{"asr": "do-not-print"}')
        result = subprocess.run([sys.executable, helpers.__file__, "validate-sync-config-json", path],
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("asr", result.stderr)
        self.assertNotIn("do-not-print", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_sync_directory_and_each_target_reject_links_or_directories(self):
        directory = self.root / "local"
        names = ["vocab.txt", "config.json"]
        helpers.validate_sync_targets(directory, names)
        directory.symlink_to(self.repo)
        with self.assertRaisesRegex(ValueError, "symlink"):
            helpers.validate_sync_targets(directory, names)
        directory.unlink()
        directory.mkdir()
        for name in names:
            target = directory / name
            target.mkdir()
            with self.assertRaisesRegex(ValueError, name):
                helpers.validate_sync_targets(directory, names)
            target.rmdir()
            target.symlink_to(self.root / "missing")
            with self.assertRaisesRegex(ValueError, name):
                helpers.validate_sync_targets(directory, names)
            target.unlink()
            target.touch()
        helpers.validate_sync_targets(directory, names)


class InstallHelperTests(TemporaryFixture):
    def setUp(self):
        super().setUp()
        self.dest = self.root / "dest"
        self.target = self.dest / "Echo.app"

    def validate(self):
        helpers.validate_install_target(self.repo, self.dest, self.target)

    def test_install_fresh_or_custom_bundle_id(self):
        self.validate()
        make_app(self.target)
        self.validate()

    def test_install_rejects_build_alias_and_symlink_app(self):
        self.build.mkdir()
        self.dest.symlink_to(self.build)
        with self.assertRaisesRegex(ValueError, "alias"):
            self.validate()
        self.dest.unlink()
        self.dest.mkdir()
        self.target.symlink_to(self.app)
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.validate()

    def test_install_rejects_impostor_or_broken_plist(self):
        binary, plist = make_app(self.target)
        original = plistlib.loads(plist.read_bytes())
        for key, bad in (("CFBundlePackageType", "BNDL"), ("CFBundleExecutable", "Other"),
                         ("CFBundleIdentifier", " "), ("CFBundleIdentifier", 10)):
            plist.write_bytes(plistlib.dumps(dict(original, **{key: bad})))
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, "Info.plist"):
                self.validate()
        plist.write_bytes(b"not a plist")
        with self.assertRaisesRegex(ValueError, "Info.plist"):
            self.validate()
        plist.write_bytes(plistlib.dumps(original))
        binary.chmod(0o600)
        with self.assertRaisesRegex(ValueError, "regular executable"):
            self.validate()
        actual = binary.rename(self.root / "other")
        actual.chmod(0o700)
        binary.symlink_to(actual)
        with self.assertRaisesRegex(ValueError, "symlink"):
            self.validate()


class IsolatedBuildTests(TemporaryFixture):
    def setUp(self):
        super().setUp()
        scripts = self.repo / "scripts"
        (scripts / "lib").mkdir(parents=True)
        self.script = scripts / "build-app.sh"
        shutil.copy2(ROOT / "scripts/build-app.sh", self.script)
        shutil.copy2(helpers.__file__, scripts / "lib/script_helpers.py")
        self.tools = self.root / "bin"
        self.tools.mkdir()
        self.called = self.root / "swift-called"
        self.env = {"PATH": f"{self.tools}:/usr/bin:/bin", "HOME": str(self.root),
                    "ECHO_CONFIG_DIR": str(self.root / "config"), "MARKER": str(self.called)}
        self.fake_tool("swift", 'touch "$MARKER"; exit 91')
        self.outside = self.root / "outside"
        self.outside.mkdir()
        self.sentinel = self.outside / "sentinel"
        self.sentinel.write_bytes(b"keep")

    def fake_tool(self, name, body):
        tool = self.tools / name
        tool.write_text("#!/bin/bash\n" + body + "\n")
        tool.chmod(0o700)

    def rejected(self, reason, **env):
        result = subprocess.run(["/bin/bash", self.script], cwd=self.repo, env=dict(self.env, **env),
                                text=True, capture_output=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(reason, result.stderr)
        self.assertFalse(self.called.exists(), "compiler invoked before validation")
        self.assertEqual(self.sentinel.read_bytes(), b"keep")
        self.assertEqual(list(self.outside.iterdir()), [self.sentinel])

    def test_bad_metadata_preserves_existing_bundle(self):
        binary, plist = make_app(self.app)
        original = plist.read_bytes()
        for name, invalid in [("BUNDLE_ID", "org.bad id"), ("BUNDLE_ID", ""),
                              ("VERSION", "v1<bad>"), ("VERSION", "v"), ("VERSION", "")]:
            with self.subTest(name=name, invalid=invalid):
                self.rejected("APP_VERSION" if name == "VERSION" else name, **{"ECHO_" + name: invalid})
                self.assertEqual(binary.read_bytes(), b"existing artifact")
                self.assertEqual(plist.read_bytes(), original)

    def test_build_symlink_rejected_before_compilation(self):
        self.build.symlink_to(self.outside)
        self.rejected("build: expected a real directory")
        self.assertTrue(self.build.is_symlink())

    def test_app_symlink_and_file_rejected_before_compilation(self):
        self.build.mkdir()
        self.app.symlink_to(self.outside)
        self.rejected("Echo.app: expected a real directory")
        self.assertTrue(self.app.is_symlink())
        self.app.unlink()
        self.app.write_bytes(b"not a directory")
        self.rejected("Echo.app: expected a real directory")
        self.assertEqual(self.app.read_bytes(), b"not a directory")

    def test_failed_signature_check_preserves_existing_bundle_and_cleans_staging(self):
        binary, plist = make_app(self.app)
        original = plist.read_bytes()
        self.fake_tool("swift", 'if [[ "$*" == *--show-bin-path* ]]; then dirname "$0"; fi')
        self.fake_tool("EchoApp", "exit 0")
        self.fake_tool("codesign", 'if [[ "$1" == --verify ]]; then exit 42; fi')
        result = subprocess.run(["/bin/bash", self.script], cwd=self.repo, env=self.env,
                                text=True, capture_output=True, timeout=20)
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertEqual(binary.read_bytes(), b"existing artifact")
        self.assertEqual(plist.read_bytes(), original)
        self.assertEqual(list(self.build.iterdir()), [self.app])


if __name__ == "__main__":
    unittest.main()
