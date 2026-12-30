"""Copy native notices and Cargo's target-specific runtime dependency notices."""
from pathlib import Path
import json
import re
import shutil
import subprocess
import sys


NOTICE_NAMES = ("LICENSE", "LICENCE", "UNLICENSE", "COPYING", "NOTICE", "COPYRIGHT")
# Some crates leave their licence text in the repository. These texts apply
# as written, without a per-project copyright line. MIT is not one of them.
SHARED = {"Apache-2.0": "Apache-2.0.txt", "BSL-1.0": "BSL-1.0.txt"}
# Terms that need every listed file. Recheck when the crate's licence changes.
REVIEWED = {
    ("epaint_default_fonts", "(MIT OR Apache-2.0) AND OFL-1.1 AND Ubuntu-font-1.0"): (
        "Apache-2.0", ("Hack-Regular.txt", "OFL.txt", "UFL.txt", "egui-icons.txt",
                       "emoji-icon-font-mit-license.txt")),
}


def shared_choice(licence):
    """Pick a shared text only when the licence offers it on its own."""
    choices = re.split(r"\s+OR\s+|/", licence or "")
    return next((name for name in SHARED if name in choices), None)


def required(source, destination):
    if not source.is_file() or not source.stat().st_size:
        raise SystemExit(f"Missing or empty licence file: {source.name}")
    shutil.copyfile(source, destination / source.name)


def runtime_packages(metadata):
    nodes = {node["id"]: node for node in metadata["resolve"]["nodes"]}
    packages = {p["id"]: p for p in metadata["packages"]}
    pending = [metadata["resolve"]["root"]]
    seen = set()
    while pending:
        key = pending.pop()
        if key in seen:
            continue
        seen.add(key)
        package = packages[key]
        if any("proc-macro" in target["kind"] for target in package["targets"]):
            continue
        if package["source"]:
            yield package
        for edge in nodes[key]["deps"]:
            if any(kind["kind"] is None for kind in edge["dep_kinds"]):
                pending.append(edge["pkg"])


def main(target, output):
    output.mkdir()
    source = Path("licenses")
    for name in ("Apache-2.0.txt", "ONNX-Runtime-MIT.txt", "ThirdPartyNotices.txt",
                 "Sherpa-dependencies.txt", "COMPONENTS.md"):
        required(source / name, output)
    metadata = json.loads(subprocess.check_output([
        "cargo", "metadata", "--locked", "--offline", "--format-version", "1",
        "--filter-platform", target,
    ]))
    rust = output / "rust"
    rust.mkdir()
    entries = []
    for package in runtime_packages(metadata):
        name = f"{package['name']}-{package['version']}"
        folder = Path(package["manifest_path"]).parent
        target_dir = rust / name
        target_dir.mkdir()
        notices = {p for p in folder.iterdir() if p.is_file() and
                   p.name.upper().startswith(NOTICE_NAMES)}
        if package["license_file"]:
            notices.add(folder / package["license_file"])
        entry = f"{name}  {package['license'] or 'See included licence file'}"
        chosen, fonts = REVIEWED.get((package["name"], package["license"]), (None, ()))
        notices.update(folder / "fonts" / font for font in fonts)
        if not notices:
            chosen = shared_choice(package["license"])
            if not chosen:
                raise SystemExit(f"No licence text found for {name}. Check the dependency before packaging.")
        if chosen:
            notices.add(source / SHARED[chosen])
            entry += f" (used under {chosen})"
        for path in notices:
            required(path, target_dir)
        entries.append(entry)
    if not entries:
        raise SystemExit("No Rust runtime dependencies found")
    (rust / "INDEX.txt").write_text("\n".join(sorted(entries)) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]))
