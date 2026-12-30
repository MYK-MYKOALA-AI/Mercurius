"""Exercise both archive layouts with inert stand-ins. No release build."""
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest
import zipfile

SOURCE = Path(__file__).resolve().parents[1]


class Packaging(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        self.app = root / "apps" / "desktop"
        shutil.copytree(SOURCE / "scripts", self.app / "scripts")
        for path in (SOURCE / "README.md", SOURCE / "Cargo.lock"):
            shutil.copy(path, self.app)
        shutil.copy(SOURCE.parents[1] / "LICENSE", root)
        if (SOURCE / "licenses").exists():
            shutil.copytree(SOURCE / "licenses", self.app / "licenses")
        self.env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"])
        for name, command in {
            "rustc": "echo 'host: x86_64-unknown-linux-gnu'",
            "cargo": "case $1 in build) exit 0;; metadata) cat fixture.json;; *) exit 1;; esac",
        }.items():
            stub = root / name
            stub.write_text("#!/bin/sh\n" + command + "\n")
            stub.chmod(0o755)
        (self.app / "fixture.json").write_text(
            '{"packages":[{"id":"example","name":"example","version":"1","source":"registry",'
            '"license":"MIT","license_file":null,"targets":[{"kind":["lib"]}],'
            '"manifest_path":"example/Cargo.toml"}],"resolve":{"root":"example",'
            '"nodes":[{"id":"example","deps":[]}]}}'
        )
        (self.app / "example").mkdir()
        (self.app / "example/LICENSE").write_text("Example MIT text")
        for target, files in {
            "x86_64-unknown-linux-gnu": ["mercurius", "libonnxruntime.so", "libsherpa-onnx-c-api.so"],
            "x86_64-pc-windows-gnu": ["mercurius.exe", "onnxruntime.dll",
                                    "onnxruntime_providers_shared.dll", "sherpa-onnx-c-api.dll"],
        }.items():
            folder = self.app / "target" / target / "release"
            folder.mkdir(parents=True)
            for file in files:
                (folder / file).write_bytes(b"fixture")

    def package(self, *args):
        return subprocess.run(["bash", "scripts/package.sh", *args], cwd=self.app,
                              env=self.env, capture_output=True, text=True)

    def test_both_archives_include_licences_and_replace_stale_entries(self):
        dist = self.app / "dist"
        dist.mkdir()
        windows = dist / "mercurius-windows-x64.zip"
        with zipfile.ZipFile(windows, "w") as archive:
            archive.writestr("obsolete.dll", "old")
        for args in [("windows",), ()]:
            result = self.package(*args)
            self.assertEqual(result.returncode, 0, result.stderr)
        with zipfile.ZipFile(windows) as archive:
            names = archive.namelist()
            self.assertNotIn("obsolete.dll", names)
        with tarfile.open(next(dist.glob("*.tar.gz"))) as archive:
            for files in (names, archive.getnames()):
                for part in ["Apache-2.0.txt", "ONNX-Runtime-MIT.txt", "ThirdPartyNotices.txt",
                             "COMPONENTS.md", "rust/example-1/LICENSE"]:
                    self.assertTrue(any(f.endswith("/licenses/" + part) for f in files), part)

    def test_missing_native_notice_prevents_archiving(self):
        (self.app / "licenses/ThirdPartyNotices.txt").unlink(missing_ok=True)
        self.assertNotEqual(self.package("windows").returncode, 0)
        self.assertFalse((self.app / "dist/mercurius-windows-x64.zip").exists())


if __name__ == "__main__":
    unittest.main()
