// Short monotonic lease for the isolated Helper experiment only.
#pragma once
#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <time.h>
#include <unistd.h>

#define LEASE_NS 2000000000ULL

static inline int remaining_ms(uint64_t until, uint64_t now) {
    if (now >= until) return 0;
    return (int)((until - now + 999999) / 1000000);
}

enum Lifetime { LOST, EXPIRED, CRASH, STOPPED };

static inline enum Lifetime watch_lease(int app, int core) {
    struct pollfd peers[] = {{app, POLLIN, 0}, {core, POLLIN, 0}};
    uint64_t until = clock_gettime_nsec_np(CLOCK_MONOTONIC) + LEASE_NS;
    for (;;) {
        int ms = remaining_ms(until, clock_gettime_nsec_np(CLOCK_MONOTONIC));
        if (!ms) return EXPIRED;
        int result = poll(peers, 2, ms);
        if (result == -1 && errno == EINTR) continue;
        if (result < 0) return LOST;
        if (!result) continue;
        char byte;
        if (peers[1].revents)
            return read(core, &byte, 1) == 1 && byte == 'R' ? STOPPED : LOST;
        if (read(app, &byte, 1) != 1) return LOST;
        uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        if (now >= until) return EXPIRED; // a late renewal cannot revive the session
        if (byte == 'H') return CRASH;
        if (byte != 'P') return LOST;
        until = now + LEASE_NS;
    }
}
