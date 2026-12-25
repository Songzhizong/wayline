// All network observations and changes are in memory. Only the journal is real.
#define LAB_FIXTURE
#define LAB_EMBED
#include "recover.c"
#include "../../Packages/WaylineKit/Sources/CWaylineTUN/lifetime.h"
#include <assert.h>
#include <sys/wait.h>

enum { INDEX = 65535 };
#define NAME "utun65535"
enum Fault { OK, MISSING_BEFORE, MISSING_WHILE_DOWN, MISSING_AFTER, PREWRITE, BAD_FLAGS, BEFORE, LOST_ACK, INTERRUPT, UP_EARLY, OPEN_FAILED, BAD_GATEWAY, BAD_LOOP, REDIRECT,
             IPV6, V6_ROUTE, V6_UNKNOWN, AUX_CHANGE, RENUMBER, EXIT_CHANGE, DUPLICATE, OTHER_APP, LOST_LEASE, CORRUPT, WRONG_NAME, AFTER_UP };
static Route original = {.family=4, .target="0.0.0.0", .gateway="203.0.113.1", .index=3,
                         .flags=RTF_UP|RTF_GATEWAY};
static Route local = {.family=4, .target="203.0.113.0", .prefix=24, .index=3, .flags=RTF_UP};
static struct {
    Route rows[SPLIT_COUNT], foreign;
    unsigned writes, at, opened;
    int lookupFlags;
    bool tun, down, ipv6, changed, redirect, duplicate, bad_gateway, bad_loop;
    int lease, v6status;
    bool aux_changed;
    enum Fault fault;
    char failure;
} net;

unsigned if_nametoindex(const char *name) {
    if (!strcmp(name,"en1")) return 5;
    if (!strcmp(name,"lo0")) return 1;
    return !strcmp(name,"en0") ? 3 : net.tun && !strcmp(name,NAME) ? INDEX : 0;
}

struct if_nameindex *if_nameindex(void) {
    static struct if_nameindex list[] = {{3,"en0"}, {INDEX,NAME}, {0,NULL}};
    list[1].if_index = net.tun ? INDEX : 0;
    return list;
}
void if_freenameindex(struct if_nameindex *list) { (void)list; }

int getifaddrs(struct ifaddrs **list) {
    if (net.failure == 'A') return -1;
    static struct sockaddr_in ips[4];
    static struct ifaddrs rows[3];
    static struct sockaddr_in aux = {.sin_family=AF_INET}, mask = {.sin_family=AF_INET};
    mask.sin_addr.s_addr = inet_addr("255.255.255.128");
    aux.sin_addr.s_addr = inet_addr(net.aux_changed ? "192.0.2.140" : "192.0.2.150");
    const char *values[] = {net.changed ? "203.0.113.6" : "203.0.113.5", "255.255.255.0",
                            LAB_IP, "255.255.255.252"};
    for (unsigned i = 0; i < 4; i++) {
        ips[i].sin_family = AF_INET;
        ips[i].sin_addr.s_addr = inet_addr(values[i]);
    }
    rows[0] = (struct ifaddrs){.ifa_name="en0", .ifa_flags=IFF_UP|IFF_RUNNING,
        .ifa_addr=(struct sockaddr *)&ips[0], .ifa_netmask=(struct sockaddr *)&ips[1],
        .ifa_next=&rows[2]};
    rows[2] = (struct ifaddrs){.ifa_name="en1", .ifa_flags=IFF_UP|IFF_RUNNING,
        .ifa_addr=(struct sockaddr *)&aux, .ifa_netmask=(struct sockaddr *)&mask,
        .ifa_next=net.tun ? &rows[1] : NULL};
    rows[1] = (struct ifaddrs){.ifa_name=NAME, .ifa_flags=IFF_POINTOPOINT|(net.down ? 0 : IFF_UP),
        .ifa_addr=(struct sockaddr *)&ips[2], .ifa_netmask=(struct sockaddr *)&ips[3]};
    if (net.failure == 'G') rows[1].ifa_netmask = NULL;
    *list = rows;
    return 0;
}
void freeifaddrs(struct ifaddrs *list) { (void)list; }

int routes(int version, Receiver visit, void *ctx) {
    if ((version == 4 && net.failure == 'C') || (version == 6 && net.failure == 'D')) return -1;
    if (version == 6) {
        Route v6 = {.family=6, .target="::", .index=3, .flags=RTF_UP};
        if (net.ipv6) visit(&v6, ctx);
        return 0;
    }
    Route loop = {.family=4, .target="127.0.0.0", .prefix=8, .index=1, .flags=RTF_UP};
    visit(&loop, ctx);
    if (net.failure != 'F') visit(&original, ctx);
    if (net.failure != 'Z') visit(&local, ctx);
    Route aux = {.family=4, .index=5, .prefix=25, .target="192.0.2.128", .flags=RTF_UP};
    visit(&aux, ctx);
    if (net.tun) {
        Route host = {.family=4, .target=LAB_IP, .prefix=32, .index=INDEX, .flags=RTF_HOST|RTF_UP};
        if (net.failure != 'L' && net.fault != MISSING_BEFORE &&
            !(net.fault == MISSING_WHILE_DOWN && net.down) &&
            !(net.fault == MISSING_AFTER && (net.down || net.opened))) visit(&host, ctx);
        if (net.failure == 'M') visit(&host, ctx);
        if (net.failure == 'K') { host.prefix = 27; visit(&host, ctx); }
        if (net.failure == 'N') { Route early = split_row(0, INDEX); visit(&early, ctx); }
        for (unsigned i = 0; i < net.writes; i++) visit(&net.rows[i], ctx);
        if (net.duplicate) visit(&net.rows[0], ctx);
    }
    if (net.foreign.family) visit(&net.foreign, ctx);
    return 0;
}

typedef struct { uint32_t ip; Route best; } Query;
static void select_path(Route *row, void *ctx) {
    Query *q = ctx;
    if (row->prefix <= q->best.prefix) return;
    uint32_t mask = row->prefix ? UINT32_MAX << (32 - row->prefix) : 0;
    if (!((ntohl(inet_addr(row->target)) ^ q->ip) & mask)) q->best = *row;
}

int lookupNumeric(int version, const char *ip, Route *row) {
    if (version == 6) return net.v6status;
    assert(version == 4);
    Query q = {.ip=ntohl(inet_addr(ip)), .best.prefix=-1};
    routes(4, select_path, &q);
    if (net.failure == 'O') return ESRCH;
    *row = q.best;
    if ((net.failure == 'P' && !strcmp(ip, "100.64.0.1")) ||
        (net.failure == 'Q' && !strcmp(ip, "198.51.100.13"))) row->index = INDEX;
    if (net.redirect && net.writes && !net.rows[0].prefix && !strcmp(ip, "100.64.0.1")) *row = net.rows[0];
    if (net.redirect && row->index == INDEX && row->prefix >= 1 && row->prefix <= 8) *row = original;
    if (row->index == INDEX && row->prefix >= 1 && row->prefix <= 8) row->flags |= net.lookupFlags;
    if (net.bad_loop && row->index == 1) row->index = INDEX;
    if (net.bad_gateway && !strcmp(ip, original.gateway)) row->flags |= RTF_BLACKHOLE;
    row->flags |= RTF_DONE;
    return 0;
}

static bool change_link(const char *name, unsigned index, BatchLink action, SplitDiagnostic *detail) {
    assert(index == INDEX && !strcmp(name,NAME));
    if (action == LOWER) {
        net.down = true;
        if (net.fault == PREWRITE) {
            net.failure = (char)net.at;
            switch (net.failure) {
            case 'B': net.changed = true; break;
            case 'E': net.aux_changed = true; break;
            case 'H': net.ipv6 = true; break;
            case 'I': net.foreign = (Route){.family=4,.prefix=24,.index=9,.target="192.0.2.0"}; break;
            case 'J': net.foreign = (Route){.family=4, .prefix=-1}; break;
            case 'S': net.bad_loop = true; break;
            case 'T': net.bad_gateway = true; break;
            case 'X': close(net.lease); net.lease = -1; break;
            case 'Y': net.down = false; break;
            }
        }
    }
    if (action == REQUIRE_DOWN) return net.down || split_failure(detail, 'Y');
    if (action == RAISE) {
        assert(net.down && net.writes == SPLIT_COUNT && !net.opened);
        if (net.fault == OPEN_FAILED) return split_failure(detail, '7');
        net.opened++;
        net.down = false;
        if (net.fault == AFTER_UP) net.redirect = true;
    }
    return true;
}

static bool command(char *const args[]) {
    assert(net.down && !net.opened && net.writes < SPLIT_COUNT);
    static const char *cidrs[] = {"1.0.0.0/8", "2.0.0.0/7", "4.0.0.0/6", "8.0.0.0/5",
                                  "16.0.0.0/4", "32.0.0.0/3", "64.0.0.0/2", "128.0.0.0/1"};
    const char *expected[] = {"route", "-n", "add", "-net", cidrs[net.writes],
                              "-interface", NAME};
    for (unsigned i = 0; i < 7; i++) assert(args[i] && !strcmp(args[i], expected[i]));
    assert(!args[7]);
    if (net.writes + 1 == net.at && net.fault == BEFORE) return false;
    Route row = {.family=4, .prefix=8-(int)net.writes, .index=INDEX, .flags=RTF_STATIC|RTF_UP};
    row.flags |= net.writes ? RTF_CLONING : RTF_PRCLONING;
    if (net.fault == MISSING_WHILE_DOWN || net.fault == BAD_FLAGS) row.flags |= RTF_GLOBAL;
    snprintf(row.target, sizeof(row.target), "%u.0.0.0", 1u << net.writes);
    net.rows[net.writes++] = row;
    if (net.writes != net.at) return true;
    switch (net.fault) {
    case BAD_FLAGS: net.rows[net.writes - 1].flags |= RTF_REJECT; break;
    case INTERRUPT: _exit(42);
    case LOST_ACK: return false;
    case BAD_LOOP: net.bad_loop = true; break;
    case UP_EARLY: net.down = false; break;
    case BAD_GATEWAY: net.bad_gateway = true; break;
    case REDIRECT: net.redirect = true; break;
    case V6_ROUTE: net.v6status = 0; break;
    case V6_UNKNOWN: net.v6status = ETIMEDOUT; break;
    case AUX_CHANGE: net.aux_changed = true; break;
    case IPV6: net.ipv6 = true; break;
    case RENUMBER: net.changed = true; break;
    case EXIT_CHANGE: original.index = 4; break;
    case DUPLICATE: net.duplicate = true; break;
    case LOST_LEASE: close(net.lease); net.lease = -1; break;
    default: break;
    }
    return true;
}

static bool exclusive(pid_t parent, pid_t receiver) {
    assert(parent == 2 && receiver == 3);
    if (net.failure == 'U') return false;
    return net.fault != OTHER_APP || net.writes < net.at;
}

int lookupScopedIPv4(const char *address, unsigned index, Route *result) {
    assert(index == INDEX && net.tun && net.writes == 1);
    if (net.fault == REDIRECT && !strcmp(address, "198.51.100.13")) return ESRCH;
    *result = net.rows[0];
    result->flags |= RTF_DONE;
    return 0;
}

static bool scoped_command(char *const args[]) {
    const char *expected[] = {"route", "-n", "add", "-net", "-ifscope", NAME, "0.0.0.0/0", "-interface", NAME};
    for (unsigned i = 0; i < 9; ++i) assert(args[i] && !strcmp(args[i], expected[i]));
    assert(!args[9] && !net.writes && !net.down);
    if (net.fault == BEFORE) return false;
    net.rows[0] = (Route){.family=4, .index=INDEX, .target="0.0.0.0", .flags=RTF_STATIC|RTF_IFSCOPE|RTF_UP};
    net.writes++;
    if (net.fault == UP_EARLY) net.rows[0].flags &= ~RTF_IFSCOPE;
    if (net.fault == BAD_GATEWAY) net.rows[0].flags |= RTF_GATEWAY;
    if (net.fault == DUPLICATE) net.duplicate = true;
    if (net.fault == AUX_CHANGE) net.aux_changed = true;
    return net.fault != LOST_ACK;
}

static void scoped_exercise(enum Fault fault) {
    memset(&net, 0, sizeof(net));
    net.v6status = ESRCH;
    net.fault = fault;
    uuid_t session;
    uuid_generate(session);
    Split intent, saved;
    Topology topology;
    assert(prepare_split(&intent, session, &topology));
    int dir = open("state", O_RDONLY|O_DIRECTORY);
    assert(dir >= 0 && !flock(dir, LOCK_EX|LOCK_NB));
    net.tun = true;
    net.lease = lab_begin_split(dir, session, INDEX, NAME, &intent, true);
    int fd = openat(dir, LAB_RECORD, O_RDWR);
    assert(net.lease >= 0 && fd >= 0 && read_split(fd, session, INDEX, &saved, 5));
    assert(!read_split(fd, session, INDEX, &saved, SPLIT_VERSION));
    SplitGuard guard = {2, 3, exclusive, &topology};
    SplitDiagnostic diagnostic = {0};
    assert(!install_split(fd, &intent, INDEX, NAME, guard, change_link, command, &diagnostic));
    assert(!net.down && !net.writes);
    bool ok = install_scoped(fd, &intent, INDEX, NAME, guard, scoped_command);
    assert(ok == (fault == OK));
    assert(net.writes == (unsigned)(fault != BEFORE && fault != OTHER_APP));
    if (ok) {
        assert(!split_matches(&intent, INDEX, 0, &topology));
        net.foreign = (Route){.family=4, .index=INDEX, .prefix=32, .target="198.51.100.12",
            .flags=RTF_UP|RTF_HOST|RTF_IFSCOPE|RTF_WASCLONED|RTF_IFREF|RTF_GLOBAL};
        assert(route_matches(&intent, INDEX, 1, &topology, true));
        net.writes = 0;
        assert(!route_matches(&intent, INDEX, 0, &topology, true));
        net.writes = 1;
        int forbidden[] = {RTF_STATIC, RTF_GATEWAY, RTF_BLACKHOLE, RTF_REJECT, RTF_PROXY};
        for (unsigned i = 0; i < sizeof(forbidden)/sizeof(*forbidden); ++i) {
            net.foreign.flags |= forbidden[i];
            assert(!route_matches(&intent, INDEX, 1, &topology, true));
            net.foreign.flags &= ~forbidden[i];
        }
        net.foreign.flags &= ~RTF_IFSCOPE;
        assert(!route_matches(&intent, INDEX, 1, &topology, true));
        net.foreign = (Route){0};
        net.redirect = true;
        assert(!route_matches(&intent, INDEX, 1, &topology, true));
        net.redirect = false;
        net.rows[0].flags |= RTF_BLACKHOLE;
        assert(!route_matches(&intent, INDEX, 1, &topology, true));
    }
    close(fd);
    close(dir);
    close(net.lease);
    net.tun = false;
    assert(lab_recover(session, false) == CLEAN);
}

static void exercise(enum Fault fault, unsigned at) {
    memset(&net, 0, sizeof(net));
    net.v6status = ESRCH;
    net.fault = fault;
    net.at = at;
    uuid_t session, stale;
    uuid_generate(session);
    uuid_generate(stale);
    Split intent;
    Topology topology;
    if (fault == OK) {
        net.v6status = 0;
        assert(!prepare_split(&intent, session, &topology));
        net.v6status = EACCES;
        assert(!prepare_split(&intent, session, &topology));
        net.v6status = ESRCH;
    }
    assert(prepare_split(&intent, session, &topology));
    int dir = open("state", O_RDONLY|O_DIRECTORY);
    assert(dir >= 0 && !flock(dir, LOCK_EX|LOCK_NB));
    net.tun = true;
    assert(lab_begin_split(dir, stale, INDEX, NAME, &intent, false) < 0);
    net.lease = lab_begin_split(dir, session, INDEX, NAME, &intent, false);
    int fd = openat(dir, LAB_RECORD, O_RDWR);
    Batch legacy;
    assert(net.lease >= 0 && fd >= 0 && !read_batch(fd, session, INDEX, &legacy));
    assert(!install_scoped(fd, &intent, INDEX, NAME, (SplitGuard){2, 3, exclusive, &topology}, scoped_command));
    if (fault == OK) {
        uint8_t legacyVersion = 4;
        assert(pwrite(fd, &legacyVersion, 1, 1) == 1);
        Split saved;
        assert(!read_split(fd, session, INDEX, &saved, SPLIT_VERSION));
        close(net.lease);
        close(fd);
        close(dir);
        net.tun = false;
        assert(lab_recover(session, false) == CLEAN);
        net.tun = true;
        dir = open("state", O_RDONLY|O_DIRECTORY);
        assert(dir >= 0 && !flock(dir, LOCK_EX|LOCK_NB));
        net.lease = lab_begin_split(dir, session, INDEX, NAME, &intent, false);
        fd = openat(dir, LAB_RECORD, O_RDWR);
        assert(net.lease >= 0 && fd >= 0);
    }
    if (fault == CORRUPT) assert(!fsetxattr(fd, SPLIT_ATTRIBUTE, "x", 1, 0, XATTR_REPLACE));
    SplitDiagnostic diagnostic = {0};
    if (fault == OK) {
        SplitGuard guard = {2, 3, exclusive, &topology};
        Split changed = intent;
        changed.address ^= 1;
        assert(!check_split_owner(fd, &intent, INDEX, "utun2", guard, false, &diagnostic) && diagnostic.reason == 'V');
        diagnostic = (SplitDiagnostic){0};
        assert(!check_split_owner(fd, &changed, INDEX, NAME, guard, false, &diagnostic) && diagnostic.reason == 'W');
        diagnostic = (SplitDiagnostic){0};
        assert(!net.writes && !net.opened);
    }
    bool ok = install_split(fd, &intent, INDEX, fault == WRONG_NAME ? "utun2" : NAME,
                            (SplitGuard){2, 3, exclusive, &topology}, change_link, command, &diagnostic);
    char stage = diagnostic.stage;
    assert(ok == (fault == OK || fault == MISSING_WHILE_DOWN));
    if (ok) assert(!diagnostic.reason);
    if (fault == BAD_FLAGS) {
        assert(stage == (at == 1 ? 'h' : 'k') && diagnostic.reason == '0' && diagnostic.point == at);
        assert(diagnostic.ordinal == at);
        uint32_t flags[2];
        memcpy(flags, diagnostic.flags, sizeof(flags));
        assert(ntohl(flags[0]) == (RTF_UP | RTF_STATIC) && ntohl(flags[1]) == (unsigned)net.rows[at-1].flags);
    }
    if (fault == REDIRECT || fault == AFTER_UP) {
        assert(diagnostic.reason == '0' && diagnostic.point == 9 && diagnostic.differences & 1);
        assert(diagnostic.expected == 8 && diagnostic.actual == 0);
    }
    if (fault == DUPLICATE) assert(diagnostic.reason == '1');
    if (fault == UP_EARLY) assert(diagnostic.reason == 'Y');
    if (fault == OPEN_FAILED) assert(diagnostic.reason == '7');
    if (fault == MISSING_AFTER || fault == MISSING_BEFORE) assert(diagnostic.reason == 'L');
    if (fault == OTHER_APP || fault == LOST_LEASE) {
        assert(stage == (at < SPLIT_COUNT ? 'i' : 'l'));
        assert(diagnostic.reason == (fault == OTHER_APP ? 'U' : 'X'));
    }
    if (fault == MISSING_BEFORE) assert(stage == 'd' && !net.down && !net.writes);
    if (fault == MISSING_AFTER) assert(stage == 'n' && net.writes == SPLIT_COUNT);
    if (fault == CORRUPT || fault == WRONG_NAME) assert(stage == 'c');
    if (fault == BEFORE || fault == LOST_ACK) assert(stage == (at == 1 ? 'g' : 'j'));
    if (fault == UP_EARLY || fault == DUPLICATE) assert(stage == (at == 1 ? 'h' : 'k'));
    if (fault == OPEN_FAILED) assert(stage == 'm');
    if (fault == AFTER_UP) assert(stage == 'n');
    assert(net.opened == (unsigned)(ok || fault == AFTER_UP || fault == MISSING_AFTER));
    if (fault == PREWRITE) {
        assert(stage == 'f' && diagnostic.reason == (char)at && !net.writes && !net.opened);
        if (at == 'N') assert(diagnostic.point == 17 && !diagnostic.expected && diagnostic.actual == 1);
        net.failure = 0;
        net.foreign = (Route){0};
        net.aux_changed = false;
    } else if (fault == CORRUPT || fault == WRONG_NAME) assert(!net.writes);
    else if (!ok && fault != AFTER_UP && fault != OPEN_FAILED && fault != MISSING_AFTER)
        assert(net.writes == at - (fault == BEFORE));
    if (ok) {
        assert(net.writes == SPLIT_COUNT && !net.down);
        Route selected;
        assert(!lookupNumeric(4, "0.0.0.0", &selected) && selected.prefix == 0 && selected.index == 3);
        assert(!lookupNumeric(4, "0.255.255.255", &selected) && selected.prefix == 0);
        for (unsigned i = 1; i <= 255; ++i) {
            if (i == 127) continue;
            char ip[INET_ADDRSTRLEN];
            snprintf(ip, sizeof(ip), "%u.1.2.3", i);
            assert(!lookupNumeric(4, ip, &selected) && selected.index == INDEX);
        }
        for (unsigned i = 0; i < SPLIT_COUNT; i++) {
            net.rows[i].index = 9;
            assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
            net.rows[i].index = INDEX;
        }
        net.foreign = (Route){.family=4, .prefix=1, .index=INDEX, .target="0.0.0.0", .flags=RTF_STATIC|RTF_UP};
        assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.foreign = (Route){0};
        net.failure = 'L';
        assert(!route_matches(&intent, INDEX, SPLIT_COUNT, &topology, false));
        net.failure = 0;
        assert(!split_matches(&intent, INDEX, SPLIT_COUNT, NULL));
        const int invalid[] = {RTF_GATEWAY, RTF_BLACKHOLE, RTF_REJECT, RTF_IFSCOPE, RTF_WASCLONED,
                               RTF_STATIC, RTF_UP};
        for (unsigned i = 0; i < sizeof(invalid)/sizeof(*invalid); ++i) {
            net.rows[0].flags ^= invalid[i];
            assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
            net.rows[0].flags ^= invalid[i];
        }
        net.lookupFlags = RTF_REJECT;
        assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.lookupFlags = 0;
        net.rows[0].flags &= ~RTF_PRCLONING;
        net.rows[1].flags &= ~RTF_CLONING;
        assert(split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.aux_changed = true;
        assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.aux_changed = false;
        net.v6status = 0;
        assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.v6status = ESRCH;
        net.foreign = (Route){.family=4, .prefix=32, .index=INDEX, .target="198.51.100.12",
            .flags=RTF_UP|RTF_HOST|RTF_WASCLONED|RTF_IFSCOPE};
        assert(split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.foreign.flags |= RTF_STATIC;
        assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.foreign = (Route){.family=4, .prefix=32, .index=3, .target="198.51.100.15", .gateway="203.0.113.1",
            .flags=RTF_UP|RTF_HOST|RTF_GATEWAY|RTF_WASCLONED|RTF_IFSCOPE};
        assert(split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.foreign.flags |= RTF_STATIC;
        assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.foreign.flags &= ~(RTF_STATIC | RTF_IFSCOPE);
        assert(!split_matches(&intent, INDEX, SPLIT_COUNT, &topology));
        net.foreign = (Route){0};
    }
    if (net.lease >= 0) close(net.lease);
    close(dir);
    net.tun = false;
    assert(lab_recover(stale, false) == CONFLICT && lab_active(fd, session));
    if (fault == CORRUPT) {
        assert(lab_recover(session, false) == INVALID);
        assert(!fsetxattr(fd, SPLIT_ATTRIBUTE, &intent, sizeof(intent), 0, XATTR_REPLACE));
    }
    close(fd);
    if (ok) {
        net.foreign = split_row(0, 9);
        assert(lab_recover(session, false) == PENDING && net.foreign.index == 9);
        net.foreign = (Route){0};
    }
    if (net.v6status != ESRCH || net.changed || net.ipv6 || original.index != 3 || net.bad_loop || net.bad_gateway)
        assert(lab_recover(session, false) == PENDING);
    net.v6status = ESRCH;
    net.changed = net.ipv6 = net.bad_loop = net.bad_gateway = false;
    original.index = 3;
    assert(lab_recover(session, false) == CLEAN && lab_recover(session, false) == CLEAN);
}

int main(void) {
    // Observed on the first /1 after a successful route add on macOS.
    Route observed = split_row(0, INDEX);
    observed.flags = 0x40010801;
    assert(matches_split_row(observed, 0, INDEX));
    assert(!matches_split_row(observed, 1, INDEX));
    assert(!matches_split_row(observed, 0, INDEX - 1));
    observed.prefix = 2;
    assert(!matches_split_row(observed, 0, INDEX));
    observed.prefix = 8;
    strlcpy(observed.gateway, "192.0.2.1", sizeof(observed.gateway));
    assert(!matches_split_row(observed, 0, INDEX));
    puts("PASS global split route flags and strict destination, interface, prefix and gateway checks");
    const uint64_t second = 1000000000ULL;
    TUNLifetime daily = lifetime_begin(0, true), experiment = lifetime_begin(0, false);
    for (unsigned i = 1; i <= 120; ++i) {
        assert(lifetime_beat(&daily, i * second, false));
        if (!(i % 3)) assert(lifetime_beat(&daily, i * second, true));
        assert(!lifetime_beat(&experiment, i * second, true));
        assert(lifetime_beat(&experiment, i * second, false) == (i < 30));
    }
    TUNLifetime silent = daily;
    assert(!lifetime_beat(&silent, 123 * second, true));
    for (unsigned i = 121; i < 132; ++i) assert(lifetime_beat(&daily, i * second, false));
    assert(!lifetime_beat(&daily, 132 * second, false));
    assert(!lifetime_beat(&daily, 132 * second, true));
    puts("PASS daily dual heartbeat, independent expiry and fixed experimental cap");
    umask(077);
    assert(!mkdir("state", 0700));
    enum Fault scoped[] = {OK, BEFORE, LOST_ACK, UP_EARLY, BAD_GATEWAY, DUPLICATE, AUX_CHANGE, REDIRECT, OTHER_APP};
    for (unsigned i = 0; i < sizeof(scoped)/sizeof(*scoped); ++i) scoped_exercise(scoped[i]);
    puts("PASS scoped-only default, unchanged ordinary selection, independent journal and recovery");
    exercise(MISSING_BEFORE, 0);
    exercise(MISSING_WHILE_DOWN, 0);
    exercise(MISSING_AFTER, 0);
    puts("PASS interface route required before lowering, after raising and during operation");
    for (const char *code = "ABCDEFGHIJKMNOPQSTUXYZ"; *code; ++code) exercise(PREWRITE, *code);
    puts("PASS first route pre-write diagnostics, zero writes and recovery");
    exercise(OK, 0);
    exercise(WRONG_NAME, 0);
    exercise(CORRUPT, 0);
    exercise(OPEN_FAILED, 0);
    exercise(AFTER_UP, 0);
    enum Fault faults[] = {BAD_FLAGS, BEFORE, LOST_ACK, UP_EARLY, BAD_GATEWAY, BAD_LOOP, REDIRECT, IPV6, V6_ROUTE, V6_UNKNOWN, AUX_CHANGE,
                           RENUMBER, EXIT_CHANGE, DUPLICATE, OTHER_APP, LOST_LEASE};
    for (unsigned at = 1; at <= SPLIT_COUNT; at++) {
        for (unsigned i = 0; i < sizeof(faults)/sizeof(*faults); i++) exercise(faults[i], at);
        pid_t child = fork();
        assert(child >= 0);
        if (!child) { exercise(INTERRUPT, at); _exit(1); }
        int result;
        assert(waitpid(child, &result, 0) == child && WIFEXITED(result) && WEXITSTATUS(result) == 42);
        int fd = open("state/session", O_RDONLY);
        LabRecord record;
        assert(fd >= 0 && lab_read(fd, &record) && record.version == SPLIT_VERSION);
        close(fd);
        assert(lab_recover(record.session, false) == CLEAN);
    }
    assert(!rmdir("state"));
    puts("PASS offline IPv4 split transaction, interruption and recovery");
}
