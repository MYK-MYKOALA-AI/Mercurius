"""Public synthetic bundler tests; no signing, Cocoa launch, provider or device access."""
from pathlib import Path
import tempfile, subprocess, unittest
ROOT=Path(__file__).resolve().parents[2]
THEMES=("amber","ocean","mint")
ART=("still","walk","think","jump","settle")
class KoaThemePackage(unittest.TestCase):
    def copy(self,src,out):
        return subprocess.run(["sh",str(ROOT/"scripts/copy-koa-theme-sets.sh"),str(src),str(out)],capture_output=True)
    def test_missing_pack_uses_legacy(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp);self.assertEqual(self.copy(p/"absent",p/"out").returncode,0);self.assertFalse((p/"out").exists())
    def test_incomplete_pack_and_symlink_are_rejected_before_copy(self):
        with tempfile.TemporaryDirectory() as tmp:
            p=Path(tmp);src=p/"pack";src.mkdir()
            self.assertNotEqual(self.copy(src,p/"out").returncode,0);self.assertFalse((p/"out").exists())
            link=p/"alias";link.symlink_to(src,target_is_directory=True)
            self.assertNotEqual(self.copy(link,p/"out").returncode,0)
    def test_exact_published_assets_and_credits_are_packaged(self):
        with tempfile.TemporaryDirectory() as tmp:
            out=Path(tmp)/"out";src=ROOT/"Resources/Koa/ThemeSets"
            result=self.copy(src,out);self.assertEqual(result.returncode,0,result.stderr)
            want={f"{t}/{a}.png" for t in THEMES for a in ART}|{"ARTWORK-CREDITS.txt"}
            self.assertEqual({str(p.relative_to(out)) for p in out.rglob("*") if p.is_file()},want)
            for name in want:self.assertEqual((out/name).read_bytes(),(src/name).read_bytes())
            self.assertNotEqual(self.copy(src,out).returncode,0)
if __name__=="__main__":unittest.main()
