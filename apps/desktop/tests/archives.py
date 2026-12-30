"""Offline archive CLI checks. Replace only the pins in a disposable script copy."""
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

APP = Path(__file__).resolve().parents[1]


class Archives(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.script = self.root / "archives.py"
        self.output = self.root / "verified"
        source = (APP / "scripts/archives.py").read_text()
        components = (APP / "licenses/COMPONENTS.md").read_text()
        pins = re.findall(r"\| (sherpa-onnx-v2\.0\.4-(?:win|linux)-x64-\S+) \| (\w{64})", components)
        self.assertEqual(len(pins), 2)
        self.inputs = []
        for name, digest in pins:
            self.assertIn(name, source)
            self.assertIn(digest, source)
            path = self.root / name
            path.write_bytes(name.encode())
            self.inputs.append(path)
            source = source.replace(digest, hashlib.sha256(path.read_bytes()).hexdigest())
        self.script.write_text(source)

    def fetch(self):
        return subprocess.run([sys.executable, self.script, self.output],
                              env=dict(os.environ, SHERPA_ONNX_ARCHIVE_DIR=str(self.root)),
                              text=True, capture_output=True)

    def test_pair_is_verified_before_publication_and_never_reused(self):
        result = self.fetch()
        self.assertEqual(result.returncode, 0, result.stderr)
        for path in self.inputs:
            self.assertEqual((self.output / path.name).read_bytes(), path.read_bytes())
        self.assertNotEqual(self.fetch().returncode, 0)

    def test_download_and_offline_refusal_without_a_cache(self):
        (self.root / "sitecustomize.py").write_text("""
import io, urllib.request
def download(url, timeout):
    assert url.startswith("https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/")
    return io.BytesIO(url.rsplit("/", 1)[1].encode())
urllib.request.urlopen = download
""")
        env = dict(PYTHONPATH=str(self.root), PYTHONUTF8="1", CARGO_NET_OFFLINE="true")
        args = [sys.executable, self.script, self.output]
        result = subprocess.run(args, env=env, capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.output.exists())
        del env["CARGO_NET_OFFLINE"]
        result = subprocess.run(args, env=env, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(list(self.output.iterdir())), 2)

    def test_bad_second_input_never_leaves_a_partial_set(self):
        path = self.inputs[1]
        for data in [b"", b"wrong", None]:
            if data is None:
                path.unlink()
            else:
                path.write_bytes(data)
            self.assertNotEqual(self.fetch().returncode, 0)
            self.assertFalse(self.output.exists())


if __name__ == "__main__":
    unittest.main()
