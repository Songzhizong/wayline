// Test-only second owner. No CHANGE or DELETE. The creator holds the directory
// lock at the barrier immediately before ADD #2, after verifying ADD #1.
#include <errno.h>
#include <net/if.h>
#include <net/if_utun.h>
#include <signal.h>
#include <stdio.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/sys_domain.h>
#include <batch.h>
#include <configure.h>
#include <target.h>
#define CHECK(expr) do { if (!(expr)) return 1; } while (0)
#define PEER_IP "198.18.0.5"

static void overlap(Route *route, void *context) {
    if (route->family != 4 || route->prefix == 0) return;
    struct in_addr dst;
    if (route->prefix > 32 || inet_pton(AF_INET, route->target, &dst) != 1 ||
        (route->prefix < 0 ? dst.s_addr != INADDR_ANY :
         (ntohl(dst.s_addr ^ inet_addr(PEER_IP)) >> (32 - route->prefix)) == 0))
        *(bool *)context = true;
}

int main(int argc, char **argv) {
    uuid_t session;
    CHECK(argc == 2 && !getuid() && !geteuid() && !uuid_parse(argv[1], session));
    alarm(40);
    int dir = open(LAB_DIRECTORY, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat info;
    CHECK(dir >= 0 && !fstat(dir, &info) && !info.st_uid && (info.st_mode & 07777) == 0700);
    int fd = openat(dir, LAB_RECORD, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    LabRecord record;
    Batch batch;
    CHECK(fd >= 0 && !fstat(fd, &info) && !info.st_uid && lab_read(fd, &record) && record.version == 3);
    CHECK(read_batch(fd, session, record.index, &batch) && lab_active(fd, session));
    CHECK(flock(fd, LOCK_EX | LOCK_NB) < 0 && errno == EWOULDBLOCK);
    bool conflict = false;
    CHECK(!routes(4, overlap, &conflict) && !conflict && batch_matches(&batch, record.index, 1));

    struct ctl_info ctl = {.ctl_name = UTUN_CONTROL_NAME};
    int tunnel = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    CHECK(tunnel >= 0 && !ioctl(tunnel, CTLIOCGINFO, &ctl));
    struct sockaddr_ctl addr = {.sc_len = sizeof(addr), .sc_family = AF_SYSTEM,
                                .ss_sysaddr = AF_SYS_CONTROL, .sc_id = ctl.ctl_id};
    char name[IFNAMSIZ] = {0};
    socklen_t length = sizeof(name);
    CHECK(!connect(tunnel, (struct sockaddr *)&addr, sizeof(addr)) &&
          !getsockopt(tunnel, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, name, &length));
    unsigned index = if_nametoindex(name);
    CHECK(index && index != record.index);
    int config = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(config >= 0 && assign_ipv4(config, name, PEER_IP, UINT32_MAX));
    close(config);
    CHECK(lab_active(fd, session) && batch_matches(&batch, record.index, 1));
    char *args[] = {"route", "-n", "add", "-host", (char *)targets[1], "-interface", name, NULL};
    CHECK(run_route(args));
    Route selected, expected = planned(1, index);
    CHECK(lookup_host(1, &selected) && same_route(&selected, &expected));
    CHECK(write(1, "P", 1) == 1);
    char stop;
    CHECK(read(0, &stop, 1) == 1 && stop == 'X');
    CHECK(lab_read(fd, &record) && record.revoked && !uuid_compare(record.session, session));
    CHECK(lookup_host(1, &selected) && same_route(&selected, &expected));
    close(tunnel);
    return 0;
}
