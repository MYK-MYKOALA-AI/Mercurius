#!/usr/bin/env python3
"""Build first-party theme PNG strips from the optional koa_motion_sets.py render directory."""
import argparse, json, tempfile
from pathlib import Path
from PIL import Image

THEMES = {"Flux":"amber", "Alloy":"ocean", "Matrix":"mint"}
COUNTS = {"walk":24, "think":48, "jump":36, "settle":36, "still":1}
CREDIT = """Mercurius and Koa artwork by MyKoala. Modified rig, materials and animation. CC BY 4.0: https://creativecommons.org/licenses/by/4.0/
Source: https://github.com/MYK-MYKOALA-AI/Mercurius/tree/438c701f069ab8c154e4ef5bf5adaa2b99190854/Design/Koa
Trademark rights reserved.
"""
def build(src, out):
    if out.exists() or out.is_symlink(): raise ValueError("choose a new output directory")
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        root=Path(tmp)/"ThemeSets";root.mkdir()
        for label, code in THEMES.items():
            loc=src/label; meta=json.loads((loc/"manifest.json").read_text())
            size=meta["source_size"]
            if meta["theme"]!=label or meta["rate"]!=24 or not 144<=size<=512: raise ValueError(label)
            if (loc/"still.png").read_bytes()!=(loc/"settle"/"36.png").read_bytes(): raise ValueError("rest pose mismatch")
            dest=root/code;dest.mkdir()
            for art, count in COUNTS.items():
                strip=Image.new("RGBA",(144*count,144));poses=[]
                for index in range(count):
                    frame=loc/("still.png" if art=="still" else f"{art}/{index+1:02d}.png")
                    with Image.open(frame) as im:
                        if im.format!="PNG" or im.size!=(size,size) or im.mode!="RGBA": raise ValueError(str(frame))
                        pose=im.convert("RGBa").resize((144,144),Image.Resampling.LANCZOS).convert("RGBA")
                        if pose.getchannel("A").getextrema()!=(0,255): raise ValueError("missing transparency")
                        poses.append(pose.tobytes());strip.paste(pose,(index*144,0))
                target=dest/(art+".png");strip.save(target,optimize=True)
                with Image.open(target) as checked:
                    for i, pixels in enumerate(poses):
                        if checked.crop((144*i,0,144*(i+1),144)).tobytes()!=pixels: raise ValueError("strip pixel mismatch")
        (root/"ARTWORK-CREDITS.txt").write_text(CREDIT,encoding="utf-8")
        root.rename(out)
if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("frames",type=Path);p.add_argument("new_output",type=Path)
    a=p.parse_args();build(a.frames,a.new_output)
