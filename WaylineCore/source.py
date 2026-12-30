"""Prepare the exact, offline-buildable Go tree used for a release slice."""
import fcntl
import gzip
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile


# Each digest pins the input to that step, including prior patches to the same file.
PATCHES = [
    ("rules/logic/logic.go", "75f7c471671df71a71dea411d3868a975e3f427b50dffd9e3cdf28d79de583cb",
     Path(__file__).resolve().with_name("mihomo-logic-children.patch")),
    ("rules/provider/provider.go", "ec6e3ec5314b09bb33206ae0f01d1865533a406f718697cfeb0979445c004295",
     Path(__file__).resolve().with_name("mihomo-rule-resource.patch")),
    ("component/resource/fetcher.go", "647fdd5906c41202974577ff96a00ebc6bda441ae3e9d7717037cedff4eee903",
     Path(__file__).resolve().with_name("mihomo-fetcher-vehicle.patch")),
    ("common/convert/v.go", "58c84ddb24a53aeef5a39e365cd85dcc89714a54d96b2b2759369b472ee58507",
     Path(__file__).resolve().with_name("mihomo-v-fingerprint.patch")),
    ("common/convert/converter.go", "daea007f98cbc3c7f90f4c58c75c09594e53a6b84cf99948e08e5445eeaec776",
     Path(__file__).resolve().with_name("mihomo-converter-fingerprint.patch")),
    ("adapter/provider/override.go", "6f8a3373ba433085908e87801f953aa79704ac0a364d562bc305f430ebb1e087",
     Path(__file__).resolve().with_name("mihomo-provider-member.patch")),
    ("tunnel/statistic/manager.go", "508daa254d05b6414e899e4eb154cb3b83572d6223e5662da9463728cb588886",
     Path(__file__).resolve().with_name("mihomo-traffic.patch")),
    ("adapter/outbound/util.go", "c42807c260a16bacc2cce5d9a1195cb38f76d8b6791a7c5c5c4fd9bfbf0a7d4b",
     Path(__file__).resolve().with_name("mihomo-udp-resolver.patch")),
    ("adapter/outbound/shadowsocks.go", "6ed8703378c3e3ac6f924ce9e36210c85883cb5457b42185f45701ffe066b267",
     Path(__file__).resolve().with_name("mihomo-ss-dns.patch")),
    ("adapter/outbound/base.go", "3fa3ca60847a87c524e300e182ef54d8bd8a8e0c949ff0aae784412704604bb0",
     Path(__file__).resolve().with_name("mihomo-node-dns.patch")),
    ("common/queue/queue.go", "dce56d5c8e57c4a5df35c2960ced52ee19b4441864e9908692c3321be84e71de",
     Path(__file__).resolve().with_name("mihomo-health-queue.patch")),
    ("adapter/provider/healthcheck.go", "b3108ef1530c2bb28ff75928c64dc7150e68e2bb38f4f82e110ebdaff1801c64",
     Path(__file__).resolve().with_name("mihomo-health-snapshot.patch")),
    ("adapter/outboundgroup/selector.go", "db50ca838305e1fef4cad4b1d2a070b7043af6a61ef1192bf5516cb9553b6019",
     Path(__file__).resolve().with_name("mihomo-selector.patch")),
    ("tunnel/tunnel.go", "9248f1e12b2db0abd17babcaf82a0b8333d76f44021ecabc62a41bd3c0b87771",
     Path(__file__).resolve().with_name("mihomo-tcp-timeout.patch")),
    ("tunnel/tunnel.go", "5ea1fd5320749be788ddc4b970befe393f7f9c93387470f87c90ec9b88b0c5d3",
     Path(__file__).resolve().with_name("mihomo-service.patch")),
]


def vendor(root, dest):
    subprocess.run(["go", "mod", "verify"], cwd=root, check=True)
    subprocess.run(["go", "mod", "vendor", "-o", dest], cwd=root, check=True)
    upstream = dest / "github.com/metacubex/mihomo"
    for name, digest, patch in PATCHES:
        if hashlib.sha256((upstream / name).read_bytes()).hexdigest() != digest:
            sys.exit(f"Mihomo {name} changed. Review {patch.name}.")
        subprocess.run(["/usr/bin/patch", "-p1", "-i", patch], cwd=upstream, check=True)


def development_vendor():
    root = Path(__file__).resolve().parent
    cache = root / ".build" / "dependencies"
    cache.mkdir(parents=True, exist_ok=True)
    key = hashlib.sha256(subprocess.check_output(["go", "env", "GOVERSION"], cwd=root))
    patches = [path for _, _, path in PATCHES]
    for path in [root / "go.mod", root / "go.sum", *patches, Path(__file__), *sorted(root.glob("*.go"))]:
        key.update(hashlib.sha256(path.read_bytes()).digest())
    target = cache / key.hexdigest()
    with (cache / "lock").open("a") as lock, tempfile.TemporaryDirectory(dir=cache) as scratch:
        fcntl.flock(lock, fcntl.LOCK_EX)
        link = root / "vendor"
        if link.is_symlink() and link.resolve() == target and target.is_dir():
            return
        staged = Path(scratch) / "vendor"
        if not target.is_dir():
            vendor(root, staged)
            staged.rename(target)
        # Publish a complete dependency tree without disrupting concurrent Go builds.
        staged.symlink_to(os.path.relpath(target, root))
        staged.replace(link)


def prepare(work):
    root = work / "WaylineCore"
    root.mkdir()
    # Exclude caches, ignored fixtures and private files. Reject untracked Go inputs.
    files = set(subprocess.check_output(["git", "ls-files", "--", "*.go"], text=True).splitlines())
    if files != {p.name for p in Path(".").glob("*.go")}:
        sys.exit("WaylineCore 的 Go 源文件与 Git 清单不一致，请检查新增或缺失的源码。")
    for name in files | {"go.mod", "go.sum", "compile.sh", "SOURCE.txt", "Go-LICENSE"}:
        if Path(name).is_symlink():
            sys.exit(f"拒绝打包符号链接 {name}")
        shutil.copyfile(name, root / name)
    (root / "compile.sh").chmod(0o755)
    vendor(root, root / "vendor")
    shutil.copyfile(root / "vendor/github.com/metacubex/mihomo/LICENSE", root / "COPYING")
    # The offline country test uses the same database as the packaged app.
    geo = work / "Configuration/GeoIP"
    geo.mkdir(parents=True)
    for name in ("Country.mmdb", "GeoIP-Attribution.txt", "Country.json"):
        shutil.copyfile(Path("../Configuration/GeoIP") / name, geo / name)
    # Both architectures must produce byte-identical archives without builder names or dates.
    with gzip.GzipFile(str(work / "WaylineCore-source.tar.gz"), "wb", mtime=0, compresslevel=5) as gz:
        with tarfile.open(fileobj=gz, mode="w|") as archive:
            for path in sorted([*root.rglob("*"), *geo.iterdir()]):
                if path.is_dir():
                    continue
                if path.is_symlink() or not path.is_file():
                    sys.exit(f"不支持的源码条目 {path}")
                info = tarfile.TarInfo("WaylineCore-source/" + path.relative_to(work).as_posix())
                info.size = path.stat().st_size
                info.mode = 0o755 if path == root / "compile.sh" else 0o644
                with path.open("rb") as data:
                    archive.addfile(info, data)


if __name__ == "__main__":
    if sys.argv[1:] == ["--vendor"]:
        development_vendor()
    else:
        prepare(Path(sys.argv[1]).resolve())
