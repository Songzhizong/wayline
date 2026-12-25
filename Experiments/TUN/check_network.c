// Read-only inspection. Print categories only, never route or interface data.
#include "../../Packages/WaylineKit/Sources/CWaylineTUN/eligibility.h"
#include <stdio.h>
int main(void) {
    if (!getuid() || getuid() != geteuid()) return 77;
    Eligibility state;
    unsigned issues = inspect_network(&state);
    if (issues & UNKNOWN_NETWORK) puts("incomplete network evidence");
    if (issues & UNSAFE_EXIT) puts("unstable or unsupported IPv4 exit");
    if (issues & OTHER_PATH) puts("unverified IPv4 path");
    if (issues & IPV6_PATH) puts("routable or unverified IPv6 path");
    if (issues & ADDRESS_IN_USE) puts("address conflict");
    if (issues & TUNNEL_PATH) puts("point-to-point IPv4 path");
    if (!issues) puts("one unscoped IPv4 exit, no general IPv6 route");
    return issues ? 1 : 0;
}
