"""Cache the three independently built parts of the Debug app bundle."""
import fcntl
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def files_under(root):
    if root.is_file():
        yield root
        return
    for directory, dirs, names in os.walk(root):
        dirs[:] = sorted(name for name in dirs if name != ".build")
        for name in sorted(names):
            yield Path(directory) / name


def digest_files(inputs):
    digest = hashlib.sha256()
    for root in inputs:
        root = Path(root)
        if not root.exists():
            raise FileNotFoundError(root)
        for path in files_under(root):
            digest.update(os.fsencode(path.relative_to(root)))
            digest.update(b"\0")
            digest.update((path.stat().st_mode & 0o777).to_bytes(2, "big"))
            with path.open("rb") as stream:
                content = hashlib.sha256()
                for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                    content.update(chunk)
            digest.update(content.digest())
    return digest.hexdigest()


def package(cache, name, settings, inputs, command, out, env):
    slot = cache / name
    payload = slot / "Contents"
    record = slot / "manifest.json"
    settings_hash = hashlib.sha256(json.dumps(settings, sort_keys=True).encode()).hexdigest()
    key = [settings_hash, digest_files(inputs)]
    valid = False
    if record.is_file() and payload.is_dir():
        try:
            manifest = json.loads(record.read_text())
            valid = manifest == [key, digest_files([payload])]
        except (ValueError, OSError):
            pass
    if not valid:
        print(f"Debug packaging: building {name}", flush=True)
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            staging = Path(tmp)
            built = staging / "Contents"
            built.mkdir()
            subprocess.run(command(built, staging), env=env, check=True)
            if digest_files(inputs) != key[1]:
                raise SystemExit(f"{name} inputs changed during packaging; retry build")
            (staging / "manifest.json").write_text(json.dumps([key, digest_files([built])]))
            # Only complete entries are visible under the lock. The app is still staged.
            if slot.exists():
                shutil.rmtree(slot)
            slot.mkdir()
            built.rename(payload)
            (staging / "manifest.json").rename(record)
    else:
        print(f"Debug packaging: reusing {name}", flush=True)
    shutil.copytree(payload, out, dirs_exist_ok=True)


def output(*args, **options):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT, **options).strip()


def tool_info(names, env):
    tools = []
    for name in names:
        path = Path(shutil.which(name, path=env["PATH"]) or name).resolve(strict=True)
        stat = path.stat()
        tools.append([str(path), stat.st_size, stat.st_mtime_ns])
    return tools


def main(resources, out):
    cache = Path(".build/debug-packaging")
    cache.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CONFIGURATION="Debug")
    sdk = [output("xcode-select", "-p"), output("xcrun", "--show-sdk-path", "--sdk", "macosx"),
           output("xcrun", "--sdk", "macosx", "--show-sdk-build-version")]
    tools = [sdk, os.uname().release, {k: env.get(k) for k in ("DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS",
                                            "MACOSX_DEPLOYMENT_TARGET", "SWIFT_EXEC", "CC", "CXX")}]
    tools.append(tool_info(["xcrun", "python3", "plutil"], env))
    common = ["Scripts/package-debug.py", "Scripts/build.sh"]
    arch = env.get("WAYLINE_SLICE", "universal")
    signing = [tools, arch, env["WAYLINE_BUILD_IDENTITY"], tool_info(["codesign", "otool"], env)]
    with (cache / "build.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        catalog = subprocess.run(["xcrun", "--find", "xcstringstool"], capture_output=True, text=True)
        package(cache, "resources", [tools, sys.version, catalog.stdout.strip(), tool_info(["iconutil"], env)],
                [*common, resources, "Scripts/package-resources.sh", "Scripts/compile-string-catalog.py"],
                lambda dest, tmp: ["bash", "Scripts/package-resources.sh", resources, dest, tmp], out, env)

        go_env = dict(env, PATH="/opt/homebrew/bin:/usr/local/bin:" + env["PATH"], GOWORK="off")
        # A Debug core should depend on core inputs, not unrelated changes to the Git tree.
        flags = output("go", "env", "GOFLAGS", cwd="WaylineCore", env=go_env)
        go_env["GOFLAGS"] = (flags + " -buildvcs=false").strip()
        go_settings = output("go", "env", "-json", "GOVERSION", "GOROOT", "GOFLAGS", "GOTOOLCHAIN",
                             "GOEXPERIMENT", "GOAMD64", "GOARM64", "CC", "CXX", "CGO_CPPFLAGS",
                             "CGO_CXXFLAGS", cwd="WaylineCore", env=go_env)
        package(cache, "core-" + arch, [signing, go_settings, tool_info(["go"], go_env),
                                        output("xcrun", "clang", "--version")],
                [*common, "WaylineCore", "Configuration/GeoIP", "Scripts/embed-core.sh", "Scripts/signing.py"],
                lambda dest, _: ["Scripts/embed-core.sh", dest], out, go_env)

        kit = Path("Packages/WaylineKit")
        package(cache, "helper-" + arch, [signing, output("xcrun", "swift", "--version")],
                [*common, kit / "Package.swift", kit / "Package.resolved", kit / "Sources",
                 "Configuration/local.wayline.helper.dev.plist", "Scripts/embed-helper.sh", "Scripts/signing.py"],
                lambda dest, _: ["Scripts/embed-helper.sh", dest], out, env)


if __name__ == "__main__":
    main(*map(Path, sys.argv[1:]))
