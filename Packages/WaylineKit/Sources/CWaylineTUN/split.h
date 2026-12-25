// Isolated IPv4 experiment. Only fixed destinations, never client-supplied prefixes.
#pragma once
#include "eligibility.h"
#include <stdio.h>

#define SCOPED_ATTRIBUTE "local.wayline.tun.scoped.v1"
#define SPLIT_ATTRIBUTE "local.wayline.tun.split.v1"
typedef struct Split {
    uuid_t session;
    Route original;
    uint32_t address, mask;
} Split;

// Version 6 follows sing-tun's Darwin ranges. Leave 0/8 out so a
// lookup of the unspecified address still reaches the physical default.
enum { SPLIT_VERSION = 6, SPLIT_COUNT = 8 };
static const struct {
    const char *target, *probe;
    int prefix;
} split_ranges[SPLIT_COUNT] = {
    {"1.0.0.0",   "1.0.0.13",      8},
    {"2.0.0.0",   "2.0.0.13",      7},
    {"4.0.0.0",   "4.0.0.13",      6},
    {"8.0.0.0",   "8.0.0.13",      5},
    {"16.0.0.0",  "16.0.0.13",     4},
    {"32.0.0.0",  "32.0.0.13",     3},
    {"64.0.0.0",  "100.64.0.1",    2},
    {"128.0.0.0", "198.51.100.13", 1},
};

static Route split_row(unsigned slot, unsigned index) {
    Route row = {.family = 4, .prefix = split_ranges[slot].prefix, .index = (int)index, .flags = RTF_UP | RTF_STATIC};
    strlcpy(row.target, split_ranges[slot].target, sizeof(row.target));
    return row;
}

// Failure-only frame. No raw Route, interface index, addresses or struct padding.
// Points 1–8 are table entries, 9–16 effective routes, 17 the installed bitmask.
typedef struct {
    char marker, stage, reason;
    uint8_t point, differences, expected, actual, flags[8], ordinal;
} SplitDiagnostic;
_Static_assert(sizeof(SplitDiagnostic) == 16, "route diagnostic wire size");

static bool split_failure(SplitDiagnostic *detail, char code) {
    if (detail && !detail->reason) detail->reason = code;
    return false;
}

static void route_difference(SplitDiagnostic *detail, char code, unsigned point, Route expected, Route actual) {
    if (!detail || detail->reason) return;
    detail->reason = code;
    detail->point = point;
    detail->differences = (expected.index != actual.index) |
        ((expected.family != actual.family) << 1) |
        ((expected.scope != actual.scope || expected.gatewayScope != actual.gatewayScope) << 2) |
        (!!strncmp(expected.target, actual.target, sizeof(actual.target)) << 3) |
        (!!strncmp(expected.gateway, actual.gateway, sizeof(actual.gateway)) << 4);
    detail->expected = expected.prefix;
    detail->actual = actual.prefix;
    uint32_t flags[] = {htonl(expected.flags), htonl(actual.flags)};
    memcpy(detail->flags, flags, sizeof(flags));
}

static bool matches_split_row(Route row, unsigned slot, unsigned index) {
    Route expected = split_row(slot, index);
    // Darwin may mark the network route as global and request cloning on insertion.
    row.flags &= ~(RTF_CLONING | RTF_PRCLONING | RTF_GLOBAL);
    return same_route(&row, &expected);
}

static bool valid_split(const Split *s, const uuid_t session, unsigned index) {
    if (!index || index == (unsigned)s->original.index || uuid_compare(s->session, session) ||
        !baseline(&s->original)) return false;
    NetworkLink primary = {.ip = s->address, .mask = s->mask};
    return usable_host(primary.ip, primary.mask) && on_link(&primary, gateway_ip(&s->original));
}

static inline bool read_split(int fd, const uuid_t session, unsigned index, Split *s, unsigned version) {
    LabRecord record;
    return lab_read(fd, &record) && record.version == version && record.index == index &&
           !uuid_compare(record.session, session) &&
           fgetxattr(fd, version == 5 ? SCOPED_ATTRIBUTE : SPLIT_ATTRIBUTE, s, sizeof(*s), 0, 0) == sizeof(*s) &&
           valid_split(s, session, index);
}

typedef struct {
    Eligibility network;
    Attached attached;
    unsigned seen;
    bool scoped;
    unsigned installed;
    SplitDiagnostic *detail;
} SplitCheck;

// A scoped default must never act as the ordinary system default.
static bool scoped_default(const Route *r, unsigned index) {
    int required = RTF_UP | RTF_IFSCOPE | RTF_STATIC;
    return r->family == 4 && r->index == (int)index && r->prefix == 0 &&
           !strcmp(r->target, "0.0.0.0") && !r->gateway[0] &&
           (r->flags & required) == required &&
           !(r->flags & ~(required | RTF_DONE | RTF_CLONING | RTF_PRCLONING | RTF_GLOBAL | RTF_IFREF));
}

// Darwin clones a scoped host entry on first use of a bound socket.
// Only accept direct, kernel-generated children on this live utun.
static bool scoped_clone(const Route *r) {
    int required = RTF_UP | RTF_IFSCOPE | RTF_HOST | RTF_WASCLONED;
    return r->family == 4 && r->prefix == 32 && !r->gateway[0] && !overlaps_lab(r) &&
           (r->flags & required) == required &&
           !(r->flags & ~(required | RTF_GLOBAL | RTF_IFREF | RTF_PROTO3));
}

static void observe_split(Route *row, void *context) {
    SplitCheck *c = context;
    unsigned own = c->attached.index;
    unsigned slot = SPLIT_COUNT;
    if (row->prefix >= 1 && row->prefix <= SPLIT_COUNT) {
        unsigned candidate = SPLIT_COUNT - row->prefix;
        if (!strcmp(row->target, split_ranges[candidate].target)) slot = candidate;
    }
    if (own && row->index == (int)own) {
        if (c->installed == (c->scoped ? 1 : SPLIT_COUNT) && scoped_clone(row)) return;
        if (c->scoped && scoped_default(row, own)) {
            if (c->seen) c->network.issues |= OTHER_PATH;
            c->seen = 1;
        } else if (!c->scoped && slot < SPLIT_COUNT) {
            bool duplicate = c->seen & (1u << slot);
            if (duplicate || !matches_split_row(*row, slot, own)) {
                route_difference(c->detail, duplicate ? '1' : '0', slot + 1, split_row(slot, own), *row);
                c->network.issues |= OTHER_PATH;
            }
            c->seen |= 1u << slot;
        } else {
            classify(row, &c->attached);
            if (row->flags & (RTF_GATEWAY | RTF_BLACKHOLE | RTF_REJECT)) c->network.issues |= OTHER_PATH;
        }
    } else if (slot < SPLIT_COUNT) {
        route_difference(c->detail, '0', slot + 1, split_row(slot, own), *row);
        c->network.issues |= OTHER_PATH;
    } else if (row->prefix == 1) {
        c->network.issues |= OTHER_PATH;
    } else check_path(row, &c->network);
}

typedef enum { SPLIT_NORMAL, SPLIT_SCOPED, SPLIT_LOWERED } SplitPhase;

static bool split_table(const Split *s, unsigned own, unsigned installed, const Topology *expected,
                        SplitPhase phase, SplitDiagnostic *detail) {
    SplitCheck c = {.network.original = s->original, .attached.index = own, .scoped = phase == SPLIT_SCOPED, .installed = installed, .detail = detail};
    if (!sample_addresses(&c.network, own)) return split_failure(detail, 'A');
    if (c.network.address != s->address || c.network.mask != s->mask) return split_failure(detail, 'B');
    if (routes(4, observe_split, &c)) return split_failure(detail, 'C');
    if (routes(6, check_path, &c.network)) return split_failure(detail, 'D');
    check_ipv6_lookup(&c.network);
    if ((own && !expected) || (expected && !same_topology(expected, &c.network.topology)))
        return split_failure(detail, 'E');
    unsigned issues = eligibility_result(&c.network);
    if (c.network.defaults != 1 || (c.network.issues & UNSAFE_EXIT)) return split_failure(detail, 'F');
    if (issues & UNSAFE_EXIT) return split_failure(detail, 'Z');
    if (issues & ADDRESS_IN_USE) return split_failure(detail, 'G');
    if (issues & IPV6_PATH) return split_failure(detail, 'H');
    if (issues & OTHER_PATH) return split_failure(detail, 'I');
    if (issues) return split_failure(detail, 'J');
    if (c.attached.other) return split_failure(detail, 'K');
    // Darwin may withdraw the interface route while the Helper holds the utun down.
    if (own && phase != SPLIT_LOWERED && !c.attached.hosts && !c.attached.networks) return split_failure(detail, 'L');
    if (c.attached.hosts > 1 || c.attached.networks > 1) return split_failure(detail, 'M');
    if (c.seen != (1u << installed) - 1) {
        if (detail) {
            detail->point = 17;
            detail->expected = (1u << installed) - 1;
            detail->actual = c.seen;
        }
        return split_failure(detail, 'N');
    }
    return true;
}

static bool check_routes(const Split *s, unsigned own, unsigned installed, const Topology *topology,
                         SplitPhase phase, SplitDiagnostic *detail) {
    bool scoped = phase == SPLIT_SCOPED;
    if (scoped && (!own || installed > 1)) return false;
    if (installed > SPLIT_COUNT || (!own && installed) || !split_table(s, own, installed, topology, phase, detail)) return false;
    // Numeric lookups only. Keep the scoped experiment's two original probes.
    for (unsigned i = scoped ? SPLIT_COUNT - 2 : 0; i < SPLIT_COUNT; ++i) {
        Route selected;
        const char *probe = split_ranges[i].probe;
        bool upper = i == SPLIT_COUNT - 1;
        if (lookupNumeric(4, probe, &selected)) {
            if (detail) detail->point = i + 9;
            return split_failure(detail, upper ? '2' : 'O');
        }
        selected.flags &= ~RTF_DONE;
        if (!scoped && i < installed) {
            if (!matches_split_row(selected, i, own)) {
                route_difference(detail, '0', i + 9, split_row(i, own), selected);
                return false;
            }
        } else if (!same_route(&selected, &s->original)) {
            route_difference(detail, upper ? 'Q' : 'P', i + 9, s->original, selected);
            return false;
        }
        if (scoped && installed && (lookupScopedIPv4(probe, own, &selected) ||
                                    !scoped_default(&selected, own))) return false;
    }
    // The local controller, DNS worker and test peers must remain reachable.
    Route loop;
    unsigned lo = if_nametoindex("lo0");
    if (!lo || lookupNumeric(4, "127.0.0.1", &loop) || loop.family != 4 ||
        loop.index != (int)lo || loop.prefix < 8 || loop.prefix > 32 ||
        !(loop.flags & RTF_UP) || (loop.flags & (RTF_BLACKHOLE | RTF_REJECT))) return split_failure(detail, 'S');
    Route gateway;
    if (lookupNumeric(4, s->original.gateway, &gateway) || gateway.family != 4 ||
        gateway.index != s->original.index || !(gateway.flags & RTF_UP) ||
        (gateway.flags & (RTF_GATEWAY | RTF_REJECT | RTF_BLACKHOLE)) ||
        gateway.prefix < 1 || gateway.prefix > 32) return split_failure(detail, 'T');
    uint32_t mask = UINT32_MAX << (32 - gateway.prefix);
    struct in_addr target;
    if ((mask & s->mask) != s->mask || inet_pton(AF_INET, gateway.target, &target) != 1 ||
        ntohl(target.s_addr) != (gateway_ip(&s->original) & mask)) return split_failure(detail, 'T');
    return split_table(s, own, installed, topology, phase, detail);
}

static inline bool route_matches(const Split *s, unsigned own, unsigned installed, const Topology *topology,
                                 bool scoped) {
    return check_routes(s, own, installed, topology, scoped ? SPLIT_SCOPED : SPLIT_NORMAL, NULL);
}

static inline bool split_matches(const Split *s, unsigned own, unsigned installed, const Topology *topology) {
    return route_matches(s, own, installed, topology, false);
}

static inline bool prepare_split(Split *s, const uuid_t session, Topology *topology) {
    Eligibility network;
    if (uuid_is_null(session) || inspect_network(&network)) return false;
    *s = (Split){.original = network.original, .address = network.address, .mask = network.mask};
    uuid_copy(s->session, session);
    *topology = network.topology;
    return split_matches(s, 0, 0, topology);
}

// Process observations are live evidence, never persisted as recovery authority.
typedef struct {
    pid_t parent, receiver;
    bool (*permitted)(pid_t, pid_t);
    const Topology *topology;
} SplitGuard;

static bool check_split_owner(int fd, const Split *s, unsigned index, const char *name, SplitGuard guard,
                              bool scoped, SplitDiagnostic *detail) {
    LabRecord record;
    Split saved;
    if (!guard.permitted(guard.parent, guard.receiver)) return split_failure(detail, 'U');
    if (!lab_read(fd, &record) || strcmp(record.name, name) || if_nametoindex(name) != index)
        return split_failure(detail, 'V');
    if (!read_split(fd, s->session, index, &saved, scoped ? 5 : SPLIT_VERSION) || !same_route(&saved.original, &s->original) ||
        saved.address != s->address || saved.mask != s->mask) return split_failure(detail, 'W');
    if (!batch_leased(fd, s->session)) return split_failure(detail, 'X');
    return true;
}

static bool split_ready(int fd, const Split *s, unsigned index, const char *name, SplitGuard guard, bool scoped) {
    return check_split_owner(fd, s, index, name, guard, scoped, NULL);
}

typedef bool (*SplitLinkAction)(const char *, unsigned, BatchLink, SplitDiagnostic *);

// Caller holds the directory lock and pins the utun. Any failure, including
// an ambiguous ADD, requires releasing the holders and independent recovery.
static inline bool install_split(int fd, const Split *s, unsigned index, const char *name,
                                 SplitGuard guard, SplitLinkAction link, bool (*command)(char *const []),
                                 SplitDiagnostic *detail) {
    char *stage = &detail->stage;
    *stage = 'c';
    if (!check_split_owner(fd, s, index, name, guard, false, detail)) return false;
    *stage = 'd';
    if (!check_routes(s, index, 0, guard.topology, SPLIT_NORMAL, detail)) return false;
    *stage = 'e';
    if (!link(name, index, LOWER, detail)) return false;
    for (unsigned i = 0; i < SPLIT_COUNT; ++i) {
        detail->ordinal = i + 1;
        char cidr[INET_ADDRSTRLEN + 3];
        snprintf(cidr, sizeof(cidr), "%s/%d", split_ranges[i].target, split_ranges[i].prefix);
        char *args[] = {"route", "-n", "add", "-net", cidr,
                        "-interface", (char *)name, NULL};
        *stage = i ? 'i' : 'f';
        if (!check_routes(s, index, i, guard.topology, SPLIT_LOWERED, detail) ||
            !check_split_owner(fd, s, index, name, guard, false, detail)) return false;
        if (!link(name, index, REQUIRE_DOWN, detail)) return split_failure(detail, 'Y');
        *stage = i ? 'j' : 'g';
        if (!command(args)) return false;
        *stage = i ? 'k' : 'h';
        if (!link(name, index, REQUIRE_DOWN, detail) ||
            !check_routes(s, index, i + 1, guard.topology, SPLIT_LOWERED, detail)) return false;
    }
    detail->ordinal = 0;
    *stage = 'l';
    if (!check_split_owner(fd, s, index, name, guard, false, detail) || !link(name, index, REQUIRE_DOWN, detail)) return false;
    *stage = 'm';
    if (!link(name, index, RAISE, detail)) return false;
    *stage = 'n';
    return check_routes(s, index, SPLIT_COUNT, guard.topology, SPLIT_NORMAL, detail) && check_split_owner(fd, s, index, name, guard, false, detail);
}

// Version 5 is a single interface-scoped ADD. No global fallback, even on
// unsupported kernels. The pinned utun is the only rollback mechanism.
static inline bool install_scoped(int fd, const Split *s, unsigned index, const char *name,
                                  SplitGuard guard, bool (*command)(char *const [])) {
    char *args[] = {"route", "-n", "add", "-net", "-ifscope", (char *)name,
                    "0.0.0.0/0", "-interface", (char *)name, NULL};
    return route_matches(s, index, 0, guard.topology, true) &&
           split_ready(fd, s, index, name, guard, true) && command(args) &&
           route_matches(s, index, 1, guard.topology, true) &&
           split_ready(fd, s, index, name, guard, true);
}
