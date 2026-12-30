"""Build a clean, locked desktop release for source installation or archiving."""
import argparse
from http.client import HTTPException
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

import archives
from deployment import (DOCUMENTS, GNU, LINUX, MSVC, RUNTIME, check_type, digest,
                        host, inventory, verify)

APP = Path(__file__).resolve().parents[1]


def build(output, system, cross=False):
    native = LINUX if system == "linux" else MSVC
    target = GNU if cross else native
    if cross and native != LINUX:
        raise ValueError("Windows cross-packaging requires a Linux x86_64 host")
    if not shutil.which("cargo") or not shutil.which("rustc"):
        raise ValueError("Install stable Rust 1.95+ including Cargo and rustc, then retry")
    version = subprocess.check_output(["rustc", "-vV"], cwd=APP, text=True)
    if f"host: {native}" not in version.splitlines():
        raise ValueError(f"Select the native Rust toolchain for {native}")
    platform = "windows" if cross else system
    with tempfile.TemporaryDirectory(prefix="merc-") as scratch:
        work = Path(scratch).resolve()
        inputs = work / "archives"
        archives.prepare(inputs, [archives.LINUX if target == LINUX else archives.WINDOWS])
        env = os.environ.copy()
        for key in ("SHERPA_ONNX_LIB_DIR", "DOCS_RS"):
            env.pop(key, None)
        env["SHERPA_ONNX_ARCHIVE_DIR"] = str(inputs)
        # The sys crate copies libraries into the profile next to OUT_DIR.
        # Keep intermediate and final outputs together, even with Cargo overrides.
        for key in ("CARGO_TARGET_DIR", "CARGO_BUILD_TARGET_DIR", "CARGO_BUILD_BUILD_DIR"):
            env[key] = str(work / "target")
        subprocess.run(["cargo", "build", "--release", "--locked", "--target", target],
                       cwd=APP, env=env, check=True)
        release = work / "target" / target / "release"
        output.mkdir()
        for name in (*RUNTIME[platform], *DOCUMENTS):
            if name in DOCUMENTS:
                source = (APP if name == "README.md" else APP.parents[1]) / name
            else:
                source = release / name
            check_type(source)
            shutil.copy(source, output / name)
        subprocess.run([sys.executable, "scripts/package-licenses.py", target, output / "licenses"],
                       cwd=APP, env=env, check=True)
    manifest = inventory(output, platform)
    (output / "manifest.json").write_text(json.dumps(manifest, sort_keys=True), encoding="utf-8")
    verify(output, platform)


def anonymise(member):
    member.uid = member.gid = 0
    member.uname = member.gname = ""
    return member


def package(cross):
    system = host()
    windows = cross or system == "windows"
    name = "mercurius-windows-x64" if windows else "mercurius-linux-x86_64"
    dist = APP / "dist"
    dist.mkdir(exist_ok=True)
    check_type(dist, directory=True)
    with tempfile.TemporaryDirectory(dir=dist) as scratch:
        stage = Path(scratch) / name
        build(stage, system, cross)
        shutil.copy(APP / "scripts/packaged.py", stage / "install.py")
        shutil.copy(APP / "scripts/deployment.py", stage / "deployment.py")
        if windows:
            archive = Path(shutil.make_archive(str(stage), "zip", root_dir=scratch, base_dir=name))
        else:
            archive = stage.with_suffix(".tar.gz")
            with tarfile.open(archive, "w:gz") as bundle:
                bundle.add(stage, arcname=name, filter=anonymise)
        destination = dist / name
        final = dist / archive.name
        if os.path.lexists(final):
            check_type(final)
        # Retain previous expanded outputs, including any locally added files.
        if os.path.lexists(destination):
            check_type(destination, directory=True)
            backup = Path(tempfile.mkdtemp(prefix="previous-", dir=dist)) / name
            destination.rename(backup)
            print(f"Previous folder retained at {backup}")
        stage.rename(destination)
        archive.replace(final)
        print(f"{digest(final)}  {final.name}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("target", nargs="?", choices=["windows"])
    try:
        package(parser.parse_args().target == "windows")
    except (OSError, ValueError, HTTPException, subprocess.CalledProcessError) as error:
        sys.exit(f"Packaging failed: {error}")
