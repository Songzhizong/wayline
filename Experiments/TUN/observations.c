// Linked only into the unprivileged test executable. No host network dependence.
#include "CRoutes.h"
#include "recovery.h"
#include <errno.h>
#include <ifaddrs.h>
#include <stddef.h>

int getifaddrs(struct ifaddrs **list) { *list = NULL; return 0; }
void freeifaddrs(struct ifaddrs *list) { (void)list; }
#include <net/if.h>
#include <unistd.h>

struct if_nameindex *if_nameindex(void) {
    static struct if_nameindex list[] = {{1, "lo0"}, {0, NULL}};
    if (!access("reuse", F_OK)) list[0].if_name = "utun65535";
    return list;
}

void if_freenameindex(struct if_nameindex *list) { (void)list; }

#ifndef BATCH_FIXTURE
int routes(int version, Receiver receive, void *context) {
    if (version == 6 && !access("unreadable", F_OK)) return EIO;
    Route route = {.family = version, .index = 1};
    receive(&route, context);
    if (version == 4 && !access("host", F_OK)) {
        Route host = {.family = 4, .index = 2, .target = LAB_TARGET, .prefix = 32};
        receive(&host, context);
    }
    if (version == 4 && !access("prefix", F_OK)) {
        Route prefix = {.family = 4, .index = 1, .target = "198.18.0.0", .prefix = 30};
        receive(&prefix, context);
    }
    if (version == 6 && !access("attached", F_OK)) {
        route.index = 65535;
        receive(&route, context);
    }
    return 0;
}
#endif

#ifdef BATCH_FIXTURE
int lookupScopedIPv4(const char *address, unsigned index, Route *result) {
    (void)address;
    (void)index;
    (void)result;
    return ESRCH;
}
#endif
