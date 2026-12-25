#pragma once
#include "address.h"
#include "recovery.h"
#include <errno.h>
#include <fcntl.h>
#include <net/route.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/xattr.h>
#include <unistd.h>

#define BATCH_ATTRIBUTE "local.wayline.tun.hosts.v1"
static const char *const targets[] = {LAB_TARGET, "198.51.100.12"};
enum { TARGET_COUNT = sizeof(targets) / sizeof(targets[0]) };

// Attribute version fixes the entire ordered set. Save intent before the
// first ADD. Never infer absence from a missing acknowledgement.
typedef struct Batch {
    uuid_t session;
    Route original, additions[TARGET_COUNT];
} Batch;

static bool same_route(const Route *a, const Route *b) {
    return a->family == b->family && a->prefix == b->prefix && a->index == b->index &&
           a->flags == b->flags && a->scope == b->scope && a->gatewayScope == b->gatewayScope &&
           !strncmp(a->target, b->target, sizeof(a->target)) &&
           !strncmp(a->gateway, b->gateway, sizeof(a->gateway));
}

static bool baseline(const Route *r) {
    return r->family == 4 && r->prefix == 0 && r->index > 0 &&
           !strncmp(r->target, "0.0.0.0", sizeof(r->target)) &&
           r->gateway[0] && memchr(r->gateway, 0, sizeof(r->gateway)) &&
           (r->flags & (RTF_UP | RTF_GATEWAY)) == (RTF_UP | RTF_GATEWAY) &&
           !(r->flags & (RTF_REJECT | RTF_BLACKHOLE | RTF_IFSCOPE | RTF_HOST));
}

static Route planned(unsigned slot, unsigned index) {
    Route r = {.family = 4, .prefix = 32, .index = (int)index, .flags = RTF_HOST | RTF_UP | RTF_STATIC};
    strlcpy(r.target, targets[slot], sizeof(r.target));
    return r;
}

typedef struct {
    unsigned index, installed, defaults, matches[TARGET_COUNT];
    const Route *original;
    bool conflict;
} BatchCheck;

static void observe_batch(Route *r, void *context) {
    BatchCheck *c = context;
    if (r->family != 4) return;
    if (r->prefix == 0 && !(r->flags & RTF_IFSCOPE)) {
        ++c->defaults;
        if (!same_route(r, c->original)) c->conflict = true;
    }
    for (unsigned i = 0; i < TARGET_COUNT; ++i) {
        if (strncmp(r->target, targets[i], sizeof(r->target))) continue;
        Route wanted = planned(i, c->index);
        if (i >= c->installed || !same_route(r, &wanted)) c->conflict = true;
        ++c->matches[i];
        return;
    }
    Attached attached = {.index = c->index};
    classify(r, &attached);
    if (attached.other) c->conflict = true;
}

// Validate the whole set, including slots not yet written. Check effective
// selection independently of row membership (e.g. a covering third-party route).
static bool table_matches(const Batch *batch, unsigned index, unsigned installed) {
    BatchCheck check = {.index = index, .installed = installed, .original = &batch->original};
    if (!index || index == (unsigned)batch->original.index || !baseline(&batch->original) ||
        routes(4, observe_batch, &check) || check.conflict || check.defaults != 1) return false;
    for (unsigned i = 0; i < TARGET_COUNT; ++i)
        if (check.matches[i] != (unsigned)(i < installed)) return false;
    return true;
}

// Darwin RTM_GET adds the acknowledgement bit to the stored route flags.
static bool lookup_host(unsigned slot, Route *row) {
    if (lookupNumeric(4, targets[slot], row)) return false;
    row->flags &= ~RTF_DONE;
    return true;
}

// A scoped clone may appear after bound exit probes. Recheck the effective
// unscoped paths of BOTH hosts without taking ownership of any cache row.
static inline bool active_paths(unsigned index) {
    for (unsigned i = 0; i < TARGET_COUNT; ++i) {
        Route selected = {0}, expected = planned(i, index);
        if (!lookup_host(i, &selected) || !same_route(&selected, &expected)) return false;
    }
    return true;
}

static inline bool batch_matches(const Batch *batch, unsigned index, unsigned installed) {
    if (!table_matches(batch, index, installed)) return false;
    for (unsigned i = 0; i < TARGET_COUNT; ++i) {
        Route selected = {0}, wanted = i < installed ? planned(i, index) : batch->original;
        if (!lookup_host(i, &selected) || !same_route(&selected, &wanted)) return false;
    }
    return table_matches(batch, index, installed);
}

static inline bool read_batch(int fd, const uuid_t session, unsigned index, Batch *batch) {
    if (fgetxattr(fd, BATCH_ATTRIBUTE, batch, sizeof(*batch), 0, 0) != sizeof(*batch) ||
        uuid_compare(batch->session, session) || !baseline(&batch->original)) return false;
    for (unsigned i = 0; i < TARGET_COUNT; ++i) {
        Route row = planned(i, index);
        if (!same_route(&batch->additions[i], &row)) return false;
    }
    return true;
}

static inline bool prepare_batch(Batch *batch, const uuid_t session, unsigned index) {
    uuid_copy(batch->session, session);
    if (!lookup_host(0, &batch->original) || !batch_matches(batch, index, 0)) return false;
    for (unsigned i = 0; i < TARGET_COUNT; ++i) batch->additions[i] = planned(i, index);
    return true;
}

// Route rows are visible one at a time. Keep the common interface down
// through the last readback. Never raise it as part of failure cleanup.
typedef enum { LOWER, REQUIRE_DOWN, RAISE } BatchLink;
typedef bool (*BatchLinkAction)(const char *, unsigned, BatchLink);

// The creator still pins the device, so its continued existence alone
// cannot establish that the receiver survived the two route commands.
static bool batch_leased(int journal, const uuid_t session) {
    return lab_active(journal, session) && flock(journal, LOCK_EX | LOCK_NB) < 0 && errno == EWOULDBLOCK;
}

// The directory remains locked throughout. Only issue rows rebuilt from the
// fixed allowlist. A failed writer may have changed the table before failing.
static inline bool install_batch(int fd, const uuid_t session, unsigned index, const char *name,
                                 const Batch *intent, BatchLinkAction link,
                                 int (*add)(const Route *, const char *)) {
    Batch saved;
    if (!read_batch(fd, session, index, &saved) || !same_route(&saved.original, &intent->original) ||
        !link(name, index, LOWER))
        return false;
    for (unsigned i = 0; i < TARGET_COUNT; ++i) {
        Route row = planned(i, index);
        if (!batch_leased(fd, session) || !batch_matches(intent, index, i) ||
            !link(name, index, REQUIRE_DOWN) || add(&row, name) ||
            !link(name, index, REQUIRE_DOWN) || !batch_matches(intent, index, i + 1)) return false;
    }
    return batch_leased(fd, session) && read_batch(fd, session, index, &saved) &&
           same_route(&saved.original, &intent->original) && link(name, index, RAISE) &&
           batch_matches(intent, index, TARGET_COUNT) && batch_leased(fd, session);
}
