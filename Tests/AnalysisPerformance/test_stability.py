"""Smoke test the real sampler against isolated, sleeping stand-ins."""
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "Scripts/monitor-stability.py"
RUN = """
import runpy, sys
from pathlib import Path
env = runpy.run_path(sys.argv.pop(1))
root = Path.cwd()
if (root/'usage.c').exists():
    env['main'].__globals__['TOOLS'] = root
env['main'].__globals__.update(ROOT=root/'output', APP=root/'Wayline', HELPER=root/'WaylineHelper',
                              DB=root/'traffic.sqlite')
start = env['start']
env['main'].__globals__['start'] = lambda lock, hours: start(lock, hours, 100)
env['main']()
"""


class StabilityTest(unittest.TestCase):
    def test_session(self):
        self.session(False)

    def test_managed_without_rusage(self):
        self.session(True)

    def session(self, restricted):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            if restricted:
                tools = Path(__file__).resolve().parent
                (root / "stability.c").write_bytes((tools / "stability.c").read_bytes())
                (root / "usage.c").write_text(
                    "#define sample normal_sample\n" + (tools / "usage.c").read_text() + """
                    #undef sample
                    int sample(int pid, uint64_t *out) {
                        char name[128];
                        if (proc_name(pid, name, sizeof(name)) > 0 && !strcmp(name, "WaylineCore")) return -1;
                        return normal_sample(pid, out);
                    }
                    """)
            fixture = """
            #include <unistd.h>
            #include <sys/wait.h>
            int main(int argc, char **argv) {
                if (argc > 1 && !fork()) { execl(argv[1], argv[1], NULL); return 2; }
                if (argc > 1) wait(NULL);
                else sleep(30);
                return 0;
            }
            """
            subprocess.run(["xcrun", "clang", "-x", "c", "-", "-o", root / "Wayline"],
                           input=fixture, text=True, check=True)
            for name in ("WaylineHelper", "WaylineCore"):
                (root / name).write_bytes((root / "Wayline").read_bytes())
                (root / name).chmod(0o700)
            (root / "traffic.sqlite").write_bytes(b"fixture")
            (root / "traffic.sqlite-wal").write_bytes(b"sidecar")

            def command(op, ok=True):
                res = subprocess.run([sys.executable, "-I", "-c", RUN, SCRIPT, op],
                                     cwd=root, text=True, capture_output=True, timeout=20)
                self.assertEqual(res.returncode == 0, ok, res.stderr)
                return res.stdout

            def launch(name):
                return subprocess.Popen([root / name, root / "WaylineCore"], start_new_session=True)

            processes = [launch("Wayline"), launch("WaylineHelper")]
            try:
                command("start")
                try:
                    self.assertIn("监测中", command("status"))
                    command("start", False)
                    os.killpg(processes[0].pid, 15)
                    processes[0].wait()
                    time.sleep(.3)
                    processes.append(launch("Wayline"))
                    time.sleep(.5)
                finally:
                    self.assertIn("监测已结束", command("stop"))
                report = command("report")
                self.assertIn("app  观察到 2 个进程实例", report)
                if restricted:
                    section = report.split("managed  ")[1].split("sampler  ")[0]
                    self.assertIn("仅 CPU 和 RSS", section)
                    self.assertIn("单核 CPU", section)
                    self.assertNotIn("累计写入", section)
                    self.assertNotIn("物理占用峰值", section)
                data = next((root / "output").glob("*/samples.csv"))
                self.assertEqual(data.stat().st_mode & 0o777, 0o600)
                self.assertEqual(data.parent.stat().st_mode & 0o777, 0o700)
                ticks = runpy.run_path(str(SCRIPT))["samples"](data)
                self.assertIn({"app", "core", "managed", "sampler"}, [{r["role"] for r in t} for t in ticks])
                managed = [r for tick in ticks for r in tick if r["role"] == "managed"]
                self.assertTrue(all(r["cpu_ns"] is not None and r["rss"] > 0 for r in managed))
                self.assertTrue(all((r["footprint"] is None) == restricted for r in managed))
                self.assertTrue(all(t[-1]["db_bytes"] == 14 for t in ticks))
                self.assertNotIn(str(root), data.read_text())
            finally:
                for process in processes:
                    if process.poll() is None:
                        os.killpg(process.pid, 15)
                        process.wait()


if __name__ == "__main__":
    unittest.main()
