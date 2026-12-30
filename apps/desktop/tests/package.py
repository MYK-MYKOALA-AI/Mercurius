"""Build release archives using inert tools and a disposable desktop tree."""
import tarfile
import unittest
import zipfile

from fixture import Fixture, DLL, SO


class Packaging(Fixture):
    def test_both_archives_include_licences_and_replace_stale_entries(self):
        self.dist.mkdir()
        windows = self.dist / "mercurius-windows-x64.zip"
        with zipfile.ZipFile(windows, "w") as archive:
            archive.writestr("obsolete.dll", "old")
        self.package(True)
        self.package()
        with zipfile.ZipFile(windows) as archive:
            names = archive.namelist()
            self.assertNotIn("obsolete.dll", names)
        with tarfile.open(next(self.dist.glob("*.tar.gz"))) as archive:
            for member in archive:
                self.assertFalse(member.uname or member.gname)
            for files, libs in [(names, DLL), (archive.getnames(), SO)]:
                for part in ["licenses/Apache-2.0.txt", "licenses/ONNX-Runtime-MIT.txt",
                             "licenses/ThirdPartyNotices.txt", "licenses/COMPONENTS.md",
                             "licenses/rust/example-1/LICENSE", "licenses/rust/INDEX.txt",
                             "licenses/Sherpa-dependencies.txt", "LICENSE", "README.md",
                             "THIRD-PARTY-NOTICES.md", "manifest.json", *libs]:
                    self.assertTrue(any(f.endswith("/" + part) for f in files), part)

    def test_missing_native_notice_prevents_archiving(self):
        (self.app / "licenses/ThirdPartyNotices.txt").unlink()
        self.package(True, success=False)
        self.assertFalse((self.dist / "mercurius-windows-x64.zip").exists())

    def test_missing_or_incomplete_scowl_terms_prevent_archiving(self):
        notice = self.root / "THIRD-PARTY-NOTICES.md"
        notice.write_text("SCOWL, terms missing")
        self.package(success=False)
        notice.unlink()
        self.package(success=False)
        self.assertFalse(list(self.dist.glob("*.gz")))

    def test_rejects_bad_archive_before_cargo(self):
        next(self.cache.glob("*linux*")).write_bytes(b"bad")
        self.package(success=False)
        self.assertFalse(self.log.exists())

    def test_no_stale_library_fallback(self):
        self.package(True, EMPTY="onnxruntime_providers_shared.dll", success=False)
        self.assertFalse(list(self.dist.glob("*.zip")))


if __name__ == "__main__":
    unittest.main()
