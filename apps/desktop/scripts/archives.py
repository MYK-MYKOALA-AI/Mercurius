"""Prepare private, verified inputs for sherpa-onnx-sys. Never execute or unpack here."""
import argparse
import hashlib
from http.client import HTTPException
import os
from pathlib import Path
import shutil
import urllib.request

LINUX = "sherpa-onnx-v2.0.4-linux-x64-shared-lib.tar.bz2"
WINDOWS = "sherpa-onnx-v2.0.4-win-x64-shared-MT-Release-lib.tar.bz2"
SHA256 = {
    LINUX: "aa6c181dc00285bb56ad0c9d7dcce77e536d44e265f96cb87da29cc8761ab242",
    WINDOWS: "895a0160132486804490370626028fc97eac9c2fa3fcf6284b838ebbe4d15050",
}
BASE = "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/"


def source(name):
    supplied = os.environ.get("SHERPA_ONNX_ARCHIVE_DIR")
    if supplied is not None:
        path = Path(supplied) / name
        if not supplied or path.is_symlink() or not path.is_file():
            raise OSError(f"Missing regular archive in SHERPA_ONNX_ARCHIVE_DIR: {name}")
        return path.open("rb")
    if os.environ.get("CARGO_NET_OFFLINE", "").lower() in ("true", "1"):
        raise OSError("Offline build needs SHERPA_ONNX_ARCHIVE_DIR")
    return urllib.request.urlopen(BASE + name, timeout=60)


def prepare(directory, names=(LINUX, WINDOWS)):
    directory.mkdir(mode=0o700)
    try:
        for name in names:
            expected = SHA256[name]
            digest = hashlib.sha256()
            size = 0
            with source(name) as stream, (directory / name).open("xb") as output:
                while chunk := stream.read(1024 * 1024):
                    size += len(chunk)
                    if size > 256 * 1024 * 1024:
                        raise OSError(f"Oversized archive: {name}")
                    digest.update(chunk)
                    output.write(chunk)
            if digest.hexdigest() != expected:
                raise OSError(f"SHA-256 mismatch for {name}")
    except BaseException:
        shutil.rmtree(directory)
        raise


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="new directory for both pinned archives")
    args = parser.parse_args()
    try:
        prepare(args.directory)
    except (OSError, HTTPException) as error:
        parser.error(str(error))
    print(f"Verified both archives in {args.directory}")
