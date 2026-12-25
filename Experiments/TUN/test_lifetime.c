#include "lifetime.h"
#include <assert.h>
#include <stdio.h>

int main(void) {
    assert(remaining_ms(LEASE_NS, 0) == 2000);
    assert(remaining_ms(LEASE_NS, LEASE_NS - 1) == 1);
    assert(!remaining_ms(LEASE_NS, LEASE_NS));
    assert(!remaining_ms(LEASE_NS, LEASE_NS + 1));
    int app[2];
    assert(!pipe(app));
    assert(write(app[1], "PPHX", 4) == 4);
    assert(watch_lease(app[0], -1) == CRASH);
    assert(watch_lease(app[0], -1) == LOST);
    assert(watch_lease(app[0], -1) == EXPIRED);
    close(app[1]);
    assert(watch_lease(app[0], -1) == LOST);
    close(app[0]);
    puts("PASS monotonic deadline, expiry, closed channel and invalid renewal");
}
