#pragma once
#include <stdbool.h>
#include <stdint.h>

// Both the core and the app must remain live. Experimental sessions have
// a hard ceiling even when the core continues to confirm the data path.
typedef struct {
    uint64_t controller, core;
    bool daily;
} TUNLifetime;

static inline TUNLifetime lifetime_begin(uint64_t now, bool daily) {
    return (TUNLifetime){now + 30000000000ULL, now + 3000000000ULL, daily};
}

static inline uint64_t lifetime_until(TUNLifetime t) {
    return t.controller < t.core ? t.controller : t.core;
}

static inline bool lifetime_beat(TUNLifetime *t, uint64_t now, bool controller) {
    if (now >= lifetime_until(*t)) return false;
    if (!controller) t->core = now + 3000000000ULL;
    else if (t->daily) t->controller = now + 12000000000ULL;
    else return false;
    return true;
}
