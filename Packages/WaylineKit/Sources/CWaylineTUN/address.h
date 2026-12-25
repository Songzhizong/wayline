// Fixed, isolated IPv4 profile. No route socket writes.
#pragma once
#include "CRoutes.h"
#include "recovery.h"
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <string.h>

static bool overlaps_lab(const Route *r) {
    if (r->family != 4 || r->prefix == 0) return false;
    struct in_addr dst;
    if (inet_pton(AF_INET, r->target, &dst) != 1) return true;
    if (r->prefix < 0) return dst.s_addr != INADDR_ANY;
    int bits = r->prefix < 30 ? r->prefix : 30;
    return ((ntohl(dst.s_addr) ^ ntohl(inet_addr(LAB_IP))) >> (32 - bits)) == 0;
}

static inline int address_present(void) {
    struct ifaddrs *list;
    if (getifaddrs(&list)) return -1;
    int found = 0;
    for (struct ifaddrs *it = list; it; it = it->ifa_next) {
        if (!it->ifa_addr || it->ifa_addr->sa_family != AF_INET) continue;
        struct sockaddr_in *addr = (struct sockaddr_in *)it->ifa_addr;
        if ((ntohl(addr->sin_addr.s_addr ^ inet_addr(LAB_IP)) >> 2) == 0) found = 1;
    }
    freeifaddrs(list);
    return found;
}

typedef struct { unsigned index, hosts, networks, other; } Attached;

static inline void classify(Route *r, void *context) {
    Attached *a = context;
    bool own = a->index && (unsigned)r->index == a->index;
    if (!overlaps_lab(r) && !own) return;
    if (own && r->prefix == 32 && !strcmp(r->target, LAB_IP)) a->hosts++;
    else if (own && r->prefix == 30 && !strcmp(r->target, "198.18.0.0")) a->networks++;
    else a->other++;
}
