"""Measure only the synthetic driver and its own signed helper processes."""
import ctypes
import resource
import subprocess
import sys
import time


def sample(pid):
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    children = (ctypes.c_int * 16)()
    count = lib.proc_listchildpids(pid, children, ctypes.sizeof(children))
    descriptors = sockets = 0
    for process in [pid, *children[:max(0, count)]]:
        if not process:
            continue
        # PROC_PIDLISTFDS returns an array of (fd, type). PROX_FDTYPE_SOCKET = 2.
        entries = (ctypes.c_int * 8192)()
        size = lib.proc_pidinfo(process, 1, 0, entries, ctypes.sizeof(entries))
        if size <= 0:
            continue
        descriptors += size // 8
        sockets += entries[1:size // 4:2].count(2)
    return descriptors, sockets


with subprocess.Popen([*sys.argv[1:], "--benchmark-providers"]) as driver:
    peak_fd = peak_sockets = 0
    while driver.poll() is None:
        fd, sockets = sample(driver.pid)
        peak_fd, peak_sockets = max(peak_fd, fd), max(peak_sockets, sockets)
        time.sleep(0.02)
    if driver.returncode:
        raise SystemExit(driver.returncode)
    assert peak_fd and peak_sockets
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    print("CPU seconds", round(usage.ru_utime + usage.ru_stime, 3), "max RSS MiB",
          round(usage.ru_maxrss / 2**20, 2), "sampled peak FDs", peak_fd, "sockets", peak_sockets)
