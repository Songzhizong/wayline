// Isolated IPv4 experiment. Only fixed destinations, never client-supplied prefixes.
#pragma once
#include "eligibility.h"

#define SCOPED_ATTRIBUTE "local.wayline.tun.scoped.v1"
#define SPLIT_ATTRIBUTE "local.wayline.tun.split.v1"
typedef struct Split {
    uuid_t session;
    Route original;
    uint32_t address, mask;
} Split;

// Version 4 defines both prefixes and their order, independent of host batches.
static Route split_row(unsigned slot, unsigned index) {
    Route row = {.family = 4, .prefix = 1, .index = (int)index, .flags = RTF_UP | RTF_STATIC};
    strlcpy(row.target, slot ? "128.0.0.0" : "0.0.0.0", sizeof(row.target));
    return row;
}

static bool matches_split_row(Route row, unsigned slot, unsigned index) {
    Route expected = split_row(slot, index);
    // Darwin may mark a unicast network route for cloning on insertion.
    row.flags &= ~(RTF_CLONING | RTF_PRCLONING);
    return same_route(&row, &expected);
}

static bool valid_split(const Split *s, const uuid_t session, unsigned index) {
    if (!index || index == (unsigned)s->original.index || uuid_compare(s->session, session) ||
        !baseline(&s->original)) return false;
    NetworkLink primary = {.ip = s->address, .mask = s->mask};
    return usable_host(primary.ip, primary.mask) && on_link(&primary, gateway_ip(&s->original));
}

static inline bool read_split(int fd, const uuid_t session, unsigned index, Split *s, bool scoped) {
    LabRecord record;
    return lab_read(fd, &record) && record.version == (scoped ? 5 : 4) && record.index == index &&
           !uuid_compare(record.session, session) &&
           fgetxattr(fd, scoped ? SCOPED_ATTRIBUTE : SPLIT_ATTRIBUTE, s, sizeof(*s), 0, 0) == sizeof(*s) &&
           valid_split(s, session, index);
}

typedef struct {
    Eligibility network;
    Attached attached;
    unsigned seen;
    bool scoped;
    unsigned installed;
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
    if (own && row->index == (int)own) {
        if (c->installed == (c->scoped ? 1 : 2) && scoped_clone(row)) return;
        if (c->scoped && scoped_default(row, own)) {
            if (c->seen) c->network.issues |= OTHER_PATH;
            c->seen = 1;
        } else if (!c->scoped && row->prefix == 1) {
            unsigned slot = strcmp(row->target, "0.0.0.0") != 0;
            if ((c->seen & (1u << slot)) || !matches_split_row(*row, slot, own)) c->network.issues |= OTHER_PATH;
            c->seen |= 1u << slot;
        } else {
            classify(row, &c->attached);
            if (row->flags & (RTF_GATEWAY | RTF_BLACKHOLE | RTF_REJECT)) c->network.issues |= OTHER_PATH;
        }
    } else if (row->prefix == 1) c->network.issues |= OTHER_PATH;
    else check_path(row, &c->network);
}

static bool split_table(const Split *s, unsigned own, unsigned installed, const Topology *expected, bool scoped) {
    SplitCheck c = {.network.original = s->original, .attached.index = own, .scoped = scoped, .installed = installed};
    if (!sample_addresses(&c.network, own) || c.network.address != s->address || c.network.mask != s->mask ||
        routes(4, observe_split, &c) || routes(6, check_path, &c.network)) return false;
    check_ipv6_lookup(&c.network);
    if (own && !expected) return false;
    if (expected && !same_topology(expected, &c.network.topology)) return false;
    return !eligibility_result(&c.network) && !c.attached.other &&
           (!own || c.attached.hosts + c.attached.networks) && c.attached.hosts <= 1 &&
           c.attached.networks <= 1 && c.seen == (1u << installed) - 1;
}

static inline bool route_matches(const Split *s, unsigned own, unsigned installed, const Topology *topology,
                                 bool scoped) {
    if (scoped && (!own || installed > 1)) return false;
    if (installed > 2 || (!own && installed) || !split_table(s, own, installed, topology, scoped)) return false;
    // Numeric routing lookups only. Neither sentinel may lie on the local subnet.
    // A health datagram to .12 may already have cloned its host route.
    const char *probes[] = {"100.64.0.1", "198.51.100.13"};
    for (unsigned i = 0; i < 2; ++i) {
        Route selected;
        if (lookupNumeric(4, probes[i], &selected)) return false;
        selected.flags &= ~RTF_DONE;
        if (!scoped && i < installed) {
            if (!matches_split_row(selected, i, own)) return false;
        } else if (!same_route(&selected, &s->original)) return false;
        if (scoped && installed && (lookupScopedIPv4(probes[i], own, &selected) ||
                                    !scoped_default(&selected, own))) return false;
    }
    // The local controller, DNS worker and test peers must remain reachable.
    Route loop;
    unsigned lo = if_nametoindex("lo0");
    if (!lo || lookupNumeric(4, "127.0.0.1", &loop) || loop.family != 4 ||
        loop.index != (int)lo || loop.prefix < 8 || loop.prefix > 32 ||
        !(loop.flags & RTF_UP) || (loop.flags & (RTF_BLACKHOLE | RTF_REJECT))) return false;
    Route gateway;
    if (lookupNumeric(4, s->original.gateway, &gateway) || gateway.family != 4 ||
        gateway.index != s->original.index || !(gateway.flags & RTF_UP) ||
        (gateway.flags & (RTF_GATEWAY | RTF_REJECT | RTF_BLACKHOLE)) ||
        gateway.prefix < 1 || gateway.prefix > 32) return false;
    uint32_t mask = UINT32_MAX << (32 - gateway.prefix);
    struct in_addr target;
    return (mask & s->mask) == s->mask && inet_pton(AF_INET, gateway.target, &target) == 1 &&
           ntohl(target.s_addr) == (gateway_ip(&s->original) & mask) &&
           split_table(s, own, installed, topology, scoped);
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

static bool split_ready(int fd, const Split *s, unsigned index, const char *name, SplitGuard guard, bool scoped) {
    LabRecord record;
    Split saved;
    return guard.permitted(guard.parent, guard.receiver) &&
           lab_read(fd, &record) && !strcmp(record.name, name) && if_nametoindex(name) == index &&
           read_split(fd, s->session, index, &saved, scoped) && same_route(&saved.original, &s->original) &&
           saved.address == s->address && saved.mask == s->mask && batch_leased(fd, s->session);
}

// Caller holds the directory lock and pins the utun. Any failure, including
// an ambiguous ADD, requires releasing the holders and independent recovery.
static inline bool install_split(int fd, const Split *s, unsigned index, const char *name,
                                 SplitGuard guard, BatchLinkAction link, bool (*command)(char *const [])) {
    if (!split_ready(fd, s, index, name, guard, false) || !split_matches(s, index, 0, guard.topology) || !link(name, index, LOWER))
        return false;
    for (unsigned i = 0; i < 2; ++i) {
        char *args[] = {"route", "-n", "add", "-net", i ? "128.0.0.0/1" : "0.0.0.0/1",
                        "-interface", (char *)name, NULL};
        if (!split_matches(s, index, i, guard.topology) || !split_ready(fd, s, index, name, guard, false) ||
            !link(name, index, REQUIRE_DOWN) || !command(args) ||
            !link(name, index, REQUIRE_DOWN) || !split_matches(s, index, i + 1, guard.topology)) return false;
    }
    return split_ready(fd, s, index, name, guard, false) && link(name, index, REQUIRE_DOWN) &&
           link(name, index, RAISE) && split_matches(s, index, 2, guard.topology) && split_ready(fd, s, index, name, guard, false);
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
