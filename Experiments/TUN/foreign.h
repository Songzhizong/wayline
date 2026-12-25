// Separate test process. It only changes the lab's live, fixed host route.
// Closing its own utun is its sole cleanup mechanism.
#pragma once
#define FOREIGN_IP "198.18.0.5"

static void check_overlap(Route *route, void *context) {
    if (route->family != 4 || route->prefix == 0) return;
    struct in_addr dst;
    if (route->prefix > 32 || inet_pton(AF_INET, route->target, &dst) != 1 ||
        (route->prefix < 0 ? dst.s_addr != INADDR_ANY :
         (ntohl(dst.s_addr ^ inet_addr(FOREIGN_IP)) >> (32 - route->prefix)) == 0))
        *(bool *)context = true;
}

static void foreign_owner(const uuid_t session) {
    int dir = open(LAB_DIRECTORY, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    struct stat info;
    CHECK(dir >= 0 && !fstat(dir, &info) && !info.st_uid && (info.st_mode & 07777) == 0700);
    CHECK(!flock(dir, LOCK_EX | LOCK_NB));
    int fd = openat(dir, LAB_RECORD, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    LabRecord record;
    CHECK(fd >= 0 && !fstat(fd, &info) && !info.st_uid && lab_read(fd, &record));
    CHECK(record.version == 2 && lab_active(fd, session));
    CHECK(flock(fd, LOCK_EX | LOCK_NB) < 0 && errno == EWOULDBLOCK);
    CHECK(target_ready(record.index));
    bool conflict = false;
    CHECK(!routes(4, check_overlap, &conflict) && !conflict);

    int tunnel = create_tunnel();
    char name[IFNAMSIZ] = {0};
    unsigned index = identity(tunnel, name);
    CHECK(index != record.index);
    int config = socket(AF_INET, SOCK_DGRAM, 0);
    CHECK(config >= 0);
    CHECK(assign_ipv4(config, name, FOREIGN_IP, UINT32_MAX));
    close(config);

    CHECK(lab_active(fd, session) && if_nametoindex(record.name) == record.index);
    CHECK(target_ready(record.index));
    char *args[] = {"route", "-n", "change", "-host", LAB_TARGET, "-interface", name,
                    "-ifp", name, "-ifa", FOREIGN_IP, NULL};
    CHECK(run_route(args));
    close(dir);
    Route selected = {0};
    CHECK(!lookupNumeric(4, LAB_TARGET, &selected) && selected.prefix == 32 &&
          (unsigned)selected.index == index);
    puts("FOREIGN");
    fflush(stdout);
    char stop;
    CHECK(read(STDIN_FILENO, &stop, 1) == 1 && stop == 'X');
    // This read-only descriptor holds no lock. lab_read requires a linked
    // journal, so premature deletion fails even if this inode is still open.
    CHECK(lab_read(fd, &record) && record.revoked && !uuid_compare(session, record.session));
    close(fd);
    CHECK(identity(tunnel, name) == index);
    CHECK(!lookupNumeric(4, LAB_TARGET, &selected) && selected.prefix == 32 &&
          (unsigned)selected.index == index);
    close(tunnel);
}
