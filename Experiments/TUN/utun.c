// Only LAB_TARGET_ROUTE can add the fixed test host route.
#include "channel.h"
#include "recovery.h"
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#ifdef LAB_LIFETIME
#include <poll.h>
#ifndef STACK_RECEIVER
#include "lifetime.h"
#endif
#endif
#include <net/if.h>
#include <net/if_utun.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/stat.h>
#include <sys/sys_domain.h>

#ifdef LAB_ADDRESS
#include "configure.h"
#ifdef LAB_TARGET_ROUTE
#include "target.h"
#ifdef LAB_MONITOR
#include "monitor.h"
#endif
#endif
#endif

static unsigned identity(int fd, char name[IFNAMSIZ]) {
    socklen_t size = IFNAMSIZ;
    CHECK(getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, name, &size) == 0);
    CHECK(size && size <= IFNAMSIZ && memchr(name, 0, IFNAMSIZ));
    unsigned index = if_nametoindex(name);
    CHECK(index);
    return index;
}

#ifdef STACK_RECEIVER
extern int startStack(int fd, char *name, int addressed);
extern int stopStack(void);
#else
static int create_tunnel(void) {
    struct ctl_info info = {.ctl_name = UTUN_CONTROL_NAME};
    int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    CHECK(fd >= 0 && ioctl(fd, CTLIOCGINFO, &info) == 0);
    struct sockaddr_ctl addr = {.sc_len = sizeof(addr), .sc_family = AF_SYSTEM,
                                .ss_sysaddr = AF_SYS_CONTROL, .sc_id = info.ctl_id};
    CHECK(connect(fd, (struct sockaddr *)&addr, sizeof(addr)) == 0);
    return fd;
}

#endif

static void holder(int s, const uuid_t session) {
    CHECK(getuid() && getuid() == geteuid() && getgid() && getgid() == getegid());
    CHECK(trusted(s, getppid(), 0, REQUIRE_ID("creator")));
    Claim request = {.installation = INSTALL};
    uuid_copy(request.nonce, session);
    send_bytes(s, &request, sizeof(request));
    int lease = transfer(s, -1);
    struct stat info;
    LabRecord record;
    CHECK(fstat(lease, &info) == 0 && info.st_uid == 0);
    CHECK((fcntl(lease, F_GETFL) & O_ACCMODE) == O_RDONLY);
    CHECK(lab_read(lease, &record) && lab_active(lease, session));
    send_bytes(s, "L", 1);
    int tunnel = transfer(s, -1);
    char name[IFNAMSIZ] = {0};
    CHECK(identity(tunnel, name) == record.index && !strcmp(name, record.name));
    CHECK(lab_active(lease, session));
#ifdef LAB_STARTUP
    // Out-of-band test barrier. The normal acceptance byte has not been sent.
    send_bytes(s, "B", 1);
    char proceed;
    receive(s, &proceed, 1);
    CHECK(proceed == 'G');
#endif
    send_bytes(s, "T", 1);
    char ack;
    receive(s, &ack, 1);
    CHECK(ack == 'C' && identity(tunnel, name) == record.index && lab_active(lease, session));
#ifdef STACK_RECEIVER
    CHECK(startStack(tunnel, name, record.version == 2));
    CHECK(identity(tunnel, name) == record.index && lab_active(lease, session));
    send_bytes(s, "M", 1);
#else
    send_bytes(s, "H", 1);
#endif
    bool lost = false;
#ifdef LAB_LIFETIME
    // The sole writer of this authenticated control channel is the Helper.
    // Never keep routing while waiting for a replacement process.
    struct pollfd owner = {s, POLLIN, 0};
    while (lab_active(lease, session)) {
        int n = poll(&owner, 1, 10);
        if (n < 0 && errno == EINTR) continue;
        if (n != 0) {
            char byte;
            CHECK(n == 1 && read(s, &byte, 1) == 0);
            lost = true;
            break;
        }
    }
#else
    while (lab_active(lease, session)) usleep(10000);
#endif
    if (!lost) {
        CHECK(lab_read(lease, &record) && record.revoked && !uuid_compare(session, record.session));
    }
#ifdef STACK_RECEIVER
    CHECK(stopStack());
    CHECK(fcntl(tunnel, F_GETFD) == -1 && errno == EBADF);
#else
    CHECK(close(tunnel) == 0);
#endif
    CHECK(close(lease) == 0);
#ifdef LAB_LIFETIME
    if (lost) {
        fputs("HOLDER RELEASED\n", stderr);
        return;
    }
#endif
    send_bytes(s, "R", 1);
}

#ifdef STACK_RECEIVER
void receive_session(const char *value) {
    uuid_t session;
    CHECK(!uuid_parse(value, session) && !uuid_is_null(session));
    alarm(20);
    struct sockaddr_un addr = {.sun_family = AF_UNIX, .sun_path = "control"};
    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(sock >= 0 && !connect(sock, (struct sockaddr *)&addr, sizeof(addr)));
    holder(sock, session);
    close(sock);
}
#else
static void expect(int s, char expected) {
    char reply;
    receive(s, &reply, 1);
    CHECK(reply == expected);
}

#ifdef LAB_MONITOR
// Release creator-owned resources before recovery takes the directory and
// journal locks. Once the holder owns the tunnel it observes revocation itself.
static bool monitor_loss(int s, pid_t child, const uuid_t session, int tunnel, int lease, int dir) {
    enum Event event = next_event(STDIN_FILENO, s);
    if (event == INJECT_CORE_EXIT) {
        // Our unreaped direct child is the authenticated receiver. No external PID.
        CHECK(!kill(child, SIGKILL));
        event = next_event(-1, s);
    }
    if (event != NORMAL_STOP) {
        if (tunnel >= 0) CHECK(!close(tunnel));
        if (lease >= 0) CHECK(!close(lease));
        if (dir >= 0) CHECK(!close(dir));
        CHECK(!lab_recover(session, false));
        CHECK(event == CORE_LOST || event == APP_LOST);
        if (event == APP_LOST) expect(s, 'R');
        int status;
        CHECK(waitpid(child, &status, 0) == child);
        if (event == CORE_LOST) {
            CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
            puts("AUTO CORE");
        } else {
            CHECK(WIFEXITED(status) && !WEXITSTATUS(status));
            puts("AUTO APP");
        }
        return true;
    }
    return false;
}
#endif

#ifdef LAB_STARTUP
static const char *checkpoint;

static void interrupt_at(const char *phase, int s, pid_t child, const uuid_t session,
                         int tunnel, int lease, int dir) {
    printf("PAUSED %s\n", phase);
    fflush(stdout);
    CHECK(monitor_loss(s, child, session, tunnel, lease, dir));
}
#endif

static void creator(int s, pid_t child, uid_t uid, const uuid_t session) {
    CHECK(trusted(s, child, uid, REQUIRE_ID("receiver")));
    Lease grant = {.expected.installation = INSTALL,
                   .deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 5000000000ULL};
    uuid_copy(grant.expected.nonce, session);
    Claim request;
    receive(s, &request, sizeof(request));
    CHECK(claim(&grant, &request));
    int dir = open(LAB_DIRECTORY, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat info;
    CHECK(dir >= 0 && !fstat(dir, &info) && !info.st_uid && (info.st_mode & 07777) == 0700);
    CHECK(flock(dir, LOCK_EX | LOCK_NB) == 0);
    CHECK(fstatat(dir, LAB_RECORD, &info, AT_SYMLINK_NOFOLLOW) < 0 && errno == ENOENT);
#ifdef LAB_ADDRESS
    CHECK(preflight());
#endif
    int tunnel = create_tunnel();
    char name[IFNAMSIZ] = {0};
    unsigned index = identity(tunnel, name);
    int lease = lab_begin(dir, session, index, name);
    CHECK(lease >= 0);
#ifdef LAB_ADDRESS
    CHECK(lab_active(lease, session));
    CHECK(configure(name));
#endif
    close(dir);
    transfer(s, lease);
    expect(s, 'L');
    CHECK(lab_active(lease, session));
#ifdef LAB_STARTUP
    if (!strcmp(checkpoint, "before")) {
        interrupt_at("before", s, child, session, tunnel, lease, -1);
        return;
    }
#endif
    transfer(s, tunnel);
#ifdef LAB_STARTUP
    expect(s, 'B');
    if (!strcmp(checkpoint, "received")) {
        interrupt_at("received", s, child, session, tunnel, lease, -1);
        return;
    }
    send_bytes(s, "G", 1);
#endif
    expect(s, 'T');
    CHECK(close(tunnel) == 0 && close(lease) == 0);
#ifdef LAB_STARTUP
    if (!strcmp(checkpoint, "released")) {
        interrupt_at("released", s, child, session, -1, -1, -1);
        return;
    }
#endif
    send_bytes(s, "C", 1);
#ifdef EXPECT_STACK
    expect(s, 'M');
#else
    expect(s, 'H');
#endif
    CHECK(if_nametoindex(name) == index);
#ifdef LAB_ADDRESS
    CHECK(verify_address(name, index));
    Attached attached = {.index = index};
    CHECK(!routes(4, classify, &attached));
    fprintf(stderr, "attached host=%u subnet=%u other=%u\n", attached.hosts, attached.networks, attached.other);
#endif
#ifdef LAB_TARGET_ROUTE
    // Serialize with revocation, and verify that the holder still pins this session.
    dir = open(LAB_DIRECTORY, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    CHECK(dir >= 0 && !flock(dir, LOCK_EX | LOCK_NB));
    int journal = openat(dir, LAB_RECORD, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    LabRecord record;
    CHECK(journal >= 0 && lab_read(journal, &record) && record.version == 2 &&
          record.index == index && !strcmp(record.name, name) && lab_active(journal, session));
    CHECK(flock(journal, LOCK_EX | LOCK_NB) < 0 && errno == EWOULDBLOCK);
    CHECK(target_ready(0) && if_nametoindex(name) == index);
    CHECK(add_target(name));
#ifdef LAB_STARTUP
    // Hold the transaction lock across the unconfirmed write. Only the
    // independent test driver may observe the route before interruption.
    interrupt_at("written", s, child, session, -1, journal, dir);
    return;
#endif
    CHECK(target_ready(index));
    close(journal);
    close(dir);
    puts("ROUTED");
#else
    puts("READY");
#endif
    fflush(stdout);
#ifdef LAB_LIFETIME
    enum Lifetime reason = watch_lease(STDIN_FILENO, s);
    if (reason == CRASH) {
        // No cleanup callbacks, no signal to any external process.
        raise(SIGKILL);
        _exit(1);
    }
    if (reason != STOPPED) {
        CHECK(!lab_recover(session, false));
        CHECK(reason == EXPIRED);
        expect(s, 'R');
    }
#elif defined(LAB_MONITOR)
    if (monitor_loss(s, child, session, -1, -1, -1)) return;
#else
    expect(s, 'R');
#endif
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && !WEXITSTATUS(status));
#ifdef LAB_LIFETIME
    if (reason == EXPIRED) {
        puts("AUTO EXPIRED");
        return;
    }
#endif
    puts("RELEASED");
}

#ifdef LAB_CONFLICT
#include "foreign.h"
#endif

int main(int argc, char **argv) {
    uuid_t session;
#ifdef LAB_CONFLICT
    if (argc == 3 && !strcmp(argv[1], "--foreign")) {
        CHECK(!geteuid() && !uuid_parse(argv[2], session) && !uuid_is_null(session));
        alarm(16);
        foreign_owner(session);
        return 0;
    }
#endif
#ifdef LAB_LIFETIME
    if (argc == 3 && !strcmp(argv[1], "--restart")) {
        CHECK(!geteuid() && !uuid_parse(argv[2], session) && !uuid_is_null(session));
        // No inherited lease or sockets. Require the exact pending transaction.
        CHECK(lab_recover(session, true) == LAB_PENDING);
        CHECK(lab_recover(session, false) == 0);
        puts("AUTO RESTART");
        return 0;
    }
#endif
#ifdef LAB_STARTUP
    CHECK(argc == 3 && !geteuid());
    checkpoint = argv[2];
    CHECK(!strcmp(checkpoint, "before") || !strcmp(checkpoint, "received") ||
          !strcmp(checkpoint, "released") || !strcmp(checkpoint, "written"));
    argv[2] = NULL;
#elif defined(LAB_TRAFFIC)
    CHECK(argc == 4 && (!strcmp(argv[2], "LAB") || !strcmp(argv[2], "REJECT")));
#else
    CHECK(argc == 2);
#endif
    CHECK(!uuid_parse(argv[1], session) && !uuid_is_null(session));
    alarm(20);
    struct sockaddr_un addr = {.sun_family = AF_UNIX, .sun_path = "control"};
    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(sock >= 0);
    if (geteuid()) {
        CHECK(connect(sock, (struct sockaddr *)&addr, sizeof(addr)) == 0);
        holder(sock, session);
        close(sock);
        return 0;
    }
    struct stat cwd;
    CHECK(!stat(".", &cwd) && !cwd.st_uid && (cwd.st_mode & 07777) == 0711);
    CHECK(getenv("SUDO_UID") && getenv("SUDO_GID"));
    uid_t uid = (uid_t)strtoul(getenv("SUDO_UID"), NULL, 10);
    gid_t gid = (gid_t)strtoul(getenv("SUDO_GID"), NULL, 10);
    CHECK(uid && gid && uid != (uid_t)-1 && gid != (gid_t)-1);
    umask(077);
    CHECK(!bind(sock, (struct sockaddr *)&addr, sizeof(addr)) && !listen(sock, 1));
    CHECK(!chown(addr.sun_path, uid, gid) && !chmod(addr.sun_path, 0600));
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        close(sock);
        CHECK(!setgroups(1, &gid) && !setgid(gid) && !setuid(uid));
        argv[0] = "receiver";
        char *env[] = {NULL};
        execve("./receiver", argv, env);
        _exit(1);
    }
    int s = accept(sock, NULL, NULL);
    CHECK(s >= 0);
    close(sock);
    unlink(addr.sun_path);
    creator(s, child, uid, session);
    close(s);
}
#endif
