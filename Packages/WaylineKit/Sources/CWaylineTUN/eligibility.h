// Read-only admission checks for the first isolated IPv4 experiment.
// Never use a clean sample as permission to change routes.
#pragma once
#include "batch.h"
#include <net/if.h>

enum {
    UNKNOWN_NETWORK = 1, UNSAFE_EXIT = 2, OTHER_PATH = 4,
    IPV6_PATH = 8, ADDRESS_IN_USE = 16, TUNNEL_PATH = 32
};

enum { MAX_LINKS = 32 };
typedef struct {
    int index;
    uint32_t ip, mask, gateway;
    bool bridge, scoped;
    struct in6_addr ula, peer;
    bool point;
} NetworkLink;

// Only live observations. Never use an auxiliary interface as recovery authority.
typedef struct {
    unsigned count;
    NetworkLink links[MAX_LINKS];
} Topology;

typedef struct {
    Route original;
    unsigned issues, defaults;
    uint32_t address, mask;
    int loop, own;
    Topology topology;
    struct {
        bool connected, connected6, neighbor;
        uint32_t clone;
    } evidence[MAX_LINKS];
} Eligibility;

static NetworkLink *find_link(Topology *t, int index) {
    for (unsigned i = 0; i < t->count; ++i)
        if (t->links[i].index == index) return &t->links[i];
    return NULL;
}

static NetworkLink *sample_link(Eligibility *s, int index) {
    NetworkLink *link = find_link(&s->topology, index);
    if (link) return link;
    if (index <= 0 || s->topology.count == MAX_LINKS) {
        s->issues |= UNKNOWN_NETWORK;
        return NULL;
    }
    link = &s->topology.links[s->topology.count++];
    link->index = index;
    return link;
}

static inline bool same_topology(const Topology *expected, Topology *current) {
    if (expected->count != current->count) return false;
    for (unsigned i = 0; i < expected->count; ++i) {
        const NetworkLink *a = &expected->links[i], *b = find_link(current, a->index);
        if (!b || a->ip != b->ip || a->mask != b->mask || a->gateway != b->gateway ||
            a->scoped != b->scoped || a->bridge != b->bridge || a->point != b->point ||
            !IN6_ARE_ADDR_EQUAL(&a->ula, &b->ula) || !IN6_ARE_ADDR_EQUAL(&a->peer, &b->peer)) return false;
    }
    return true;
}

static bool usable_host(uint32_t ip, uint32_t mask) {
    uint32_t wildcard = ~mask;
    return mask > 0x80000000u && !(wildcard & (wildcard + 1)) && wildcard >= 3 &&
           (ip & wildcard) && (ip & wildcard) != wildcard;
}

static uint32_t gateway_ip(const Route *route) {
    struct in_addr gateway;
    return inet_pton(AF_INET, route->gateway, &gateway) == 1 ? ntohl(gateway.s_addr) : 0;
}

static bool on_link(const NetworkLink *link, uint32_t gateway) {
    return usable_host(gateway, link->mask) && !((gateway ^ link->ip) & link->mask) && gateway != link->ip;
}

static void check_address(Eligibility *s, int index, unsigned flags, const struct sockaddr *address,
                          const struct sockaddr *mask) {
    if (!address || !(flags & IFF_UP) || (flags & IFF_LOOPBACK)) return;
    if (address->sa_family == AF_INET6) {
        const struct in6_addr *ip = &((const struct sockaddr_in6 *)address)->sin6_addr;
        if (IN6_IS_ADDR_LINKLOCAL(ip)) {
            if (index != s->own && (flags & IFF_POINTOPOINT) && (flags & IFF_RUNNING)) {
                NetworkLink *link = sample_link(s, index);
                if (link) link->point = true;
            }
            return;
        }
        static const unsigned char mask64[16] = {255,255,255,255,255,255,255,255};
        if ((ip->s6_addr[0] & 0xfe) != 0xfc || !(flags & IFF_RUNNING) || (flags & IFF_POINTOPOINT) ||
            !mask || mask->sa_family != AF_INET6 ||
            memcmp(&((const struct sockaddr_in6 *)mask)->sin6_addr, mask64, 16)) {
            s->issues |= IPV6_PATH;
            return;
        }
        NetworkLink *link = sample_link(s, index);
        if (!link) return;
        for (unsigned i = 0; i < s->topology.count; ++i)
            if (!memcmp(ip, &s->topology.links[i].ula, 8)) s->issues |= IPV6_PATH;
        if (!IN6_IS_ADDR_UNSPECIFIED(&link->ula)) s->issues |= IPV6_PATH;
        link->ula = *ip;
        return;
    }
    if (address->sa_family != AF_INET) return;
    if (flags & IFF_POINTOPOINT) s->issues |= TUNNEL_PATH;
    if (!index || !(flags & IFF_RUNNING) || !mask || mask->sa_family != AF_INET) {
        s->issues |= UNKNOWN_NETWORK;
        return;
    }
    uint32_t ip = ntohl(((const struct sockaddr_in *)address)->sin_addr.s_addr);
    if ((ip >> 16) == 0xa9fe) return;
    uint32_t bits = ntohl(((const struct sockaddr_in *)mask)->sin_addr.s_addr);
    if (!usable_host(ip, bits)) s->issues |= UNSAFE_EXIT;
    NetworkLink *link = sample_link(s, index);
    if (!link) return;
    for (unsigned i = 0; i < s->topology.count; ++i) {
        NetworkLink *other = &s->topology.links[i];
        if (other->ip && (link == other || !((ip ^ other->ip) & bits & other->mask))) s->issues |= OTHER_PATH;
    }
    link->ip = ip;
    link->mask = bits;
    if (index == s->original.index) {
        s->address = ip;
        s->mask = bits;
    }
}

static bool local_ipv6(Eligibility *s, Route *row) {
    struct in6_addr ip;
    if (inet_pton(AF_INET6, row->target, &ip) != 1 || row->prefix > 128) return false;
    if ((IN6_IS_ADDR_LINKLOCAL(&ip) && row->prefix >= 10) ||
        (IN6_IS_ADDR_MULTICAST(&ip) && row->prefix >= 8) ||
        (IN6_IS_ADDR_LOOPBACK(&ip) && row->prefix == 128)) return true;
    if (!(row->flags & RTF_UP) || (row->flags & (RTF_BLACKHOLE | RTF_REJECT | RTF_PROXY |
        RTF_DYNAMIC | RTF_MODIFIED | RTF_CONDEMNED | RTF_DEAD))) return false;
    NetworkLink *link = find_link(&s->topology, row->index);
    if (!row->prefix) {
        int required = RTF_GATEWAY | RTF_IFSCOPE;
        return link && link->point && !link->ip && IN6_IS_ADDR_UNSPECIFIED(&link->ula) &&
               IN6_IS_ADDR_UNSPECIFIED(&ip) && IN6_IS_ADDR_UNSPECIFIED(&link->peer) &&
               (row->flags & required) == required && !(row->flags & (RTF_STATIC | RTF_HOST)) &&
               row->gatewayScope == row->index && inet_pton(AF_INET6, row->gateway, &link->peer) == 1 &&
               IN6_IS_ADDR_LINKLOCAL(&link->peer);
    }
    if ((ip.s6_addr[0] & 0xfe) != 0xfc || (row->flags & RTF_GATEWAY)) return false;
    if (row->prefix == 128 && row->index == s->loop && (row->flags & RTF_LOCAL)) {
        for (unsigned i = 0; i < s->topology.count; ++i)
            if (IN6_ARE_ADDR_EQUAL(&s->topology.links[i].ula, &ip)) return true;
    }
    if (!link || memcmp(&ip, &link->ula, 8)) return false;
    if (row->prefix == 128)
        return (row->flags & (RTF_HOST | RTF_LLINFO | RTF_IFSCOPE | RTF_WASCLONED | RTF_STATIC)) ==
               (RTF_HOST | RTF_LLINFO | RTF_IFSCOPE | RTF_WASCLONED);
    if (row->prefix != 64 || (row->flags & RTF_IFSCOPE) || memcmp(ip.s6_addr + 8, &in6addr_any, 8))
        return false;
    unsigned i = (unsigned)(link - s->topology.links);
    if (s->evidence[i].connected6) return false;
    s->evidence[i].connected6 = true;
    return true;
}

static bool local_ipv4(Eligibility *s, Route *row, uint32_t ip) {
    if (!row->prefix && !(row->flags & RTF_IFSCOPE)) {
        if (row->flags & (RTF_PROXY | RTF_DYNAMIC | RTF_MODIFIED | RTF_CONDEMNED | RTF_DEAD)) return false;
        s->defaults++;
        if (!same_route(row, &s->original)) s->issues |= UNSAFE_EXIT;
        return true;
    }
    if ((row->prefix >= 8 && (ip >> 24) == 127) ||
        (row->prefix >= 16 && (ip >> 16) == 0xa9fe) ||
        (row->prefix >= 4 && IN_MULTICAST(ip)) ||
        (row->prefix == 32 && ip == UINT32_MAX)) return true;
    if (!(row->flags & RTF_UP) || (row->flags & (RTF_BLACKHOLE | RTF_REJECT | RTF_PROXY |
        RTF_DYNAMIC | RTF_MODIFIED | RTF_CONDEMNED | RTF_DEAD))) return false;
    if (row->prefix == 32 && row->index == s->loop && (row->flags & RTF_LOCAL) && !(row->flags & RTF_GATEWAY)) {
        for (unsigned i = 0; i < s->topology.count; ++i)
            if (ip && s->topology.links[i].ip == ip) return true;
    }
    NetworkLink *link = find_link(&s->topology, row->index);
    if (!link || !link->ip) return false;
    unsigned i = (unsigned)(link - s->topology.links);
    uint32_t gw = gateway_ip(row);
    if (!row->prefix) {
        if (ip || link->scoped || (row->flags & RTF_HOST)) return false;
        link->scoped = true;
        if (!(row->flags & RTF_GATEWAY))
            return link->bridge && !row->gateway[0] && (row->flags & RTF_CLONING);
        link->gateway = gw;
        return on_link(link, gw) && (link->index != s->original.index || !strcmp(row->gateway, s->original.gateway));
    }
    if (!(row->flags & RTF_GATEWAY) && !((ip ^ link->ip) & link->mask)) {
        if (row->prefix == 32) return true;
        if ((UINT32_MAX << (32 - row->prefix)) != link->mask || (ip & ~link->mask) ||
            (row->flags & RTF_IFSCOPE)) return false;
        if (s->evidence[i].connected) return false;
        s->evidence[i].connected = true;
        return true;
    }
    // Host caches may precede their scoped defaults in the routing dump.
    int required = RTF_HOST | RTF_WASCLONED | RTF_IFSCOPE;
    if (row->prefix != 32 || (row->flags & required) != required || (row->flags & RTF_STATIC)) return false;
    if (!(row->flags & RTF_GATEWAY)) {
        s->evidence[i].neighbor = true;
        return link->bridge && (row->flags & RTF_LLINFO) && !row->gateway[0];
    }
    if (!on_link(link, gw) || (s->evidence[i].clone && s->evidence[i].clone != gw)) return false;
    s->evidence[i].clone = gw;
    return true;
}

static void check_path(Route *row, void *context) {
    Eligibility *s = context;
    struct in_addr dst;
    if (row->prefix < 0 || row->index <= 0) s->issues |= UNKNOWN_NETWORK;
    else if (row->family == 6) {
        if (!local_ipv6(s, row)) s->issues |= IPV6_PATH;
    } else if (row->family != 4 || row->prefix > 32 || inet_pton(AF_INET, row->target, &dst) != 1)
        s->issues |= UNKNOWN_NETWORK;
    else {
        if (overlaps_lab(row)) s->issues |= ADDRESS_IN_USE;
        if (!local_ipv4(s, row, ntohl(dst.s_addr))) s->issues |= OTHER_PATH;
    }
}

static unsigned eligibility_result(Eligibility *s) {
    unsigned issues = s->issues;
    NetworkLink *primary = find_link(&s->topology, s->original.index);
    if (!primary || s->defaults != 1 || !baseline(&s->original) ||
        !on_link(primary, gateway_ip(&s->original))) return issues | UNSAFE_EXIT;
    for (unsigned i = 0; i < s->topology.count; ++i) {
        NetworkLink *link = &s->topology.links[i];
        if (link->ip && !s->evidence[i].connected) issues |= UNSAFE_EXIT;
        if (!IN6_IS_ADDR_UNSPECIFIED(&link->ula) && !s->evidence[i].connected6) issues |= IPV6_PATH;
        uint32_t gw = link == primary ? gateway_ip(&s->original) : link->gateway;
        if ((s->evidence[i].clone && s->evidence[i].clone != gw) ||
            (s->evidence[i].neighbor && (!link->scoped || link->gateway))) issues |= OTHER_PATH;
    }
    return issues;
}

static inline void check_ipv6_lookup(Eligibility *s) {
    Route selected;
    int status = lookupNumeric(6, "2001:db8::1", &selected);
    if (status != ESRCH) s->issues |= status ? UNKNOWN_NETWORK : IPV6_PATH;
}

// A prepared tunnel has exactly one address in the reserved range. All
// other interfaces must continue to satisfy the original admission policy.
static inline bool sample_addresses(Eligibility *s, unsigned own) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list)) return false;
    s->loop = if_nametoindex("lo0");
    s->own = own;
    unsigned attached = 0;
    for (struct ifaddrs *it = list; it; it = it->ifa_next) {
        if (!it->ifa_addr) continue;
        unsigned index = if_nametoindex(it->ifa_name);
        if (!index) s->issues |= UNKNOWN_NETWORK;
        if (it->ifa_addr->sa_family == AF_INET) {
            uint32_t ip = ((struct sockaddr_in *)it->ifa_addr)->sin_addr.s_addr;
            if (own && index == own) {
                if (ip != inet_addr(LAB_IP) || !(it->ifa_flags & IFF_POINTOPOINT) ||
                    !it->ifa_netmask || it->ifa_netmask->sa_family != AF_INET ||
                    ntohl(((struct sockaddr_in *)it->ifa_netmask)->sin_addr.s_addr) != 0xfffffffc)
                    s->issues |= ADDRESS_IN_USE;
                attached++;
                continue;
            }
            if ((ntohl(ip ^ inet_addr(LAB_IP)) >> 2) == 0) s->issues |= ADDRESS_IN_USE;
        }
        if (index == (unsigned)s->original.index && (!strncmp(it->ifa_name, "utun", 4) ||
            (it->ifa_flags & (IFF_POINTOPOINT | IFF_LOOPBACK)))) s->issues |= UNSAFE_EXIT;
        check_address(s, index, it->ifa_flags, it->ifa_addr, it->ifa_netmask);
        NetworkLink *link = find_link(&s->topology, index);
        if (link && !strncmp(it->ifa_name, "bridge", 6)) link->bridge = true;
    }
    freeifaddrs(list);
    return attached == (own ? 1u : 0u);
}

static inline unsigned inspect_network(Eligibility *state) {
    *state = (Eligibility){0};
    if (!lookup_host(0, &state->original) || !baseline(&state->original) || !sample_addresses(state, 0))
        return UNKNOWN_NETWORK | UNSAFE_EXIT;
    if (routes(4, check_path, state) || routes(6, check_path, state)) state->issues |= UNKNOWN_NETWORK;
    for (unsigned i = 0; i < TARGET_COUNT; ++i) {
        Route selected;
        if (!lookup_host(i, &selected) || !same_route(&selected, &state->original)) state->issues |= OTHER_PATH;
    }
    check_ipv6_lookup(state);
    return eligibility_result(state);
}
