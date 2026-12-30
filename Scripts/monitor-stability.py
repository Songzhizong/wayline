#!/usr/bin/env python3
"""Observe the installed Wayline release without changing its configuration."""
import argparse
import csv
import fcntl
import math
import os
from pathlib import Path
import subprocess
import tempfile
import time

TOOLS = Path(__file__).resolve().parents[1] / "Tests/AnalysisPerformance"
SUPPORT = Path.home() / "Library/Application Support"
ROOT = SUPPORT / "WaylineStability"
APP = Path("/Applications/Wayline.app/Contents/MacOS/Wayline")
HELPER = Path("/Library/Wayline/WaylineHelper")
DB = SUPPORT / "Wayline/NetworkHistory/traffic.sqlite"
MIB = 1024 ** 2


def build(binary):
    subprocess.run(["xcrun", "clang", "-O2", "-Wall", "-Wextra", "-Werror",
                    TOOLS / "stability.c", TOOLS / "usage.c", "-framework", "CoreGraphics",
                    "-framework", "CoreFoundation", "-o", binary], check=True)


def active(lock):
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return False
    except BlockingIOError:
        return True


def start(lock, hours, interval=60000):
    if active(lock):
        raise SystemExit("监测已在运行，请使用 status 查看。")
    if not APP.is_file():
        raise SystemExit("未找到 /Applications/Wayline.app，请先安装正式版。")
    with tempfile.TemporaryDirectory() as tmp:
        binary = Path(tmp) / "sample"
        build(binary)
        folder = Path(tempfile.mkdtemp(prefix=time.strftime("%Y%m%d-%H%M%S-"), dir=ROOT))
        os.mkfifo(folder / "stop", 0o600)
        stop = os.open(folder / "stop", os.O_RDWR | os.O_NONBLOCK)
        try:
            with (folder / "samples.csv").open("xb") as out, (folder / "errors.log").open("xb") as err:
                # Inherit the lock and a private FIFO. No PID files or kill-by-name.
                child = subprocess.Popen([binary, APP.resolve(), HELPER, DB, str(interval), str(hours * 3600)],
                                         stdin=stop, stdout=out, stderr=err, pass_fds=(lock.fileno(),),
                                         start_new_session=True, cwd=folder)
        finally:
            os.close(stop)
        for _ in range(100):
            if child.poll() is not None:
                raise SystemExit(f"采样器提前退出，请检查 {folder / 'errors.log'}")
            if (folder / "samples.csv").stat().st_size:
                break
            time.sleep(0.05)
        (ROOT / "next").write_text(folder.name)
        (ROOT / "next").replace(ROOT / "latest")
    print(f"已启动，计划监测 {hours} 小时。可关闭终端。")
    return folder


def samples(path):
    # The sampler row terminates a complete tick. Ignore a partial last write.
    ticks = []
    group = []
    with path.open() as src:
        for row in csv.DictReader(src):
            if row.get("energy_nj") is None:
                break
            group.append({k: v if k == "role" else int(v) if v else None for k, v in row.items()})
            if row["role"] == "sampler":
                ticks.append(group)
                group = []
    return ticks


def stats(ticks, role):
    ids, previous, cpu, rss, footprint = set(), {}, [], [], []
    written = missing = write_intervals = 0
    for tick in ticks:
        rows = [r for r in tick if r["role"] == role]
        now = {(r["pid"], r["start"]): r for r in rows}
        ids.update(now)
        if not rows or any(r["cpu_ns"] is None for r in rows):
            missing += bool(rows)
            previous = {}
            continue
        rss.append(sum(r["rss"] for r in rows) / MIB)
        if all(r["footprint"] is not None for r in rows):
            footprint.append(sum(r["footprint"] for r in rows) / MIB)
        # Never bridge sleep, a missed tick, a process restart or a change of core set.
        if previous.keys() == now.keys():
            first = next(iter(previous.values()))
            elapsed = rows[0]["awake_ns"] - first["awake_ns"]
            wall = rows[0]["unix"] - first["unix"]
            if 0 < elapsed <= 90e9 and abs(wall - elapsed / 1e9) <= 2:
                if all(r["cpu_ns"] >= previous[k]["cpu_ns"] for k, r in now.items()):
                    cpu.append(100 * sum(r["cpu_ns"] - previous[k]["cpu_ns"] for k, r in now.items()) / elapsed)
                if all(r["written"] is not None and previous[k]["written"] is not None for k, r in now.items()):
                    written += sum(r["written"] - previous[k]["written"] for k, r in now.items())
                    write_intervals += 1
        previous = now
    if not ids:
        return
    print(f"{role}  观察到 {len(ids)} 个进程实例，可读 {len(rss)} 次，指标不可读 {missing} 次")
    if rss:
        print(f"  RSS 首/末/峰值 {rss[0]:.2f}/{rss[-1]:.2f}/{max(rss):.2f} MiB")
        if footprint:
            print(f"  物理占用峰值 {max(footprint):.2f} MiB（{len(footprint)} 次）")
        if len(footprint) < len(rss):
            print(f"  其中 {len(rss)-len(footprint)} 次仅 CPU 和 RSS 可读")
    if cpu:
        cpu.sort()
        print(f"  {len(cpu)} 个有效区间，单核 CPU P50/P95 {cpu[(len(cpu)-1)//2]:.4f}%/"
              f"{cpu[math.ceil(len(cpu)*.95)-1]:.4f}%")
    if write_intervals:
        print(f"  {write_intervals} 个区间累计写入 {written/MIB:.2f} MiB")


def report(folder, full):
    path = folder / "samples.csv"
    print(path)
    ticks = samples(path)
    if not ticks:
        print("等待首个完整样本。")
        return
    last = ticks[-1]
    stamp = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(last[-1]["unix"]))
    roles = [r["role"] + ("(不可读)" if r["cpu_ns"] is None else
                          "(仅 CPU 和 RSS)" if r["footprint"] is None else "") for r in last[:-1]]
    print(f"共 {len(ticks)} 次，最近 {stamp}，{', '.join(roles) or '未发现正式版或托管内核'}")
    if (folder / "errors.log").stat().st_size:
        print("采样器有诊断输出，请检查本次目录的 errors.log。")
    if not full:
        return
    print(f"跨度 {(last[-1]['unix'] - ticks[0][-1]['unix'])/3600:.2f} 小时，"
          f"超过 90 秒的间隔 {sum(b[-1]['unix'] - a[-1]['unix'] > 90 for a, b in zip(ticks, ticks[1:]))} 次")
    app = [r for t in ticks for r in t if r["role"] == "app"]
    unavailable = sum(t[0]["role"] == "unavailable" for t in ticks)
    print(f"进程列表不可用 {unavailable} 次，主窗口可见/未见/未知 "
          f"{sum(r['window'] == 1 for r in app)}/{sum(r['window'] == 0 for r in app)}/"
          f"{sum(r['window'] == -1 for r in app)} 次")
    sizes = [t[-1]["db_bytes"] / MIB for t in ticks if t[-1]["db_bytes"] >= 0]
    if sizes:
        print(f"历史库含辅助文件 首/末/峰值 {sizes[0]:.2f}/{sizes[-1]:.2f}/{max(sizes):.2f} MiB")
    for role in ("app", "core", "managed", "sampler"):
        stats(ticks, role)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=["start", "status", "stop", "report"])
    parser.add_argument("--hours", type=int, default=24, help="start 监测小时数，默认 24")
    args = parser.parse_args()
    if not 1 <= args.hours <= 168:
        parser.error("--hours 需为 1 到 168")
    os.umask(0o077)
    if args.command == "start":
        ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    elif not (ROOT / "latest").exists():
        raise SystemExit("还没有监测记录。")
    with (ROOT / "lock").open("a") as lock:
        if args.command == "start":
            folder = start(lock, args.hours)
        else:
            folder = ROOT / (ROOT / "latest").read_text()
            running = active(lock)
            if args.command == "stop" and running:
                with os.fdopen(os.open(folder / "stop", os.O_WRONLY | os.O_NONBLOCK), "wb") as pipe:
                    pipe.write(b"stop")
                for _ in range(50):
                    time.sleep(.05)
                    running = active(lock)
                    if not running:
                        break
            print("监测中" if running else "监测已结束")
        report(folder, args.command == "report")


if __name__ == "__main__":
    main()
