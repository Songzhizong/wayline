// Standalone macOS process sampler. stdout is a private CSV, stdin a stop FIFO.
#include <CoreGraphics/CoreGraphics.h>
#include <errno.h>
#include <libproc.h>
#include <math.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

int sample(int pid, uint64_t *out); // usage.c

// The main window has a 900 x 560 minimum. Never inspect titles or pixels.
static int visible(int pid) {
    CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
    if (!windows) return -1;
    int result = 0;
    for (CFIndex i = 0; i < CFArrayGetCount(windows); i++) {
        CFDictionaryRef row = CFArrayGetValueAtIndex(windows, i);
        CFNumberRef owner = CFDictionaryGetValue(row, kCGWindowOwnerPID);
        CFNumberRef layer = CFDictionaryGetValue(row, kCGWindowLayer);
        CFDictionaryRef bounds = CFDictionaryGetValue(row, kCGWindowBounds);
        int id, level;
        CGRect rect;
        if (owner && layer && bounds && CFNumberGetValue(owner, kCFNumberIntType, &id) && id == pid &&
            CFNumberGetValue(layer, kCFNumberIntType, &level) && level == 0 &&
            CGRectMakeWithDictionaryRepresentation(bounds, &rect) && rect.size.width >= 900 &&
            rect.size.height >= 560) {
            result = 1;
            break;
        }
    }
    CFRelease(windows);
    return result;
}

static int matches(const struct kinfo_proc *p, const char *name, const char *path) {
    char actual[PROC_PIDPATHINFO_MAXSIZE];
    return !strcmp(p->kp_proc.p_comm, name) &&
           proc_pidpath(p->kp_proc.p_pid, actual, sizeof(actual)) > 0 && !strcmp(actual, path);
}

static int64_t database(const char *base) {
    const char *suffix[] = {"", "-wal", "-shm"};
    int64_t total = 0;
    for (int i = 0; i < 3; i++) {
        char path[PATH_MAX];
        struct stat st;
        if (snprintf(path, sizeof(path), "%s%s", base, suffix[i]) >= (int)sizeof(path)) return -1;
        if (!lstat(path, &st)) {
            if (!S_ISREG(st.st_mode)) return -1;
            total += st.st_size;
        } else if (errno != ENOENT) return -1;
    }
    return total;
}

// A system-service child can deny proc_pid_rusage. macOS ps still exposes
// cumulative minutes:seconds.hundredths and resident KiB without elevation.
static int managed_usage(int pid, int parent, uint64_t *out) {
    char command[128], name[32];
    snprintf(command, sizeof(command), "LC_ALL=C /bin/ps -p %d -o pid=,ppid=,rss=,time=,ucomm=", pid);
    FILE *ps = popen(command, "r");
    if (!ps) return 0;
    int id, owner;
    unsigned long long kib, minutes;
    unsigned seconds, hundredths;
    int fields = fscanf(ps, "%d%d%llu%llu:%u.%2u%31s", &id, &owner, &kib, &minutes,
                        &seconds, &hundredths, name);
    if (pclose(ps) != 0 || fields != 7 || id != pid || owner != parent ||
        strcmp(name, "WaylineCore") || seconds >= 60) return 0;
    out[0] = (minutes * 60 + seconds) * 1000000000ULL + hundredths * 10000000ULL;
    out[1] = kib * 1024;
    return 1;
}

static time_t stamp;
static uint64_t uptime;
static void record(const char *role, int pid, long start, int screen, int64_t bytes, int helper) {
    uint64_t values[6];
    printf("%ld,%llu,%s,%d,%ld,%d,%lld", stamp, uptime, role, pid, start, screen, bytes);
    if (pid > 0 && !sample(pid, values)) {
        for (int i = 0; i < 6; i++) printf(",%llu", values[i]);
    } else if (helper && managed_usage(pid, helper, values)) {
        printf(",%llu,%llu,,,,", values[0], values[1]);
    } else {
        printf(",,,,,,");
    }
    putchar('\n');
}

static void collect(const char *app, const char *helper, const char *db) {
    stamp = time(NULL);
    uptime = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL};
    // Keep one buffer instead of repeatedly allocating the machine-wide process table.
    static struct kinfo_proc *list;
    static size_t capacity;
    size_t size = capacity;
    if (!list || sysctl(mib, 3, list, &size, NULL, 0)) {
        size = 0;
        if (sysctl(mib, 3, NULL, &size, NULL, 0)) goto unavailable;
        capacity = size + 64 * sizeof(*list);
        list = reallocf(list, capacity);
        size = capacity;
        if (!list || sysctl(mib, 3, list, &size, NULL, 0)) goto unavailable;
    }
    size_t count = size / sizeof(*list);
    int parent = 0, service = 0;
    for (size_t i = 0; i < count; i++) {
        struct kinfo_proc *p = &list[i];
        if (p->kp_eproc.e_ucred.cr_uid == getuid() && matches(p, "Wayline", app)) {
            parent = p->kp_proc.p_pid;
            record("app", parent, p->kp_proc.p_starttime.tv_sec, visible(parent), -1, 0);
        } else if (matches(p, "WaylineHelper", helper)) {
            service = p->kp_proc.p_pid;
        }
    }
    for (size_t i = 0; i < count; i++) {
        struct kinfo_proc *p = &list[i];
        if (strcmp(p->kp_proc.p_comm, "WaylineCore")) continue;
        int owner = p->kp_eproc.e_ppid;
        if ((parent && owner == parent) || (service && owner == service)) {
            record(owner == parent ? "core" : "managed", p->kp_proc.p_pid,
                   p->kp_proc.p_starttime.tv_sec, -1, -1, owner == service ? service : 0);
        }
    }
    record("sampler", getpid(), 0, -1, database(db), 0);
    return;
unavailable:
    record("unavailable", 0, 0, -1, -1, 0);
    record("sampler", getpid(), 0, -1, database(db), 0);
}

int main(int argc, char **argv) {
    if (argc != 6) return 2;
    int interval = atoi(argv[4]);
    uint64_t duration = strtoull(argv[5], NULL, 10) * 1000000000ULL;
    uint64_t begin = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    puts("unix,awake_ns,role,pid,start,window,db_bytes,cpu_ns,rss,footprint,written,wakeups,energy_nj");
    struct pollfd stop = {.fd = STDIN_FILENO, .events = POLLIN};
    for (;;) {
        collect(argv[1], argv[2], argv[3]);
        if (fflush(stdout) || ferror(stdout)) { perror("write samples"); return 1; }
        uint64_t elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - begin;
        if (elapsed >= duration) return 0;
        int ms = (int)fmin(interval, (duration - elapsed + 999999) / 1000000);
        int result = poll(&stop, 1, ms);
        if (result > 0) return 0;
        if (result < 0 && errno != EINTR) { perror("poll"); return 1; }
    }
}
