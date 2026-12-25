#include "target.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    Route host = {.family = 4, .target = LAB_IP, .prefix = 32, .index = 7};
    Route subnet = {.family = 4, .target = "198.18.0.0", .prefix = 30, .index = 7};
    Route cover = {.family = 4, .target = "198.18.0.0", .prefix = 15, .index = 2};
    Route adjacent = {.family = 4, .target = "198.18.0.4", .prefix = 30, .index = 2};
    Route target = {.family = 4, .target = LAB_TARGET, .prefix = 32, .index = 7};
    Attached baseline = {0};
    classify(&cover, &baseline);
    classify(&adjacent, &baseline);
    assert(baseline.other == 1 && overlaps_lab(&cover) && !overlaps_lab(&adjacent));

    Attached session = {.index = 7};
    classify(&host, &session);
    classify(&subnet, &session);
    assert(session.hosts == 1 && session.networks == 1 && !session.other);
    host.index = 2;
    classify(&host, &session);
    classify(&target, &session);
    assert(session.other == 2);
    target.flags = RTF_UP | RTF_HOST | RTF_STATIC;
    TargetRoutes empty = {0}, active = {.index = 7};
    inspect_target(&target, &empty);
    assert(empty.conflicts == 1);
    inspect_target(&target, &active);
    assert(active.matches == 1 && !active.conflicts);
    target.index = 9;
    inspect_target(&target, &active);
    target.index = 7;
    target.flags |= RTF_BLACKHOLE;
    inspect_target(&target, &active);
    inspect_target(&adjacent, &active);
    assert(active.conflicts == 2 && active.matches == 1);
    puts("PASS target host, pre-existing route, wrong interface and blackhole rejection");
    puts("PASS address overlap, attached routes, foreign interface and unexpected target");
}
