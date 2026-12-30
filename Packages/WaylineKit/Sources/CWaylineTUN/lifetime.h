#pragma once
#include <stdbool.h>
#include <stdint.h>

// Experimental grants expire after 30 seconds even with regular heartbeats.
typedef struct {
    uint64_t deadline, core;
} TUNLifetime;

static inline TUNLifetime lifetime_begin(uint64_t now) {
    return (TUNLifetime){now + 30000000000ULL, now + 3000000000ULL};
}

static inline uint64_t lifetime_until(TUNLifetime t) {
    return t.deadline < t.core ? t.deadline : t.core;
}

static inline bool lifetime_beat(TUNLifetime *t, uint64_t now) {
    if (now >= lifetime_until(*t)) return false;
    t->core = now + 3000000000ULL;
    return true;
}
