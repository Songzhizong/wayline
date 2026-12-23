"""Prepare the exact, offline-buildable Go tree used for a release slice."""
import gzip
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile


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
    subprocess.run(["go", "mod", "verify"], cwd=root, check=True)
    subprocess.run(["go", "mod", "vendor"], cwd=root, check=True)
    shutil.copyfile(root / "vendor/github.com/metacubex/mihomo/LICENSE", root / "COPYING")
    # The offline country test uses the same database as the packaged app.
    geo = work / "Configuration/GeoIP"
    geo.mkdir(parents=True)
    for name in ("Country.mmdb", "GeoIP-Attribution.txt", "Country.json"):
        shutil.copyfile(Path("../Configuration/GeoIP") / name, geo / name)
    # Both DMGs must carry byte-identical archives without builder names or dates.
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
    prepare(Path(sys.argv[1]).resolve())
