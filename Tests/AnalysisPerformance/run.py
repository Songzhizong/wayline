"""Isolated macOS app + core measurement. stdout contains numeric/synthetic data only."""
import argparse
import asyncio
import contextlib
import ctypes
import json
import math
from pathlib import Path
import shutil
import socket
import sqlite3
import statistics
import subprocess
import tempfile
import time

HOST = "127.0.0.1"
MIB = 2**20
clock = time.monotonic


def percentile(values, p):
    return values[math.ceil(len(values) * p) - 1] if values else 0


def usage(pid):
    data = (ctypes.c_uint64 * 6)()
    if lib.sample(pid, data) != 0:
        raise RuntimeError("process unavailable")
    return list(data)


def record(**data):
    print(json.dumps(data, separators=(",", ":")), flush=True)


async def until(t):
    await asyncio.sleep(max(0, t - clock()))


async def echo(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except ConnectionError:
        pass
    finally:
        writer.close()


class Session:
    def __init__(self, root, mode):
        self.root = root
        self.mode = mode
        self.n = self.total = 0
        self.measurements = []

    async def command(self, name):
        if name:
            self.process.stdin.write((name + "\n").encode())
        line = await asyncio.wait_for(self.process.stdout.readline(), 90)
        if not name and line.strip() == b"READY":
            return
        if not line.startswith(b"TOTAL "):
            raise RuntimeError("app command failed", name, self.process.returncode)
        return list(map(int, line.split()[1:]))

    async def start(self, path):
        with socket.socket() as probe:
            probe.bind((HOST, 0))
            self.port = probe.getsockname()[1]
        executable = path / "Wayline.app/Contents/MacOS/Wayline"
        self.process = await asyncio.create_subprocess_exec(
            executable, str(self.port), self.mode, str(self.root),
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL)
        await self.command(None)
        self.core = lib.child(self.process.pid)
        if self.core <= 0:
            raise RuntimeError("core missing")

    async def stop(self):
        if not hasattr(self, "process") or self.process.returncode is not None:
            return
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            self.process.stdin.write(b"stop\n")
        try:
            await asyncio.wait_for(self.process.wait(), 30)
        except asyncio.TimeoutError:
            self.process.terminate()
            await self.process.wait()
            raise
        if self.process.returncode:
            raise RuntimeError("abnormal shutdown")

    async def tunnel(self):
        reader, writer = await asyncio.open_connection(HOST, self.port)
        target = f"{HOST}:{echo_port}"
        writer.write(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n\r\n".encode())
        reply = await reader.readuntil(b"\r\n\r\n")
        if b" 200 " not in reply:
            writer.close()
            raise RuntimeError("CONNECT")
        self.n += 1
        return reader, writer

    async def transfer(self, pair, data, begin):
        reader, writer = pair
        writer.write(data)
        await writer.drain()
        if await reader.readexactly(len(data)) != data:
            raise RuntimeError("data mismatch")
        self.total += len(data)
        self.measurements.append((clock() - begin) * 1000)

    async def short(self):
        async with asyncio.timeout(5):
            t = clock()
            pair = await self.tunnel()
            try:
                await self.transfer(pair, small, t)
            finally:
                pair[1].close()

    async def stream(self, pair, start, seconds, rate, data):
        for i in range(rate * seconds):
            await until(start + i / rate)
            async with asyncio.timeout(5):
                await self.transfer(pair, data, clock())

    async def throughput(self, pair, end):
        while clock() < end:
            async with asyncio.timeout(5):
                await self.transfer(pair, big, clock())

    async def load(self, kind, start, seconds, pairs):
        if kind in ("idle", "commit"):
            return
        async with asyncio.TaskGroup() as group:
            if kind in ("long", "fast", "speed"):
                for i, pair in enumerate(pairs):
                    if kind == "speed":
                        group.create_task(self.throughput(pair, start + seconds))
                    elif kind == "long":
                        group.create_task(self.stream(pair, start + i / len(pairs), seconds, 1, small))
                    else:
                        group.create_task(self.stream(pair, start, seconds, 500, big))
            else:
                rate = int(kind)
                for i in range(seconds * rate):
                    await until(start + i / rate)
                    group.create_task(self.short())

    async def meter(self, start, seconds, samples):
        for i in range(seconds + 1):
            await until(start + i)
            app, core = usage(self.process.pid), usage(self.core)
            samples.append([round(clock() - start, 5), *app, *core])

    async def interval(self, kind, seconds, pairs, tag):
        before = self.total
        count = self.n
        self.measurements = []
        samples = []
        start = clock()
        async with asyncio.TaskGroup() as group:
            group.create_task(self.meter(start, seconds, samples))
            group.create_task(self.load(kind, start, seconds, pairs))
        elapsed = clock() - start
        delay = sorted(self.measurements)
        def metric(i):
            return [s[i] + s[i + 6] for s in samples]
        def change(i):
            v = metric(i)
            return v[-1] - v[0]
        result = dict(tag=tag, mode=self.mode, case=kind, seconds=seconds, elapsed=elapsed,
                      cpu=change(1) / 1e7 / (samples[-1][0] - samples[0][0]),
                      rss=statistics.median(metric(2)) / MIB, peak=max(metric(2)) / MIB,
                      physical=statistics.median(metric(3)) / MIB, physical_peak=max(metric(3)) / MIB,
                      writes=change(4), wakeups=change(5), energy_nj=change(6),
                      connections=self.n - count, transfers=len(delay), bytes=self.total - before,
                      mibps=(self.total - before) / elapsed / MIB,
                      p95=percentile(delay, .95), p99=percentile(delay, .99), samples=samples)
        record(**result)
        if elapsed - seconds > 1 or max(abs(s[0] - i) for i, s in enumerate(samples)) > .5:
            raise RuntimeError("sampling overrun")

    async def check(self, tag):
        await asyncio.sleep(3)
        totals = await self.command("check")
        expected = [self.total] * 2 + ([self.total] * 2 + [self.n, 0] if self.mode in ("basic", "details") else [0]*4)
        record(tag=tag, mode=self.mode, expected=expected, actual=totals, ok=totals == expected)
        if totals != expected:
            raise RuntimeError("accounting mismatch")
        if self.mode in ("off", "before") and (self.root / "NetworkHistory").exists():
            raise RuntimeError("unexpected history")

    async def scenario(self, kind, tag, quick=False):
        pairs = []
        try:
            for i in range(500 if kind == "long" else 2 if kind in ("fast", "speed") else 0):
                pairs.append(await asyncio.wait_for(self.tunnel(), 5))
            if args.focused:
                await self.interval(kind, 5, pairs, tag + ".warm")
            elif not quick:
                if kind in ("100", "speed"):
                    await self.interval(kind, 5, pairs, tag + ".pre.warm")
                    await self.interval("idle", 25, pairs, tag + ".warm")
                else:
                    await self.interval(kind, 10 if args.development else 30, pairs, tag + ".warm")
            seconds = 5 if quick or kind in ("100", "speed") else (60 if args.development else 120)
            await self.interval(kind, 20 if args.focused else seconds, pairs, tag)
            if kind == "100" and not quick:
                await self.interval("commit", 35, pairs, tag + ".commit")
        finally:
            for _, writer in pairs:
                writer.close()
        await self.check(tag)


@contextlib.asynccontextmanager
async def launch(mode, seed=None):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        if seed:
            shutil.copytree(seed / "NetworkHistory", root / "NetworkHistory")
        app = Session(root, mode)
        try:
            await app.start(args.before if mode == "before" else args.app)
            yield app
        finally:
            await app.stop()


async def matrix():
    for kind in args.cases.split(","):
        modes = args.modes.split(",")
        if kind not in ("idle", "3", "10"):
            modes = [m for m in modes if m != "before"]
        record(matrix=kind, modes=modes, quick=args.quick, development=args.development)
        for r in range(args.rounds or (1 if args.development else 4 if kind == "speed" else 3)):
            tag = f"{kind}.{r}"
            for mode in (modes if r % 2 == 0 else modes[::-1]):
                record(start=tag, mode=mode, at=time.time())
                try:
                    async with launch(mode) as app:
                        await app.scenario(kind, tag, args.quick)
                except Exception as e:
                    record(failed=tag, mode=mode, reason=type(e).__name__)
                    raise


async def pages():
    async with launch(args.modes, args.pages) as app:
        brief = args.development
        await app.interval("idle", 10 if brief else 30, [], "pages.warm")
        if args.dashboard:
            await app.command("dashboard")
            await app.interval("idle", 60, [], "dashboard.closed")
        for tab in args.tabs:
            await app.interval("idle", 5 if brief else 15, [], tab + ".baseline")
            totals = await app.command(tab)
            record(page=tab, totals=totals)
            if totals != [0, 0, 3_000_000_000, 9_000_000_000, 3_000_000, 0]:
                raise RuntimeError("page seed mismatch")
            await app.interval("idle", 10, [], tab + ".opening")
            await app.interval("idle", 15 if brief else 30, [], tab + ".visible")
            await app.command("close")
            await app.interval("idle", 60, [], tab + ".closed")
            await app.interval("idle", 5 if brief else 10, [], tab + ".after")


async def soak():
    # A single application and recording epoch throughout. Keep the timing marks
    # even if a check takes longer than expected so lost intervals remain visible.
    with tempfile.TemporaryDirectory() as temp:
        seed = Path(temp) / "aging"
        subprocess.run([args.soak, seed, "aging"], stdout=subprocess.DEVNULL, check=True)
        async with launch("details", seed) as app:
            await app.interval("idle", 30, [], "soak.warm")
            start = clock()
            record(soak_start=time.time())
            for minute in range(1440):
                phase = minute % 5
                tag = f"minute.{minute}"
                if phase == 2:
                    await app.interval("100", 5, [], tag + ".burst")
                    await app.interval("idle", 55, [], tag)
                elif phase == 4:
                    await app.interval("idle", 55, [], tag)
                    await app.check(tag)
                    with sqlite3.connect((app.root / "NetworkHistory/traffic.sqlite").as_uri() + "?mode=ro", uri=True) as db:
                        boundary = db.execute("SELECT step,count(*) FROM joint WHERE bucket < ? GROUP BY step",
                                              (int(time.time()) - 5 * 86400,)).fetchall()
                        record(tag=tag, retained=boundary, bytes_on_disk=sum(
                            p.stat().st_size for p in (app.root / "NetworkHistory").iterdir()))
                    await until(start + (minute + 1) * 60)
                else:
                    await app.interval(("3", "10", "", "idle")[phase], 60, [], tag)
                if clock() - start - (minute + 1) * 60 > 2:
                    raise RuntimeError("soak timing drift")
            if boundary != [(3600, 2)]:
                raise RuntimeError("retention failed")
            record(soak_seconds=clock()-start, connections=app.n, bytes=app.total)


async def main():
    global echo_port
    server = await asyncio.start_server(echo, HOST, 0, backlog=1024)
    echo_port = server.sockets[0].getsockname()[1]
    async with server:
        if args.pages:
            await pages()
        elif args.soak:
            await soak()
        else:
            await matrix()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("--before", type=Path)
    parser.add_argument("--modes")
    parser.add_argument("--cases")
    parser.add_argument("--rounds", type=int)
    parser.add_argument("--development", action="store_true")
    parser.add_argument("--focused", action="store_true", help="short development check for disabled recording")
    parser.add_argument("--quick", action="store_true")
    parser.add_argument("--dashboard", action="store_true")
    parser.add_argument("--pages", type=Path)
    tabs = ("overview", "apps", "websites", "services", "exits")
    parser.add_argument("--tabs", nargs="+", choices=tabs, default=tabs)
    parser.add_argument("--soak", type=Path)
    args = parser.parse_args()
    if args.focused:
        if not args.before or args.pages or args.cases or args.rounds or args.modes is not None:
            parser.error("focused requires --before and sets cases, rounds and modes")
        args.development, args.cases, args.rounds, args.modes = True, "10", 3, "before,off"
    elif args.modes is None:
        args.modes = "off,basic,details"
    if args.development:
        if args.quick or args.soak:
            parser.error("development is incompatible with quick and soak")
        args.cases = args.cases or "10,long,fast"
        if not set(args.cases.split(",")) <= {"10", "long", "fast"}:
            parser.error("development supports only 10,long,fast")
    else:
        args.cases = args.cases or "idle,3,10,100,long,fast,speed"
    small, big = bytes(4096), bytes(65536)
    with tempfile.TemporaryDirectory() as work:
        dylib = Path(work) / "usage.dylib"
        subprocess.run(["clang", "-dynamiclib", "-O2", Path(__file__).with_name("usage.c"), "-o", dylib], check=True)
        lib = ctypes.CDLL(str(dylib))
        asyncio.run(main())
