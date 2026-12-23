"""Build Debug slices from one snapshot, keeping SwiftPM's incremental state."""
import fcntl
import filecmp
import re
import shutil
import subprocess
import sys
from pathlib import Path


def sync_file(source, destination):
    if destination.is_file() and filecmp.cmp(source, destination, shallow=False):
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, destination)


def sync_sources(snapshot, staged):
    remaining = set(staged.rglob("*.swift"))
    for source in snapshot.rglob("*.swift"):
        destination = staged / source.relative_to(snapshot)
        sync_file(source, destination)
        remaining.discard(destination)
    for removed in remaining:
        removed.unlink()


def build(work, arches):
    cache = Path(".build/debug-app")
    cache.mkdir(parents=True, exist_ok=True)
    with (cache / "build.lock").open("a") as lock:
        # Keep concurrent builds from changing the staged inputs or linked binary.
        fcntl.flock(lock, fcntl.LOCK_EX)
        sync_sources(work / "Wayline", cache / "Wayline")
        sync_file(Path("Scripts/DebugApp/Package.swift"), cache / "Package.swift")
        sync_file(Path("Packages/WaylineKit/Package.resolved"), cache / "Package.resolved")
        command = ["xcrun", "swift", "build", "--package-path", str(cache)]
        developer = subprocess.check_output(["xcode-select", "-p"], text=True).strip()
        if developer.endswith("/CommandLineTools") and "Swift version 6.4." in subprocess.check_output(
            ["swift", "--version"], text=True, stderr=subprocess.STDOUT
        ):
            command.extend(["--build-system", "native"])
        for arch in arches:
            triple = f"{arch}-apple-macosx15.0"
            args = [*command, "--triple", triple, "-Xswiftc", "-target", "-Xswiftc", triple]
            subprocess.run([*args, "-j", "4", "--product", "Wayline"], check=True)
            bin_dir = subprocess.check_output([*args, "--show-bin-path"], text=True).strip()
            destination = work / arch
            destination.mkdir(exist_ok=True)
            binary = destination / "Wayline"
            shutil.copy2(Path(bin_dir) / "Wayline", binary)
            # Match the system-only Swift search path of the bundled app.
            commands = subprocess.check_output(["otool", "-l", binary], text=True)
            paths = re.findall(r"cmd LC_RPATH\s+cmdsize \d+\s+path (.+) \(offset", commands)
            for path in paths:
                if path != "/usr/lib/swift":
                    subprocess.run(["xcrun", "install_name_tool", "-delete_rpath", path, binary], check=True)


if __name__ == "__main__":
    build(Path(sys.argv[1]), sys.argv[2:])
