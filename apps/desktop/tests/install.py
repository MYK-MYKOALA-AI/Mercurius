"""Run the one-command installers against private homes and inert tools."""
import json
import os
from pathlib import Path
import shutil
import tarfile
import unittest
import zipfile

from fixture import DLL, Fixture, MSVC, SO

FAULTS = r'''
replace = os.replace
def checked_replace(src, dst, *args, **kwargs):
    if os.environ.get("INTERRUPT") and str(dst).endswith(("/mercurius", ".lnk")):
        raise PermissionError("interrupted switch")
    return replace(src, dst, *args, **kwargs)
os.replace = checked_replace
if os.environ.get("CUT_AT_SYNC"):
    def power_cut(fd):
        os._exit(96)
    os.fsync = power_cut
'''


class Install(Fixture):
    def setUp(self):
        super().setUp()
        self.base = self.home / ".local/opt/mercurius"
        self.launch = self.home / ".local/bin/mercurius"
        self.settings = self.home / ".config/mercurius/settings.toml"
        self.model = self.home / ".local/share/mercurius/models/model"
        with (self.root / "sitecustomize.py").open("a") as stream:
            stream.write(FAULTS)

    def install(self, **env):
        return self.command(["python3", "apps/desktop/scripts/install.py"], **env)

    def markers(self):
        for path in (self.settings, self.model):
            path.parent.mkdir(parents=True)
            path.write_bytes(b"keep me")

    def assert_preserved(self):
        for path in (self.settings, self.model):
            self.assertEqual(path.read_bytes(), b"keep me")

    def test_install_update_and_interrupted_switch(self):
        self.markers()
        self.install()
        self.assertTrue(self.launch.is_symlink())
        old = self.launch.resolve(strict=True)
        self.assertTrue(old.is_relative_to(self.base))
        self.assertTrue(os.access(old, os.X_OK))
        self.assertFalse(Path(self.log.read_text()).exists())
        self.assertIn("SCOWL", (old.parent / "THIRD-PARTY-NOTICES.md").read_text())
        for name in SO + ["README.md", "LICENSE", "licenses/rust/example-1/LICENSE"]:
            self.assertTrue((old.parent / name).stat().st_size)
        first = self.log.read_text()
        for fault in [dict(FAIL="1"), dict(EMPTY="libonnxruntime.so"),
                      dict(FILES=json.dumps(SO[:-1])), dict(INTERRUPT="1")]:
            self.install(success=False, CONTENT="abort", **fault)
            self.assertEqual(self.launch.resolve(strict=True), old)
            self.assert_preserved()
        self.install(CONTENT="new")
        self.assertNotEqual(self.log.read_text(), first)
        self.assertEqual(self.launch.read_bytes(), b"new")
        self.assertEqual(old.read_bytes(), b"fixture")
        self.assert_preserved()

    def test_unmanaged_and_redirected_paths_are_preserved(self):
        self.launch.parent.mkdir(parents=True)
        self.launch.write_text("other")
        self.install(success=False)
        self.assertEqual(self.launch.read_text(), "other")
        self.launch.unlink()
        self.launch.symlink_to(self.root / "missing")
        self.install(success=False)
        self.assertTrue(self.launch.is_symlink())
        self.launch.unlink()
        self.base.parent.mkdir(parents=True, exist_ok=True)
        self.base.symlink_to(self.root)
        self.install(success=False)
        self.base.unlink()
        self.base.mkdir()
        (self.base / "other").write_text("untouched")
        self.install(success=False)
        self.assertEqual((self.base / "other").read_text(), "untouched")
        self.assertFalse(self.log.exists())

    def test_missing_tool_unsupported_host_and_privileged_user(self):
        for env in [dict(SYSTEM="Darwin"), dict(CPU="arm64"), dict(UID_TEST="0"),
                    dict(HOST_TEST=MSVC)]:
            self.install(success=False, **env)
        (self.root / "cargo").unlink()
        result = self.install(success=False)
        self.assertIn("Cargo", result.stderr)
        self.assertFalse(self.log.exists())
        self.assertFalse(self.launch.is_symlink())

    def test_launcher_replaced_during_build_is_preserved(self):
        self.install()
        old = self.launch.resolve()
        self.install(REPLACE_LAUNCHER=str(self.launch), success=False)
        self.assertEqual(self.launch.read_text(), "new owner")
        self.assertEqual(old.read_bytes(), b"fixture")

    def test_redirected_parent_and_unexpected_payload(self):
        (self.home / ".local").symlink_to(self.root)
        self.install(success=False)
        self.assertFalse((self.root / "opt").exists())
        (self.home / ".local").unlink()
        self.install()
        extra = self.launch.resolve().parent / "unexpected.so"
        extra.write_text("keep")
        self.install(success=False)
        self.assertEqual(extra.read_text(), "keep")

    def test_system_home_parent_link_is_supported(self):
        self.markers()
        alias = self.root / "home-mount"
        alias.symlink_to(self.home.parent, target_is_directory=True)
        self.install(HOME=str(alias / self.home.name))
        self.assertTrue(self.launch.is_symlink())
        self.assertTrue(self.launch.resolve().is_relative_to(self.base))
        self.assert_preserved()

    def test_retry_leaves_interrupted_stages_and_user_data_alone(self):
        self.markers()
        self.install()
        old = self.launch.resolve()
        # Model the two points at which an interrupted install can leave
        # files behind, after the user has cleared the stale lock.
        pending = self.base / ".staging-abc12345"
        incomplete = self.base / ("version-" + "a" * 32)
        for folder in (pending, incomplete):
            folder.mkdir()
            (folder / "partial").write_text("preserve")
        self.install(CONTENT="retry")
        self.assertEqual(self.launch.read_bytes(), b"retry")
        self.assertEqual(old.read_bytes(), b"fixture")
        for folder in (pending, incomplete):
            self.assertEqual((folder / "partial").read_text(), "preserve")
        self.assert_preserved()

    def test_power_loss_before_publishing_launcher_record(self):
        self.markers()
        self.install()
        old = self.launch.resolve()
        result = self.install(CUT_AT_SYNC="1", success=False)
        self.assertEqual(result.returncode, 96)
        self.assertEqual(self.launch.resolve(), old)
        self.assertEqual(list(self.base.glob("version-*/.launcher")), [old.parent / ".launcher"])
        # The interrupted test subprocess has exited. Follow the documented retry.
        (self.base.parent / ".mercurius-install.lock").rmdir()
        self.install(CONTENT="retry")
        self.assertEqual(self.launch.read_bytes(), b"retry")
        self.assert_preserved()

    def test_install_lock(self):
        lock = self.base.parent / ".mercurius-install.lock"
        lock.mkdir(parents=True)
        self.install(success=False)
        self.assertTrue(lock.is_dir())
        self.assertFalse(self.log.exists())
        lock.rmdir()
        self.install()

    def test_tampered_install_refuses_update(self):
        self.install()
        old = self.launch.resolve()
        old.write_text("changed")
        self.install(success=False)
        self.assertEqual(self.launch.read_text(), "changed")

    def test_extracted_package_without_toolchain(self):
        self.package()
        unpack = self.root / "extracted"
        with tarfile.open(next(self.dist.glob("*.tar.gz"))) as archive:
            archive.extractall(unpack, filter="data")
        release = unpack / "mercurius-linux-x86_64"
        shutil.rmtree(self.app)
        (self.root / "cargo").unlink()
        (self.root / "rustc").unlink()
        args = ["python3", "install.py"]
        self.command(args, release)
        old = self.launch.resolve(strict=True)
        (release / "libonnxruntime.so").write_bytes(b"altered")
        self.command(args, release, success=False)
        self.assertEqual(self.launch.resolve(), old)
        self.assertEqual((old.parent / "libonnxruntime.so").read_bytes(), b"fixture")



# Stub only Win32 APIs and the system PowerShell boundary. The installer still
# has to generate a working per-user deployment and protect the previous link.
WINDOWS = r'''
import ctypes, types

def folder(hwnd, number, token, flags, output):
    output.value = os.environ[{0x1c: "LOCALAPPDATA", 0x02: "MENU"}[number]]
    return 0

def directory(output, size):
    output.value = os.environ["SYSDIR"]
    return len(output.value)

ctypes.windll = types.SimpleNamespace(
    shell32=types.SimpleNamespace(IsUserAnAdmin=lambda: int(os.environ.get("ADMIN", 0)),
                                  SHGetFolderPathW=folder),
    kernel32=types.SimpleNamespace(GetSystemDirectoryW=directory))
'''

POWERSHELL = r'''
import os, pathlib, sys
script = sys.argv[-1]
assert "WScript.Shell" in script and "CreateShortcut" in script
assert "Bypass" not in script and "-NoProfile" in sys.argv
assert os.environ["HOME"] not in script
link = pathlib.Path(os.environ["MERC_LINK"])
target = pathlib.Path(os.environ["MERC_PROGRAM"])
assert target.is_file() and target.name == "mercurius.exe"
assert link.suffix == ".lnk" and link.parent != pathlib.Path(os.environ["MENU"])
link.write_text(str(target))
if os.environ.get("BAD_LINK"):
    sys.exit(1)
'''


class WindowsInstall(Fixture):
    def setUp(self):
        super().setUp()
        self.local = self.home / "Local"
        self.menu = self.home / "Start Menu/Programs"
        self.launch = self.menu / "Mercurius.lnk"
        self.settings = self.home / "Roaming/mercurius/settings.toml"
        self.model = self.local / "mercurius/models/model"
        self.env.update(SYSTEM="Windows", CPU="AMD64", LOCALAPPDATA=str(self.local),
                        SYSDIR=str(self.root / "System32"), MENU=str(self.menu),
                        HOST_TEST=MSVC, TRIPLE=MSVC, FILES=json.dumps(DLL))
        with (self.root / "sitecustomize.py").open("a") as stream:
            stream.write(WINDOWS + FAULTS)
        self.stub("py", 'test "$1" = -3 || exit 1\nshift\nexec python3 "$@"')
        (self.root / "powershell.py").write_text(POWERSHELL)
        exe = self.root / "System32/WindowsPowerShell/v1.0/powershell.exe"
        exe.parent.mkdir(parents=True)
        exe.write_text('#!/bin/sh\nexec python3 "$HOME/../powershell.py" "$@"\n')
        exe.chmod(0o755)

    def install(self, **env):
        return self.command(["py", "-3", "apps/desktop/scripts/install.py"], **env)

    def test_windows_junction_refused(self):
        with (self.root / "sitecustomize.py").open("a") as stream:
            stream.write("""
import pathlib, stat
original = pathlib.Path.lstat
def junction(self):
    info = original(self)
    if self.name == "Programs":
        return types.SimpleNamespace(st_file_attributes=stat.FILE_ATTRIBUTE_REPARSE_POINT,
                                     st_mode=info.st_mode)
    return info
pathlib.Path.lstat = junction
""")
        (self.local / "Programs").mkdir(parents=True)
        result = self.install(success=False)
        self.assertIn("Unexpected path", result.stderr)
        self.assertFalse(self.log.exists())

    def test_msvc_update_refusal_and_retry(self):
        for path in (self.settings, self.model):
            path.parent.mkdir(parents=True)
            path.write_text("personal")
        self.install(ADMIN="1", success=False)
        self.assertFalse(self.log.exists())
        self.install()
        old = Path(self.launch.read_text())
        self.assertTrue(old.is_relative_to(self.local / "Programs/Mercurius"))
        for name in DLL:
            self.assertEqual((old.parent / name).read_bytes(), b"fixture")
        for fault in [dict(EMPTY=DLL[-1]), dict(BAD_LINK="1"), dict(INTERRUPT="1")]:
            self.install(success=False, **fault)
            self.assertEqual(Path(self.launch.read_text()), old)
        self.install(CONTENT="new")
        self.assertEqual(Path(self.launch.read_text()).read_bytes(), b"new")
        self.assertEqual(old.read_bytes(), b"fixture")
        self.launch.write_text("another shortcut")
        self.install(success=False)
        self.assertEqual(self.launch.read_text(), "another shortcut")
        for path in (self.settings, self.model):
            self.assertEqual(path.read_text(), "personal")

    def test_extracted_mingw_package(self):
        self.env.update(SYSTEM="Linux", HOST_TEST="x86_64-unknown-linux-gnu")
        self.package(True)
        self.env.update(SYSTEM="Windows")
        unpack = self.root / "unpacked"
        with zipfile.ZipFile(next(self.dist.glob("*.zip"))) as archive:
            archive.extractall(unpack)
        (self.root / "cargo").unlink()
        self.command(["py", "-3", "install.py"], unpack / "mercurius-windows-x64")
        self.assertEqual(Path(self.launch.read_text()).read_bytes(), b"fixture")


if __name__ == "__main__":
    unittest.main()
