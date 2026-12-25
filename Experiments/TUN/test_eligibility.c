#include "../../Packages/WaylineKit/Sources/CWaylineTUN/eligibility.h"
#include <assert.h>
#include <stdio.h>

static Eligibility clean(void) {
    Eligibility s = {.original = {.family=4, .index=3, .target="0.0.0.0", .gateway="192.0.2.1",
                                  .flags=RTF_UP|RTF_GATEWAY}};
    struct sockaddr_in ip = {.sin_family=AF_INET, .sin_addr.s_addr=inet_addr("192.0.2.5")};
    struct sockaddr_in mask = {.sin_family=AF_INET, .sin_addr.s_addr=inet_addr("255.255.255.0")};
    check_address(&s, 3, IFF_UP | IFF_RUNNING, (struct sockaddr *)&ip, (struct sockaddr *)&mask);
    Route local = {.family=4, .index=3, .target="192.0.2.0", .prefix=24, .flags=RTF_UP};
    check_path(&local, &s);
    check_path(&s.original, &s);
    return s;
}

static void auxiliary(Eligibility *s, const char *value) {
    struct sockaddr_in ip = {.sin_family=AF_INET, .sin_addr.s_addr=inet_addr(value)};
    struct sockaddr_in mask = {.sin_family=AF_INET, .sin_addr.s_addr=inet_addr("255.255.255.0")};
    check_address(s, 4, IFF_UP | IFF_RUNNING, (struct sockaddr *)&ip, (struct sockaddr *)&mask);
}

static void multiple_links(void) {
    Eligibility s = clean();
    auxiliary(&s, "203.0.113.5");
    assert(eligibility_result(&s));
    Route local = {.family=4, .index=4, .prefix=24, .target="203.0.113.0", .flags=RTF_UP};
    Route scoped = {.family=4, .index=4, .target="0.0.0.0", .gateway="203.0.113.1",
                    .flags=RTF_UP|RTF_GATEWAY|RTF_IFSCOPE};
    Route cache = {.family=4, .index=4, .prefix=32, .target="198.51.100.15", .gateway="203.0.113.1",
                   .flags=RTF_UP|RTF_HOST|RTF_GATEWAY|RTF_IFSCOPE|RTF_WASCLONED};
    check_path(&local, &s);
    assert(!eligibility_result(&s));
    Eligibility direct = s;
    check_path(&cache, &s);
    assert(eligibility_result(&s));
    check_path(&scoped, &s);
    assert(!eligibility_result(&s));
    Eligibility t = direct;
    check_path(&scoped, &t);
    assert(!eligibility_result(&t) && same_topology(&t.topology, &s.topology));
    assert(!same_topology(&direct.topology, &s.topology));
    NetworkLink first = t.topology.links[0];
    t.topology.links[0] = t.topology.links[1];
    t.topology.links[1] = first;
    assert(same_topology(&t.topology, &s.topology));
    t = s;
    check_path(&scoped, &t);
    assert(eligibility_result(&t));
    int bad[] = {RTF_BLACKHOLE, RTF_REJECT, RTF_STATIC, RTF_PROXY, RTF_MODIFIED};
    for (unsigned i = 0; i < sizeof(bad)/sizeof(*bad); i++) {
        t = s;
        Route r = cache;
        r.flags |= bad[i];
        check_path(&r, &t);
        assert(eligibility_result(&t));
    }
    t = direct;
    strlcpy(scoped.gateway, "203.0.113.2", sizeof(scoped.gateway));
    check_path(&scoped, &t);
    assert(!eligibility_result(&t) && !same_topology(&s.topology, &t.topology));
    check_path(&cache, &t);
    assert(eligibility_result(&t));
    t = direct;
    scoped.flags &= ~RTF_IFSCOPE;
    check_path(&scoped, &t);
    assert(eligibility_result(&t));

    scoped.flags = RTF_UP | RTF_IFSCOPE | RTF_CLONING;
    scoped.gateway[0] = 0;
    cache.flags = (cache.flags & ~RTF_GATEWAY) | RTF_LLINFO;
    cache.gateway[0] = 0;
    t = direct;
    check_path(&scoped, &t);
    assert(eligibility_result(&t));
    find_link(&direct.topology, 4)->bridge = true;
    check_path(&cache, &direct);
    assert(eligibility_result(&direct));
    check_path(&scoped, &direct);
    assert(!eligibility_result(&direct));

    s = clean();
    auxiliary(&s, "192.0.2.7");
    assert(s.issues & OTHER_PATH);
    s = clean();
    for (int i = 0; i < MAX_LINKS; ++i) sample_link(&s, 10 + i);
    assert(eligibility_result(&s) & UNKNOWN_NETWORK);
}

static void local_v6(void) {
    Eligibility s = clean();
    s.loop = 1;
    struct sockaddr_in6 ip = {.sin6_family=AF_INET6}, mask = {.sin6_family=AF_INET6};
    memset(&mask.sin6_addr, 255, 8);
    assert(inet_pton(AF_INET6, "fe80::1", &ip.sin6_addr) == 1);
    check_address(&s, 4, IFF_UP|IFF_RUNNING|IFF_POINTOPOINT, (struct sockaddr *)&ip, NULL);
    Route scoped = {.family=6, .index=4, .target="::", .gateway="fe80::2", .gatewayScope=4,
                    .flags=RTF_UP|RTF_GATEWAY|RTF_IFSCOPE};
    Eligibility t = s;
    check_path(&scoped, &s);
    assert(!eligibility_result(&s));
    scoped.gatewayScope = 3;
    check_path(&scoped, &t);
    assert(eligibility_result(&t) & IPV6_PATH);
    scoped.gatewayScope = 4;
    scoped.flags &= ~RTF_IFSCOPE;
    t = s;
    check_path(&scoped, &t);
    assert(eligibility_result(&t) & IPV6_PATH);

    ip.sin6_addr = (struct in6_addr){0};
    ip.sin6_addr.s6_addr[0] = 0xfd;
    ip.sin6_addr.s6_addr[15] = 1;
    check_address(&s, 5, IFF_UP|IFF_RUNNING, (struct sockaddr *)&ip, (struct sockaddr *)&mask);
    assert(eligibility_result(&s) & IPV6_PATH);
    Route self = {.family=6, .index=1, .prefix=128, .flags=RTF_UP|RTF_HOST|RTF_LOCAL};
    assert(inet_ntop(AF_INET6, &ip.sin6_addr, self.target, sizeof(self.target)));
    check_path(&self, &s);
    Route local = {.family=6, .index=5, .prefix=64, .flags=RTF_UP};
    ip.sin6_addr.s6_addr[15] = 0;
    assert(inet_ntop(AF_INET6, &ip.sin6_addr, local.target, sizeof(local.target)));
    check_path(&local, &s);
    assert(!eligibility_result(&s));
    local.index = 4;
    t = s;
    check_path(&local, &t);
    assert(eligibility_result(&t) & IPV6_PATH);
    self.index = 5;
    self.flags = RTF_UP|RTF_HOST|RTF_LLINFO|RTF_IFSCOPE|RTF_WASCLONED;
    check_path(&self, &s);
    assert(!eligibility_result(&s));
    self.flags |= RTF_GATEWAY;
    check_path(&self, &s);
    assert(eligibility_result(&s) & IPV6_PATH);
}

int main(void) {
    multiple_links();
    local_v6();
    Eligibility s = clean();
    assert(!eligibility_result(&s));
    Route other[] = {
        {.family=4, .index=4, .target="0.0.0.0", .prefix=1, .flags=RTF_UP},
        {.family=4, .index=3, .target="128.0.0.0", .prefix=1, .flags=RTF_UP},
        {.family=4, .index=4, .target="0.0.0.0", .flags=RTF_UP|RTF_IFSCOPE},
        {.family=4, .index=3, .target="203.0.113.10", .prefix=32, .flags=RTF_UP|RTF_GATEWAY|RTF_WASCLONED},
        {.family=4, .index=4, .target="198.18.0.0", .prefix=30, .flags=RTF_UP},
        {.family=4, .index=3, .target="192.0.2.1", .prefix=32, .flags=RTF_UP|RTF_REJECT},
        {.family=6, .index=3, .target="::", .flags=RTF_UP},
        {.family=6, .index=4, .target="::", .flags=RTF_UP|RTF_IFSCOPE},
        {.family=6, .index=3, .target="2001:db8::", .prefix=64, .flags=RTF_UP},
        {.family=4, .index=3, .target="0.0.0.0", .prefix=-1}
    };
    for (unsigned i = 0; i < sizeof(other)/sizeof(*other); ++i) {
        s = clean();
        check_path(&other[i], &s);
        assert(eligibility_result(&s));
    }
    s = clean();
    check_path(&s.original, &s);
    assert(eligibility_result(&s) & UNSAFE_EXIT);
    s = clean();
    s.evidence[0].connected = false;
    assert(eligibility_result(&s) & UNSAFE_EXIT);
    s = clean();
    struct sockaddr_in6 ip = {.sin6_family=AF_INET6};
    assert(inet_pton(AF_INET6,"fe80::1",&ip.sin6_addr)==1);
    check_address(&s, 4, IFF_UP, (struct sockaddr *)&ip, NULL);
    assert(!eligibility_result(&s));
    assert(inet_pton(AF_INET6,"2001:db8::1",&ip.sin6_addr)==1);
    check_address(&s, 4, IFF_UP, (struct sockaddr *)&ip, NULL);
    assert(eligibility_result(&s) & IPV6_PATH);
    puts("PASS primary and scoped IPv4 paths, bridge caches, local IPv6 and missing evidence");
}
