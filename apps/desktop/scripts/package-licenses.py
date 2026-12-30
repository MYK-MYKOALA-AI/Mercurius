"""Copy native notices and Cargo's target-specific runtime dependency notices."""
from pathlib import Path
import json
import shutil
import subprocess
import sys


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
                   p.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "NOTICE", "COPYRIGHT"))}
        if package["license_file"]:
            notices.add(folder / package["license_file"])
        if not notices:
            raise SystemExit(f"No licence text found for {name}. Check the dependency before packaging.")
        for path in notices:
            required(path, target_dir)
        entries.append(f"{name}  {package['license'] or 'See included licence file'}")
    if not entries:
        raise SystemExit("No Rust runtime dependencies found")
    (rust / "INDEX.txt").write_text("\n".join(sorted(entries)) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]))
