// One privileged process per explicit, single-use TUN grant.
#include "CWaylineTUN.h"
#include "lifetime.h"
#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <net/if.h>
#include <net/if_utun.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <stdlib.h>
#include <sys/sys_domain.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include "target.h"
#include "configure.h"
#include "holder.h"

#define DIRECTORY LAB_DIRECTORY
#if DEBUG
#define DAILY_DIRECTORY LAB_DIRECTORY ".dev"
#define SOCKET_PREFIX LAB_DIRECTORY "."
#else
#define DAILY_DIRECTORY LAB_DIRECTORY ".release"
#define SOCKET_PREFIX DAILY_DIRECTORY "."
#endif
#define OWNER 0
// A bound UDP connect can leave an IFSCOPE/WASCLONED host entry on the
// original egress for 10 seconds. Wait for expiry, never delete or ignore it.
#define WAIT_MS 20000

static bool signed_peer(CFStringRef key, CFTypeRef value, const char *requirement) {
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, (const void **)&key, &value, 1, NULL, NULL);
    CFStringRef text = CFStringCreateWithCString(NULL, requirement, kCFStringEncodingUTF8);
    SecCodeRef code = NULL;
    SecRequirementRef req = NULL;
    bool valid = attrs && text && !SecRequirementCreateWithString(text, 0, &req) &&
        !SecCodeCopyGuestWithAttributes(NULL, attrs, 0, &code) && !SecCodeCheckValidity(code, 0, req);
    if (req) CFRelease(req);
    if (code) CFRelease(code);
    if (text) CFRelease(text);
    if (attrs) CFRelease(attrs);
    return valid;
}

static void stop_holder(int fd, const uuid_t session, const char *core) {
    Holder holder;
    struct stat lease;
    LabRecord record;
    if (!core || fstat(fd, &lease) || lease.st_uid || !lab_read(fd, &record) ||
        record.version < 2 || !record.revoked || uuid_compare(record.session, session) ||
        !read_holder(fd, session, &holder)) return;
    pid_t pid = audit_token_to_pid(holder.token);
    uid_t uid = audit_token_to_euid(holder.token);
    if (pid <= 1 || !uid || audit_token_to_ruid(holder.token) != uid) return;
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)&holder.token, sizeof(holder.token));
    if (!data) return;
    bool trusted = signed_peer(kSecGuestAttributeAudit, data, core);
    CFRelease(data);
    if (!trusted || !holds_lease(pid, &lease)) return;
    // Use the execution identity, never kill(pid). Even a successful signal
    // is not proof of cleanup. The recovery loop still requires lock + detach.
    (void)proc_signal_with_audittoken(&holder.token, SIGKILL);
}

#define TUN_HOLDER_RECOVERY
#include "revocation.h"

static bool authorized(int s, uid_t uid, pid_t parent, const char *app, const char *core, audit_token_t *receiver) {
    audit_token_t token;
    socklen_t len = sizeof(token);
    struct proc_bsdinfo info;
    if (getsockopt(s, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &len) || len != sizeof(token) ||
        audit_token_to_euid(token) != uid || audit_token_to_ruid(token) != uid ||
        proc_pidinfo(audit_token_to_pid(token), PROC_PIDTBSDINFO, 0, &info, sizeof(info)) != sizeof(info) ||
        info.pbi_ppid != (unsigned)parent) return false;
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)&token, len);
    CFNumberRef pid = CFNumberCreate(NULL, kCFNumberIntType, &parent);
    bool ok = data && pid && signed_peer(kSecGuestAttributeAudit, data, core) &&
              signed_peer(kSecGuestAttributePid, pid, app);
    if (pid) CFRelease(pid);
    if (data) CFRelease(data);
    if (ok) *receiver = token;
    return ok;
}

static bool transfer(int s, int fd, char ack) {
    char tag = 'F';
    struct iovec data = {&tag, 1};
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = {.msg_iov = &data, .msg_iovlen = 1,
                         .msg_control = control.bytes, .msg_controllen = sizeof(control)};
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    header->cmsg_level = SOL_SOCKET;
    header->cmsg_type = SCM_RIGHTS;
    header->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header), &fd, sizeof(fd));
    return sendmsg(s, &msg, 0) == 1 && recv(s, &tag, 1, 0) == 1 && tag == ack;
}

static int locked_directory(const char *path) {
    int dir = open(path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat info;
    if (dir >= 0 && !fstat(dir, &info) && !info.st_uid && (info.st_mode & 07777) == 0700 &&
        !flock(dir, LOCK_EX | LOCK_NB)) return dir;
    if (dir >= 0) close(dir);
    return -1;
}

// The creator pins this exact utun until activation finishes. Only toggle
// IFF_UP, and refuse unexpected state instead of overwriting a later change.
static bool split_link(const char *name, unsigned index, BatchLink action, SplitDiagnostic *detail) {
    struct ifreq req = {0};
    if (!index || if_nametoindex(name) != index || strlcpy(req.ifr_name, name, IFNAMSIZ) >= IFNAMSIZ)
        return split_failure(detail, 'V');
    if (action == RAISE && !verify_profile(name)) return split_failure(detail, '3');
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return split_failure(detail, '4');
    char failure = 0;
    if (ioctl(fd, SIOCGIFFLAGS, &req)) failure = '4';
    else if (!(req.ifr_flags & IFF_POINTOPOINT)) failure = '5';
    else if (!!(req.ifr_flags & IFF_UP) != (action == LOWER)) failure = action == LOWER ? '6' : 'Y';
    else if (action != REQUIRE_DOWN) {
        req.ifr_flags ^= IFF_UP;
        if (ioctl(fd, SIOCSIFFLAGS, &req)) failure = '7';
        else if (ioctl(fd, SIOCGIFFLAGS, &req)) failure = '4';
        else if (!!(req.ifr_flags & IFF_UP) != (action == RAISE)) failure = action == RAISE ? '6' : 'Y';
    }
    close(fd);
    return !failure || split_failure(detail, failure);
}

static bool batch_link(const char *name, unsigned index, BatchLink action) {
    return split_link(name, index, action, NULL);
}

static int add_host(const Route *row, const char *name) {
    if (if_nametoindex(name) != (unsigned)row->index) return -1;
    char *args[] = {"route", "-n", "add", "-host", (char *)row->target, "-interface", (char *)name, NULL};
    return run_route(args) ? 0 : -1;
}

// Only the default worker is required to have an independent, identically
// staged supervisor. Reparenting to launchd also ends an active grant.
static bool supervised_worker(void) {
    char self[PROC_PIDPATHINFO_MAXSIZE], supervisor[PROC_PIDPATHINFO_MAXSIZE];
    pid_t parent = getppid();
    return parent > 1 && proc_pidpath(getpid(), self, sizeof(self)) > 0 &&
           proc_pidpath(parent, supervisor, sizeof(supervisor)) > 0 && !strcmp(self, supervisor) &&
           getppid() == parent;
}

// Default capture is machine-wide. Refuse other app instances and cores,
// including the production proxy. Only our own independent DNS child may join.
static bool exclusive_runtime(pid_t parent, pid_t receiver) {
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL};
    size_t size = 0;
    if (sysctl(mib, 3, NULL, &size, NULL, 0) || !size) return false;
    size += 32 * sizeof(struct kinfo_proc);
    struct kinfo_proc *rows = malloc(size);
    if (!rows) return false;
    bool ok = !sysctl(mib, 3, rows, &size, NULL, 0) && !(size % sizeof(*rows));
    bool app = false, core = receiver == 0;
    for (size_t i = 0; ok && i < size / sizeof(*rows); ++i) {
        const struct extern_proc *p = &rows[i].kp_proc;
        if (!strcmp(p->p_comm, "Wayline")) {
            if (p->p_pid != parent) ok = false;
            else app = true;
        } else if (!strcmp(p->p_comm, "WaylineCore")) {
            if (rows[i].kp_eproc.e_ppid != parent) ok = false;
            else if (p->p_pid == receiver) core = true;
        }
    }
    free(rows);
    return ok && app && core;
}

bool wayline_tun_available(pid_t parent) {
    Eligibility network;
    return parent > 1 && exclusive_runtime(parent, 0) && preflight() && !inspect_network(&network);
}

static bool scoped_permitted(pid_t parent, pid_t receiver) {
    struct proc_bsdinfo info;
    return supervised_worker() && parent > 1 &&
           proc_pidinfo(receiver, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info) &&
           info.pbi_ppid == (unsigned)parent;
}

static bool default_permitted(pid_t parent, pid_t receiver) {
    return supervised_worker() && exclusive_runtime(parent, receiver);
}

static bool activate(const char *path, int s, const uuid_t session, const char *name, unsigned index, unsigned egress,
                     const Batch *batch, const Split *split, SplitGuard guard, bool scoped, SplitDiagnostic *detail) {
    char *stage = &detail->stage;
    char ack;
    if (send(s, "C", 1, 0) != 1 || recv(s, &ack, 1, 0) != 1 || ack != 'M') return false;
    *stage = 'a';
    if (!verify_address(name, index)) return false;
    *stage = 'b';
    int dir = locked_directory(path);
    if (dir < 0) return false;
    int journal = openat(dir, LAB_RECORD, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    LabRecord record;
    unsigned current = 0;
    bool ok = journal >= 0 && lab_read(journal, &record) && record.version == (scoped ? 5 : split ? SPLIT_VERSION : batch ? 3 : 2) &&
        record.index == index && !strcmp(record.name, name) && lab_active(journal, session) &&
        flock(journal, LOCK_EX | LOCK_NB) < 0 && errno == EWOULDBLOCK &&
        target_route(0, &current) && current == egress && if_nametoindex(name) == index &&
        (scoped ? install_scoped(journal, split, index, name, guard, run_route)
                : split ? install_split(journal, split, index, name, guard, split_link, run_route, detail)
               : batch ? install_batch(journal, session, index, name, batch, batch_link, add_host)
               : add_target(name) && target_ready(index));
    if (journal >= 0) close(journal);
    close(dir);
    if (ok) *stage = 0;
    return ok && send(s, "R", 1, 0) == 1;
}

static int supervise(int s, const uuid_t session, audit_token_t receiver, const char *core, TUNScope scope, pid_t parent) {
    bool daily = scope == TUN_DAILY_IPV4;
    const char *path = daily ? DAILY_DIRECTORY : DIRECTORY;
    int dir = locked_directory(path), tunnel = -1, lease = -1;
    bool published = false, active = false;
    struct stat info;
    struct ctl_info ctl = {.ctl_name = UTUN_CONTROL_NAME};
    struct sockaddr_ctl addr = {.sc_len = sizeof(addr), .sc_family = AF_SYSTEM, .ss_sysaddr = AF_SYS_CONTROL};
    char name[IFNAMSIZ] = {0};
    socklen_t size = sizeof(name);
    bool dual = scope == TUN_DUAL, scoped = scope == TUN_SCOPED_IPV4;
    bool wide = daily || scoped || scope == TUN_DEFAULT_IPV4 || scope == TUN_CHECK_DEFAULT;
    pid_t child = audit_token_to_pid(receiver);
    Split split = {0};
    Topology topology = {0};
    Batch intent = {0};
    unsigned egress = 0;
    if (dir < 0 || !fstatat(dir, LAB_RECORD, &info, AT_SYMLINK_NOFOLLOW) || errno != ENOENT ||
        !preflight() || !target_route(0, &egress)) goto finish;
    if (wide) {
        bool eligible = prepare_split(&split, session, &topology) && (unsigned)split.original.index == egress;
        bool permitted = scoped ? scoped_permitted(parent, child) : exclusive_runtime(parent, child);
        // This signed handshake can never create an interface or publish a lease.
        if (scope == TUN_CHECK_DEFAULT) {
            close(dir);
            return 5 + (!eligible ? 1 : 0) + (!permitted ? 2 : 0);
        }
        if (!eligible || !permitted || !supervised_worker()) goto finish;
    }
    // Bind the receiver's checks to the original RTM_GET result, before
    // creating any interface. This frame carries no descriptor number.
    uint32_t original = htonl(egress);
    if (send(s, &original, sizeof(original), 0) != sizeof(original)) goto finish;
    tunnel = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    if (tunnel < 0 || fcntl(tunnel, F_SETFD, FD_CLOEXEC) || ioctl(tunnel, CTLIOCGINFO, &ctl)) goto finish;
    addr.sc_id = ctl.ctl_id;
    if (connect(tunnel, (struct sockaddr *)&addr, sizeof(addr)) ||
        getsockopt(tunnel, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, name, &size) ||
        !size || size > sizeof(name) || !memchr(name, 0, sizeof(name))) goto finish;
    unsigned index = if_nametoindex(name);
    if (dual && (!prepare_batch(&intent, session, index) || (unsigned)intent.original.index != egress))
        goto finish;
    lease = wide ? lab_begin_split(dir, session, index, name, &split, scoped)
                 : lab_begin_batch(dir, session, index, name, dual ? &intent : NULL);
    if (lease < 0) goto finish;
    published = true;
    if (!remember_holder(lease, session, receiver) || !configure(name)) goto finish;
    close(dir);
    dir = -1;
    if (!transfer(s, lease, 'L') || !lab_active(lease, session) || !transfer(s, tunnel, 'T')) goto finish;
    if (!dual && !wide) {
        close(tunnel);
        tunnel = -1;
    }
    close(lease);
    lease = -1;
    SplitGuard guard = {parent, child, scoped ? scoped_permitted : default_permitted, &topology};
    SplitDiagnostic detail = {.marker = '?'};
    active = activate(path, s, session, name, index, egress, dual ? &intent : NULL, wide ? &split : NULL, guard, scoped, &detail);
    if (daily && !active && detail.stage)
        (void)send(s, &detail, sizeof(detail), MSG_DONTWAIT);
    if (tunnel >= 0) {
        close(tunnel);
        tunnel = -1;
    }
    if (active) {
        // Only the installed supervisor can renew a daily session. XPC
        // renewals and core data-path heartbeats cannot replace each other.
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        TUNLifetime lifetime = lifetime_begin(now, daily);
        struct pollfd channel[] = {{.fd = s, .events = POLLIN}, {.fd = STDIN_FILENO, .events = POLLIN}};
        for (;;) {
            now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
            uint64_t until = lifetime_until(lifetime);
            if (now >= until || poll(channel, daily ? 2 : 1, (int)((until - now + 999999) / 1000000)) <= 0) break;
            now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
            if (now >= until) break;
            char beat;
            if (daily && channel[1].revents) {
                if (channel[1].revents != POLLIN || read(STDIN_FILENO, &beat, 1) != 1 || beat != 'H') break;
                if (!lifetime_beat(&lifetime, now, true)) break;
            }
            if (!channel[0].revents) continue;
            if (recv(s, &beat, 1, MSG_DONTWAIT) != 1 || beat != 'H') break;
            if (!lifetime_beat(&lifetime, now, false)) break;
            if (dual && !active_paths(index)) break;
            if (wide && (!guard.permitted(parent, child) ||
                         !route_matches(&split, index, scoped ? 1 : SPLIT_COUNT, &topology, scoped))) break;
        }
    }
finish:
    shutdown(s, SHUT_RDWR);
    if (tunnel >= 0) close(tunnel);
    if (lease >= 0) close(lease);
    if (dir >= 0) close(dir);
    if (published && recover_in(path, session, false, core) != CLEAN) return PENDING;
    return active ? CLEAN : INVALID;
}

// This directory is private to the installed daemon for this build. At
// launch, recover only its persisted UUID, never an experimental grant.
int wayline_tun_recover_daily(const char *core) {
    if (getuid() || geteuid() || !core) return INVALID;
    int dir = locked_directory(DAILY_DIRECTORY);
    if (dir < 0) return errno == ENOENT ? CLEAN : PENDING;
    int fd = openat(dir, LAB_RECORD, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    LabRecord record;
    int result = fd < 0 ? (errno == ENOENT ? CLEAN : INVALID) :
        lab_read(fd, &record) && (record.version == 4 || record.version == SPLIT_VERSION) ?
        recover(dir, fd, record.session, false, core) : INVALID;
    if (fd >= 0) close(fd);
    close(dir);
    return result;
}

#if DEBUG
int wayline_tun_recover(const char *value, const char *core) {
    uuid_t session;
    if (getuid() || geteuid() || uuid_parse(value, session) || uuid_is_null(session)) return INVALID;
    return recover_session(session, false, core);
}
#endif

int wayline_tun_start(const char *value, uid_t uid, pid_t parent, const char *app, const char *core, TUNScope scope) {
    const char *protocol;
    switch (scope) {
        case TUN_DAILY_IPV4: protocol = "WLTA"; break;
#if DEBUG
        case TUN_SINGLE: protocol = "WLT3"; break;
        case TUN_DUAL: protocol = "WLT6"; break;
        case TUN_DEFAULT_IPV4: protocol = "WLT7"; break;
        case TUN_SCOPED_IPV4: protocol = "WLT9"; break;
        case TUN_CHECK_DEFAULT: protocol = "WLT8"; break;
#endif
        default: return INVALID;
    }
    uuid_t session;
    if (getuid() || geteuid() || !uid || parent <= 1 || uuid_parse(value, session) || uuid_is_null(session))
        return INVALID;
    if (mkdir(scope == TUN_DAILY_IPV4 ? DAILY_DIRECTORY : DIRECTORY, 0700) && errno != EEXIST) return INVALID;
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    snprintf(addr.sun_path, sizeof(addr.sun_path), SOCKET_PREFIX "%s", value);
    int server = socket(AF_UNIX, SOCK_STREAM, 0);
    if (server < 0 || bind(server, (struct sockaddr *)&addr, sizeof(addr))) return INVALID;
    int result = INVALID, s = -1;
    struct pollfd listener[] = {{.fd = server, .events = POLLIN}, {.fd = STDIN_FILENO, .events = POLLIN}};
    struct timeval timeout = {.tv_sec = 5};
    int on = 1;
    audit_token_t receiver;
    char claim[40];
    if (!listen(server, 1) && !chmod(addr.sun_path, 0600) && !chown(addr.sun_path, uid, -1) &&
        (scope != TUN_DAILY_IPV4 || (supervised_worker() && write(STDOUT_FILENO, "R", 1) == 1)) &&
        poll(listener, scope == TUN_DAILY_IPV4 ? 2 : 1, 15000) == 1 && (listener[0].revents & POLLIN)) s = accept(server, NULL, NULL);
    close(server);
    unlink(addr.sun_path);
    if (s >= 0 && fcntl(s, F_SETFD, FD_CLOEXEC) == 0 &&
        !setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof(on)) &&
        !setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout)) &&
        !setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout)) &&
        authorized(s, uid, parent, app, core, &receiver) &&
        recv(s, claim, sizeof(claim), MSG_WAITALL) == sizeof(claim) &&
        !memcmp(claim, protocol, 4) && !memcmp(claim+4, value, 36)) {
        result = supervise(s, session, receiver, core, scope, parent);
    }
    if (s >= 0) close(s);
    return result;
}
