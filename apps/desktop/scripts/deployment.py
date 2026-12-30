"""Shared per-user deployment. Uses only the Python standard library."""
import hashlib
from http.client import HTTPException
import json
import os
from pathlib import Path
import platform
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import uuid

LINUX = "x86_64-unknown-linux-gnu"
MSVC = "x86_64-pc-windows-msvc"
GNU = "x86_64-pc-windows-gnu"
RUNTIME = {
    "linux": ("mercurius", "libonnxruntime.so", "libsherpa-onnx-c-api.so"),
    "windows": ("mercurius.exe", "onnxruntime.dll", "onnxruntime_providers_shared.dll",
                "sherpa-onnx-c-api.dll"),
}
DOCUMENTS = ("README.md", "LICENSE", "THIRD-PARTY-NOTICES.md")
NOTICES = ("Apache-2.0.txt", "ONNX-Runtime-MIT.txt", "ThirdPartyNotices.txt",
           "Sherpa-dependencies.txt", "COMPONENTS.md")


def host():
    if sys.version_info < (3, 10):
        raise ValueError("Python 3.10 or later is required")
    if platform.machine().lower() not in ("x86_64", "amd64") or sys.maxsize <= 2**32:
        raise ValueError("Use a native x64 system and 64-bit Python")
    if platform.system() == "Linux" and platform.libc_ver()[0] == "glibc":
        if os.geteuid() == 0:
            raise ValueError("Run as your regular user, without sudo")
        return "linux"
    if platform.system() == "Windows":
        import ctypes
        if ctypes.windll.shell32.IsUserAnAdmin():
            raise ValueError("Run as your regular user, without administrator privileges")
        return "windows"
    raise ValueError("Requires Linux x86_64 with glibc or Windows x64")


def check_type(path, directory=False):
    info = path.lstat()
    if (getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
            or not (stat.S_ISDIR if directory else stat.S_ISREG)(info.st_mode)):
        raise ValueError(f"Unexpected path or link: {path}")
    if not directory and not info.st_size:
        raise ValueError(f"Empty file: {path}")


def digest(path):
    check_type(path)
    result = hashlib.sha256()
    with path.open("rb") as source:
        while chunk := source.read(1024 * 1024):
            result.update(chunk)
    return result.hexdigest()


def inventory(folder, system, *, packaged=False):
    """Enumerate actual files. Never use untrusted manifest paths to access the disk."""
    check_type(folder, directory=True)
    allowed = {*RUNTIME[system], *DOCUMENTS, "licenses", "manifest.json"}
    allowed.update(("install.py", "deployment.py") if packaged else (".launcher",))
    for child in folder.iterdir():
        if child.name not in allowed:
            raise ValueError(f"Unexpected file in Mercurius payload: {child}")
    files = {name: digest(folder / name) for name in (*RUNTIME[system], *DOCUMENTS)}
    terms = (folder / "THIRD-PARTY-NOTICES.md").read_text(encoding="utf-8")
    if not all(text in terms for text in (
        "SCOWL 2020.12.07", "Copyright 2000-2018 by Kevin Atkinson",
        "Permission to use, copy, modify, distribute and sell these word",
        '"as is" without express or implied warranty.',
    )):
        raise ValueError("Missing SCOWL notices")
    licences = folder / "licenses"
    check_type(licences, directory=True)
    if {path.name for path in licences.iterdir()} != {*NOTICES, "rust"}:
        raise ValueError("Unexpected or incomplete native notices")
    rust = licences / "rust"
    check_type(rust, directory=True)
    for name in NOTICES:
        files["licenses/" + name] = digest(licences / name)
    index = rust / "INDEX.txt"
    files["licenses/rust/INDEX.txt"] = digest(index)
    crates = set()
    for crate in rust.iterdir():
        if crate == index:
            continue
        check_type(crate, directory=True)
        for notice in crate.iterdir():
            files[notice.relative_to(folder).as_posix()] = digest(notice)
            crates.add(crate.name)
    entries = index.read_text(encoding="utf-8").splitlines()
    if not crates or crates != {entry.split("  ", 1)[0] for entry in entries}:
        raise ValueError("Incomplete Rust notices")
    return {"format": "mercurius-1", "system": system, "files": files}


def verify(folder, system, *, packaged=False):
    manifest = folder / "manifest.json"
    check_type(manifest)
    actual = inventory(folder, system, packaged=packaged)
    if json.loads(manifest.read_text(encoding="utf-8")) != actual:
        raise ValueError(f"Invalid package or wrong platform: {folder}")
    return actual


def ensure_directory(path):
    if not path.is_absolute() or ".." in path.parts:
        raise ValueError(f"Expected an absolute path: {path}")
    for part in (*reversed(path.parents), path):
        if not os.path.lexists(part):
            part.mkdir(mode=0o700)
        check_type(part, directory=True)


def windows_locations():
    import ctypes

    def folder(number):
        result = ctypes.create_unicode_buffer(260)
        if ctypes.windll.shell32.SHGetFolderPathW(None, number, None, 0, result) != 0:
            raise OSError("Cannot locate this user's Windows folders")
        return Path(result.value)

    # CSIDL_LOCAL_APPDATA and CSIDL_PROGRAMS, including relocated Start menus.
    return folder(0x1C) / "Programs/Mercurius", folder(0x02) / "Mercurius.lnk"


def shortcut(link, program):
    import ctypes

    directory = ctypes.create_unicode_buffer(32768)
    length = ctypes.windll.kernel32.GetSystemDirectoryW(directory, len(directory))
    if not 0 < length < len(directory):
        raise OSError("Cannot locate Windows PowerShell")
    powershell = Path(directory.value) / "WindowsPowerShell/v1.0/powershell.exe"
    script = """
    $ErrorActionPreference = 'Stop'
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($env:MERC_LINK)
    $link.TargetPath = $env:MERC_PROGRAM
    $link.WorkingDirectory = $env:MERC_FOLDER
    $link.Description = 'Mercurius'
    $link.Save()
    $saved = $shell.CreateShortcut($env:MERC_LINK)
    if (($saved.TargetPath -ne $env:MERC_PROGRAM) -or
        ($saved.WorkingDirectory -ne $env:MERC_FOLDER) -or
        (-not [string]::IsNullOrEmpty($saved.Arguments)) -or ($saved.Description -ne 'Mercurius')) {
        throw 'Could not verify the Mercurius shortcut'
    }
    """
    env = dict(os.environ, MERC_LINK=str(link), MERC_PROGRAM=str(program),
               MERC_FOLDER=str(program.parent))
    subprocess.run([str(powershell), "-NoProfile", "-NonInteractive", "-Command", script],
                   cwd=directory.value, env=env, check=True)


def locations(system):
    if system == "linux":
        # Some distributions mount /home through /var/home. Resolve only
        # ancestors, retaining link checks from the user directory down.
        home = Path.home()
        if not home.is_absolute() or ".." in home.parts or not home.name:
            raise ValueError("Expected an absolute user home directory")
        local = home.parent.resolve(strict=True) / home.name / ".local"
        return local / "opt/mercurius", local / "bin/mercurius"
    return windows_locations()


def launcher_record(launcher, system):
    previous = None
    if os.path.lexists(launcher):
        if system == "linux":
            if not launcher.is_symlink():
                raise ValueError(f"Unmanaged launcher: {launcher}")
            previous = os.readlink(launcher)
        else:
            previous = digest(launcher)
    return previous


def current(base, launcher, system):
    """Recognise only immutable versions and a launcher created for one of them."""
    previous = launcher_record(launcher, system)
    matched = False
    if os.path.lexists(base):
        check_type(base, directory=True)
        for version in base.iterdir():
            # A hard stop can leave an incomplete stage. Never delete its
            # contents, follow links, or count it as an active installation.
            if re.fullmatch(r"\.staging-[a-z0-9_]+", version.name):
                check_type(version, directory=True)
                continue
            if not re.fullmatch(r"version-[0-9a-f]{32}", version.name):
                raise ValueError(f"Unrecognised installation: {version}")
            check_type(version, directory=True)
            tag = version / ".launcher"
            if not os.path.lexists(tag):
                # The switch only happens after writing the record. If this
                # is actually the current launcher it will fail to match below.
                continue
            check_type(tag)
            expected = tag.read_text(encoding="utf-8")
            if system == "linux" and expected != str(version / "mercurius"):
                raise ValueError(f"Unrecognised launcher record: {tag}")
            if expected == previous:
                verify(version, system)
                matched = True
    if previous is not None and not matched:
        raise ValueError(f"Refusing to replace an unmanaged launcher: {launcher}")
    return previous


def stage_package(source, output, system):
    contents = verify(source, system, packaged=True)
    output.mkdir()
    for name in (*contents["files"], "manifest.json"):
        destination = output / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source / name, destination)


def install(system, populate):
    base, launcher = locations(system)
    ensure_directory(base.parent)
    ensure_directory(launcher.parent)
    lock = base.parent / ".mercurius-install.lock"
    try:
        lock.mkdir(mode=0o700)
    except FileExistsError:
        raise ValueError(f"Another install may be running. Check {lock} before retrying.") from None
    try:
        previous = current(base, launcher, system)
        base.mkdir(mode=0o700, exist_ok=True)
        # Both stages live on their respective destination volumes. Keep all
        # previous versions intact, including files in use by a running process.
        with tempfile.TemporaryDirectory(prefix=".staging-", dir=base) as work:
            stage = Path(work) / "payload"
            populate(stage, system)
            verify(stage, system)
            if system == "linux":
                (stage / "mercurius").chmod(0o755)
            version = base / ("version-" + uuid.uuid4().hex)
            stage.rename(version)
        try:
            with tempfile.TemporaryDirectory(dir=launcher.parent) as scratch:
                candidate = Path(scratch) / launcher.name
                program = version / RUNTIME[system][0]
                if system == "linux":
                    candidate.symlink_to(program)
                    if not candidate.samefile(program) or not os.access(candidate, os.X_OK):
                        raise ValueError("Cannot execute the installed program at this location")
                    record = str(program)
                else:
                    shortcut(candidate, program)
                    record = digest(candidate)
                # A killed installer must leave either no record or a complete
                # one. The launcher still targets the old version at this point.
                pending = version / ".launcher.tmp"
                with pending.open("x", encoding="utf-8") as stream:
                    stream.write(record)
                    stream.flush()
                    os.fsync(stream.fileno())
                pending.replace(version / ".launcher")
                ensure_directory(base.parent)
                ensure_directory(launcher.parent)
                if current(base, launcher, system) != previous:
                    raise ValueError("Launcher changed during installation")
                verify(version, system)
                if launcher_record(candidate, system) != record:
                    raise ValueError("Staged launcher changed during installation")
                if previous is not None:
                    candidate.replace(launcher)
                elif system == "linux":
                    launcher.symlink_to(program)  # exclusive creation
                else:
                    candidate.rename(launcher)  # Windows refuses an existing destination
        except BaseException:
            # An interruption may arrive after the atomic switch. Never remove
            # its target, even when we cannot inspect the final launcher.
            if launcher_record(launcher, system) == previous:
                shutil.rmtree(version)
            raise
    finally:
        lock.rmdir()
    print(f"Installed {version}\nLaunch via {launcher}. Quit and reopen if already running.")


def run(populate):
    try:
        install(host(), populate)
    except (OSError, ValueError, HTTPException, subprocess.CalledProcessError) as error:
        sys.exit(f"Installation failed: {error}")
