"""POSIX harness for the public commands. No network, host installs or real toolchain."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1]
LINUX = "x86_64-unknown-linux-gnu"
MSVC = "x86_64-pc-windows-msvc"
GNU = "x86_64-pc-windows-gnu"
SO = ["mercurius", "libonnxruntime.so", "libsherpa-onnx-c-api.so"]
DLL = ["mercurius.exe", "onnxruntime.dll", "onnxruntime_providers_shared.dll", "sherpa-onnx-c-api.dll"]

CARGO = r'''
import json, os, pathlib, sys
P = pathlib.Path
env = os.environ
assert P.cwd() == P(env["APP"])
assert "DOCS_RS" not in env and "SHERPA_ONNX_LIB_DIR" not in env
target = P(env["CARGO_TARGET_DIR"])
assert env["CARGO_BUILD_BUILD_DIR"] == env["CARGO_BUILD_TARGET_DIR"] == str(target)
assert target.is_absolute() and target != P(env["APP"]) / "target"
args = sys.argv[1:]
assert "--locked" in args
if args[0] == "metadata":
    assert "--offline" in args and args[args.index("--filter-platform")+1] == env["TRIPLE"]
    print(P("fixture.json").read_text())
else:
    assert args[0] == "build" and "--release" in args
    triple = args[args.index("--target")+1]
    assert triple == env["TRIPLE"]
    path = P(env["SHERPA_ONNX_ARCHIVE_DIR"])
    assert path != P(env["CACHE"]) and len(list(path.iterdir())) == 1
    assert ("linux-x64" if "linux" in triple else "win-x64") in next(path.iterdir()).name
    assert not target.exists() or not list(target.iterdir())
    P(env["LOG"]).write_text(str(target))
    if env.get("REPLACE_LAUNCHER"):
        launcher = P(env["REPLACE_LAUNCHER"])
        launcher.unlink()
        launcher.write_text("new owner")
    if env.get("FAIL"):
        sys.exit(7)
    release = target / triple / "release"
    release.mkdir(parents=True)
    for name in json.loads(env["FILES"]):
        f = release / name
        f.write_bytes(b"" if name == env.get("EMPTY") else env.get("CONTENT","fixture").encode())
        f.chmod(0o755)
'''

PLATFORM = r'''
import os, platform
platform.system = lambda: os.environ["SYSTEM"]
platform.machine = lambda: os.environ.get("CPU", "x86_64")
platform.libc_ver = lambda: ("glibc", "2.40")
os.geteuid = lambda: int(os.environ.get("UID_TEST", "1000"))
'''


class Fixture(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve() / "Épreuve & 資料"
        self.app = self.root / "apps" / "desktop"
        self.home = self.root / "Home ' & 文"
        self.home.mkdir(parents=True)
        self.dist = self.app / "dist"
        self.log = self.root / "build-log"
        scripts = self.app / "scripts"
        shutil.copytree(SOURCE / "scripts", scripts)
        for name in ("README.md", "Cargo.lock", "Cargo.toml"):
            shutil.copy(SOURCE / name, self.app)
        for name in ("LICENSE", "THIRD-PARTY-NOTICES.md"):
            shutil.copy(SOURCE.parents[1] / name, self.root)
        shutil.copytree(SOURCE / "licenses", self.app / "licenses")
        self.cache = self.root / "cache"
        self.cache.mkdir()
        helper = scripts / "archives.py"
        source = helper.read_text()
        for name, digest in re.findall(r"\| (sherpa-onnx-v2\.0\.4-(?:win|linux)-x64-\S+) \| (\w{64})",
                                       (self.app / "licenses/COMPONENTS.md").read_text()):
            (self.cache / name).write_bytes(name.encode())
            source = source.replace(digest, hashlib.sha256(name.encode()).hexdigest())
        helper.write_text(source)
        self.env = dict(HOME=str(self.home), APP=str(self.app), SYSTEM="Linux", LOG=str(self.log),
                        PATH=str(self.root), PYTHONPATH=str(self.root),
                        PYTHONDONTWRITEBYTECODE="1", PYTHONUTF8="1", DOCS_RS="1",
                        SHERPA_ONNX_LIB_DIR="untrusted", SHERPA_ONNX_ARCHIVE_DIR=str(self.cache),
                        CARGO_NET_OFFLINE="true", CACHE=str(self.cache), TRIPLE=LINUX, FILES=json.dumps(SO),
                        CARGO_TARGET_DIR="old", CARGO_BUILD_BUILD_DIR="old", CARGO_BUILD_TARGET_DIR="old")
        (self.root / "sitecustomize.py").write_text(PLATFORM)
        (self.root / "python3").symlink_to(sys.executable)
        (self.root / "dirname").symlink_to(shutil.which("dirname"))
        self.stub("rustc", 'echo "host: ${HOST_TEST:-x86_64-unknown-linux-gnu}"')
        self.stub("cargo", 'exec python3 "$APP/fake-cargo.py" "$@"')
        (self.app / "fake-cargo.py").write_text(CARGO)
        (self.app / "fixture.json").write_text(
            '{"packages":[{"id":"example","name":"example","version":"1","source":"registry",'
            '"license":"MIT","license_file":null,"targets":[{"kind":["lib"]}],'
            '"manifest_path":"example/Cargo.toml"}],"resolve":{"root":"example",'
            '"nodes":[{"id":"example","deps":[]}]}}'
        )
        (self.app / "example").mkdir()
        (self.app / "example/LICENSE").write_text("Example MIT text")

    def stub(self, name, command):
        path = self.root / name
        path.write_text("#!/bin/sh\n" + command + "\n")
        path.chmod(0o755)

    def command(self, args, cwd=None, success=True, **env):
        result = subprocess.run(args, cwd=cwd or self.root, env={**self.env, **env},
                                text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def package(self, windows=False, **kwargs):
        return self.command(["/bin/sh", self.app / "scripts/package.sh", *(["windows"] if windows else [])],
                            TRIPLE=GNU if windows else LINUX, FILES=json.dumps(DLL if windows else SO),
                            **kwargs)
