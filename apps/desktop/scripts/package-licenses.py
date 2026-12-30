"""Copy native notices and Cargo's target-specific runtime dependency notices."""
from pathlib import Path
import json
import shutil
import subprocess
import sys


NOTICE_NAMES = ("LICENSE", "LICENCE", "UNLICENSE", "COPYING", "NOTICE", "COPYRIGHT")
# These crates leave their licence text in the repository. Each entry was
# checked against the source at the crate's recorded commit. The version and
# licence must match exactly, so an update stops the build until it is reviewed.
# Files are relative to licenses/, or to the crate when prefixed with "crate:".
APACHE = "MIT OR Apache-2.0"
ACCESSKIT = ("Apache-2.0.txt", "upstream/accesskit/AUTHORS", "upstream/accesskit/COPYRIGHTS.txt",
             "upstream/accesskit/LICENSE.chromium", "upstream/accesskit/LICENSE-MIT.zbus")
EGUI = ("Apache-2.0.txt",)
REVIEWED = {
    ("accesskit", "0.25.2", APACHE): ACCESSKIT,
    ("accesskit_atspi_common", "0.21.2", APACHE): ACCESSKIT,
    ("accesskit_consumer", "0.39.3", APACHE): ACCESSKIT,
    ("accesskit_unix", "0.24.2", APACHE): ACCESSKIT,
    ("accesskit_windows", "0.35.3", APACHE): ACCESSKIT,
    ("accesskit_winit", "0.34.3", "Apache-2.0"): ACCESSKIT,
    ("clipboard-win", "5.5.0", "BSL-1.0"): ("upstream/BSL-1.0.txt",),
    ("dasp_sample", "0.11.0", APACHE): ("Apache-2.0.txt",),
    ("ecolor", "0.38.1", APACHE): EGUI,
    ("eframe", "0.38.1", APACHE): EGUI,
    ("egui", "0.38.1", APACHE): EGUI,
    ("egui-wgpu", "0.38.1", APACHE): EGUI,
    ("egui-winit", "0.38.1", APACHE): EGUI,
    ("egui_glow", "0.38.1", APACHE): EGUI,
    ("emath", "0.38.1", APACHE): EGUI,
    ("epaint", "0.38.1", APACHE): EGUI,
    ("epaint_default_fonts", "0.38.1", "(MIT OR Apache-2.0) AND OFL-1.1 AND Ubuntu-font-1.0"): (
        *EGUI, "upstream/egui-fonts/FONT-COPYRIGHTS.txt", "crate:fonts/Hack-Regular.txt",
        "crate:fonts/OFL.txt", "crate:fonts/UFL.txt", "crate:fonts/egui-icons.txt",
        "crate:fonts/emoji-icon-font-mit-license.txt"),
    ("profiling", "1.0.18", APACHE): ("Apache-2.0.txt",),
}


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
    entries, missing = [], []
    for package in runtime_packages(metadata):
        name = f"{package['name']}-{package['version']}"
        folder = Path(package["manifest_path"]).parent
        target_dir = rust / name
        target_dir.mkdir()
        notices = {p for p in folder.iterdir() if p.is_file() and
                   p.name.upper().startswith(NOTICE_NAMES)}
        if package["license_file"]:
            notices.add(folder / package["license_file"])
        reviewed = REVIEWED.get((package["name"], package["version"], package["license"]), ())
        notices.update(folder / file.removeprefix("crate:") if file.startswith("crate:")
                       else source / file for file in reviewed)
        if not notices:
            missing.append(f"{name} ({package['license']})")
        for path in notices:
            required(path, target_dir)
        entries.append(f"{name}  {package['license'] or 'See included licence file'}")
    if missing:
        raise SystemExit("No reviewed licence text for " + ", ".join(sorted(missing)) +
                         ". Check these dependencies before packaging.")
    if not entries:
        raise SystemExit("No Rust runtime dependencies found")
    (rust / "INDEX.txt").write_text("\n".join(sorted(entries)) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]))
