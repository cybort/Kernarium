#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The manually embedded macOS framework is touched only when it changes.

Xcode skips signing the application when nothing else changed, so a build that
copies and signs the framework again leaves the application's seal invalid.
"""

from __future__ import annotations

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
EMBED = ROOT / "Kernarium/scripts/embed-macos-framework.sh"
INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>test.%(name)s</string>
<key>CFBundleExecutable</key><string>%(name)s</string>
<key>CFBundlePackageType</key><string>%(type)s</string>
</dict></plist>
"""


def run(command, **kwargs):
    if "input" not in kwargs:
        kwargs["stdin"] = subprocess.DEVNULL
    return subprocess.run(command, capture_output=True, text=True, timeout=60,
                          check=False, **kwargs)


def compile_binary(output: Path, source: str, *flags: str):
    result = run(["/usr/bin/xcrun", "clang", "-x", "c", "-", "-o", str(output), *flags],
                 input=source)
    if result.returncode != 0:
        raise RuntimeError(result.stderr)


def snapshot(tree: Path):
    """The identity of every file below tree: a rewritten file differs."""
    state = {}
    for path in sorted(tree.rglob("*")):
        status = path.lstat()
        state[str(path.relative_to(tree))] = (
            status.st_ino, status.st_mtime_ns, status.st_ctime_ns,
            hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else "",
        )
    return state


class MacosFrameworkEmbedTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scratch = tempfile.TemporaryDirectory(prefix="framework embed ")
        cls.addClassCleanup(cls.scratch.cleanup)
        cls.library = Path(cls.scratch.name) / "libraries"
        cls.library.mkdir()
        compile_binary(cls.library / "Runtime64", "int jit(void){return 7;}",
                       "-dynamiclib", "-install_name", "@rpath/Runtime64.framework/Runtime64")
        compile_binary(cls.library / "Runtime64.changed", "int jit(void){return 8;}",
                       "-dynamiclib", "-install_name", "@rpath/Runtime64.framework/Runtime64")
        compile_binary(cls.library / "Fixture", "int main(void){return 0;}")

    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="framework embed ")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.framework = self.root / "Runtime64.xcframework"
        self.source = self.framework / "macos-arm64/Runtime64.framework"
        self.source.mkdir(parents=True)
        self.install_runtime("Runtime64")
        (self.source / "Info.plist").write_text(
            INFO_PLIST % {"name": "Runtime64", "type": "FMWK"})
        self.app = self.root / "build/Fixture.app"
        self.app.mkdir(parents=True)
        (self.app / "Fixture").write_bytes((self.library / "Fixture").read_bytes())
        (self.app / "Fixture").chmod(0o755)
        (self.app / "Info.plist").write_text(
            INFO_PLIST % {"name": "Fixture", "type": "APPL"})
        self.embedded = self.app / "Frameworks/Runtime64.framework"
        self.environment = {
            **os.environ, "ACTION": "build", "PLATFORM_NAME": "macosx",
            "CODE_SIGNING_ALLOWED": "YES", "EXPANDED_CODE_SIGN_IDENTITY": "-",
            "TARGET_BUILD_DIR": str(self.root / "build"),
            "TARGET_TEMP_DIR": str(self.root / "intermediates"),
            "FRAMEWORKS_FOLDER_PATH": "Fixture.app/Frameworks",
        }

    def install_runtime(self, library):
        (self.source / "Runtime64").write_bytes((self.library / library).read_bytes())

    def embed(self, **overrides):
        result = run([str(EMBED), str(self.framework)],
                     env={**self.environment, **overrides})
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def embed_optional(self, framework, **overrides):
        result = run([str(EMBED), "--optional", str(framework)],
                     env={**self.environment, **overrides})
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_a_macos_only_framework_is_not_embedded_for_ios(self):
        for platform in ("iphoneos", "iphonesimulator"):
            output = self.embed(PLATFORM_NAME=platform)
            self.assertIn("macOS-only framework", output)
            self.assertFalse(self.embedded.exists())

    def test_an_optional_framework_embeds_the_macos_slice(self):
        # Unsigned, so the embedded bytes are the slice's.
        unsigned = {"CODE_SIGNING_ALLOWED": "NO"}
        self.assertIn("embedded Runtime64 for macosx",
                      self.embed_optional(self.framework, **unsigned))
        self.assertEqual((self.embedded / "Runtime64").read_bytes(),
                         (self.source / "Runtime64").read_bytes())
        self.assertIn("already embedded for macosx",
                      self.embed_optional(self.framework, **unsigned))

    def test_an_optional_framework_that_is_not_packaged_embeds_nothing_and_clears_a_stale_copy(self):
        self.embed()
        self.assertTrue(self.embedded.exists())
        missing = self.root / "Missing.xcframework"
        self.assertIn("not packaged", self.embed_optional(missing))
        self.assertTrue(self.embedded.exists(), "a different framework's copy stays")
        # The same name: packaging with --runtimes android no longer makes it.
        shutil.rmtree(self.framework)
        self.assertIn("not packaged", self.embed_optional(self.framework))
        self.assertFalse(self.embedded.exists())

    def test_a_required_framework_without_its_slice_still_fails(self):
        shutil.rmtree(self.source)
        result = run([str(EMBED), str(self.framework)], env=self.environment)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("has no macOS slice", result.stderr)

    def sign_application(self):
        """What Xcode does when it signs the application."""
        result = run(["/usr/bin/codesign", "--force", "--sign", "-", str(self.app)])
        self.assertEqual(result.returncode, 0, result.stderr)

    def assert_valid(self, bundle):
        result = run(["/usr/bin/codesign", "--verify", "--strict", str(bundle)])
        self.assertEqual(result.returncode, 0, f"{bundle.name}: {result.stderr}")

    def test_an_unchanged_build_leaves_the_framework_and_the_seal_alone(self):
        self.assertIn("embedded Runtime64", self.embed())
        self.assert_valid(self.embedded)
        self.sign_application()
        self.assert_valid(self.app)
        before = snapshot(self.embedded)
        output = self.embed()
        self.assertEqual(snapshot(self.embedded), before)
        self.assert_valid(self.app)
        self.assertIn("already embedded", output)

    def test_a_changed_framework_is_embedded_and_signed_again(self):
        self.embed()
        before = snapshot(self.embedded)
        self.install_runtime("Runtime64.changed")
        self.assertIn("embedded Runtime64", self.embed())
        self.assertNotEqual(snapshot(self.embedded)["Runtime64"], before["Runtime64"])
        self.assert_valid(self.embedded)
        unchanged = snapshot(self.embedded)
        self.assertIn("already embedded", self.embed())
        self.assertEqual(snapshot(self.embedded), unchanged)

    def test_a_removed_embedded_framework_is_embedded_again(self):
        self.embed()
        for path in sorted(self.embedded.rglob("*"), reverse=True):
            path.rmdir() if path.is_dir() else path.unlink()
        self.embedded.rmdir()
        self.assertIn("embedded Runtime64", self.embed())
        self.assert_valid(self.embedded)


if __name__ == "__main__":
    unittest.main()
