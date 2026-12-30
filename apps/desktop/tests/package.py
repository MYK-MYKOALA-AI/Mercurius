"""Build release archives using inert tools and a disposable desktop tree."""
import json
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

    def dependency(self, name, licence, *files):
        """Replace the fixture's one runtime dependency with a crate shaped like a real one."""
        folder = self.app / name
        for file in files:
            path = folder / file
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"Terms from {file}")
        folder.mkdir(exist_ok=True)
        fixture = self.app / "fixture.json"
        metadata = json.loads(fixture.read_text())
        metadata["packages"][0].update(name=name, license=licence, manifest_path=f"{name}/Cargo.toml")
        fixture.write_text(json.dumps(metadata))

    def notices(self):
        with tarfile.open(next(self.dist.glob("*.tar.gz"))) as archive:
            root = "mercurius-linux-x86_64/licenses/rust/"
            return {m.name.removeprefix(root): archive.extractfile(m).read().decode()
                    for m in archive if m.isfile() and m.name.startswith(root)}

    def test_accepts_a_public_domain_dedication(self):
        self.dependency("ksni", "Unlicense", "UNLICENSE")
        self.package()
        self.assertEqual(self.notices()["ksni-1/UNLICENSE"], "Terms from UNLICENSE")

    def test_supplies_shared_terms_when_the_crate_ships_none(self):
        for licence, name in (("MIT OR Apache-2.0", "Apache-2.0"), ("MIT/Apache-2.0", "Apache-2.0"),
                              ("Apache-2.0", "Apache-2.0"), ("BSL-1.0", "BSL-1.0")):
            with self.subTest(licence):
                self.dependency("bare", licence)
                self.package()
                notices = self.notices()
                terms = (self.app / f"licenses/{name}.txt").read_text()
                self.assertEqual(notices[f"bare-1/{name}.txt"], terms)
                self.assertIn(f"used under {name}", notices["INDEX.txt"])

    def test_crate_notices_win_over_shared_terms(self):
        self.dependency("own", "MIT OR Apache-2.0", "LICENSE-MIT")
        self.package()
        self.assertIn("own-1/LICENSE-MIT", self.notices())
        self.assertNotIn("own-1/Apache-2.0.txt", self.notices())

    def test_includes_every_bundled_font_notice(self):
        fonts = ("Hack-Regular.txt", "OFL.txt", "UFL.txt", "egui-icons.txt",
                 "emoji-icon-font-mit-license.txt")
        licence = "(MIT OR Apache-2.0) AND OFL-1.1 AND Ubuntu-font-1.0"
        self.dependency("epaint_default_fonts", licence, *("fonts/" + name for name in fonts))
        self.package()
        for name in (*fonts, "Apache-2.0.txt"):
            self.assertIn("epaint_default_fonts-1/" + name, self.notices())
        (self.app / "epaint_default_fonts/fonts/UFL.txt").unlink()
        self.package(success=False)

    def test_unreviewed_terms_still_prevent_archiving(self):
        for licence in ("MIT", "MIT AND Apache-2.0", "Apache-2.0 WITH LLVM-exception", None):
            with self.subTest(licence):
                self.dependency("unknown", licence)
                self.package(success=False)
                self.assertFalse(list(self.dist.glob("*.gz")))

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
