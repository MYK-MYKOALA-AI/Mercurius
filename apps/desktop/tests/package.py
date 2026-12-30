"""Build release archives using inert tools and a disposable desktop tree."""
import json
import re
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

    def dependency(self, name, version, licence, *files):
        """Replace the fixture's one runtime dependency with a crate shaped like a real one."""
        folder = self.app / name
        for file in files:
            path = folder / file
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"Terms from {file}")
        folder.mkdir(exist_ok=True)
        fixture = self.app / "fixture.json"
        metadata = json.loads(fixture.read_text())
        metadata["packages"][0].update(name=name, version=version, license=licence,
                                       manifest_path=f"{name}/Cargo.toml")
        fixture.write_text(json.dumps(metadata))

    def notices(self):
        with tarfile.open(next(self.dist.glob("*.tar.gz"))) as archive:
            root = "mercurius-linux-x86_64/licenses/rust/"
            return {m.name.removeprefix(root): archive.extractfile(m).read().decode()
                    for m in archive if m.isfile() and m.name.startswith(root)}

    def test_accepts_a_public_domain_dedication(self):
        self.dependency("ksni", "0.3.9", "Unlicense", "UNLICENSE")
        self.package()
        self.assertEqual(self.notices()["ksni-0.3.9/UNLICENSE"], "Terms from UNLICENSE")

    def test_supplies_reviewed_terms_when_the_crate_ships_none(self):
        chromium = "Redistributions in binary form must reproduce the above"
        for name, version, licence, expected in (
            ("egui", "0.38.1", "MIT OR Apache-2.0", {"Apache-2.0.txt": "Apache License"}),
            ("egui-wgpu", "0.38.1", "MIT OR Apache-2.0", {"Apache-2.0.txt": "Apache License"}),
            ("clipboard-win", "5.5.0", "BSL-1.0", {"BSL-1.0.txt": "Boost Software License"}),
            *((name, version, "MIT OR Apache-2.0",
               {"Apache-2.0.txt": "Apache License", "LICENSE.chromium": chromium, "AUTHORS": "AccessKit",
                "COPYRIGHTS.txt": "2021 The Chromium Authors", "LICENSE-MIT.zbus": "Zeeshan Ali Khan"})
              for name, version in (("accesskit", "0.25.2"), ("accesskit_consumer", "0.39.3"),
                                    ("accesskit_atspi_common", "0.21.2"), ("accesskit_unix", "0.24.2"),
                                    ("accesskit_windows", "0.35.3"))),
        ):
            with self.subTest(name):
                self.dependency(name, version, licence)
                self.package()
                notices = self.notices()
                for file, text in expected.items():
                    self.assertIn(text, notices[f"{name}-{version}/{file}"])

    def test_includes_every_bundled_font_notice_and_copyright(self):
        fonts = ("Hack-Regular.txt", "OFL.txt", "UFL.txt", "egui-icons.txt",
                 "emoji-icon-font-mit-license.txt")
        self.dependency("epaint_default_fonts", "0.38.1",
                        "(MIT OR Apache-2.0) AND OFL-1.1 AND Ubuntu-font-1.0",
                        *("fonts/" + name for name in fonts))
        self.package()
        notices = self.notices()
        for name in (*fonts, "Apache-2.0.txt"):
            self.assertIn("epaint_default_fonts-0.38.1/" + name, notices)
        copyrights = notices["epaint_default_fonts-0.38.1/FONT-COPYRIGHTS.txt"]
        for line in ("Copyright 2011 Canonical Ltd.", "Copyright 2013 Google Inc."):
            self.assertIn(line, copyrights)
        (self.app / "epaint_default_fonts/fonts/UFL.txt").unlink()
        self.package(success=False)

    def test_unreviewed_terms_prevent_archiving(self):
        for name, version, licence in (
            ("unknown", "1", "MIT"),
            ("unknown", "1", "MIT OR Apache-2.0"),
            ("unknown", "1", "MIT AND (BSD-3-Clause OR Apache-2.0 OR ISC)"),
            ("unknown", "1", "Apache-2.0 WITH LLVM-exception"),
            ("unknown", "1", None),
            ("egui", "0.38.2", "MIT OR Apache-2.0"),
            ("egui", "0.38.1", "MIT AND Apache-2.0"),
        ):
            with self.subTest(f"{name} {version} {licence}"):
                self.dependency(name, version, licence)
                self.package(success=False)
                self.assertFalse(list(self.dist.glob("*.gz")))

    def test_reports_every_unreviewed_crate_at_once(self):
        fixture = self.app / "fixture.json"
        metadata = json.loads(fixture.read_text())
        for name in ("first", "second"):
            (self.app / name).mkdir()
            metadata["packages"].append({**metadata["packages"][0], "id": name, "name": name,
                                         "manifest_path": f"{name}/Cargo.toml"})
            metadata["resolve"]["nodes"][0]["deps"].append({"pkg": name, "dep_kinds": [{"kind": None}]})
            metadata["resolve"]["nodes"].append({"id": name, "deps": []})
        fixture.write_text(json.dumps(metadata))
        result = self.package(success=False)
        self.assertIn("first-1 (MIT), second-1 (MIT)", result.stdout + result.stderr)

    def test_reviewed_crates_match_the_lockfile(self):
        script = (self.app / "scripts/package-licenses.py").read_text()
        reviewed = re.findall(r'^    \("([^"]+)", "([^"]+)", ', script, re.M)
        lock = (self.app / "Cargo.lock").read_text()
        self.assertGreater(len(reviewed), 10)
        for name, version in reviewed:
            self.assertIn(f'name = "{name}"\nversion = "{version}"\n', lock)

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
