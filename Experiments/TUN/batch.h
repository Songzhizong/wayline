// Offline only. This translation unit is linked to a synthetic RIB and
// add-only writer. No system route command or routing socket is available.
#pragma once
#if !defined(BATCH_FIXTURE) || !defined(LAB_FIXTURE)
#error "The multi-host experiment requires synthetic network observations."
#endif
#include "../../Packages/WaylineKit/Sources/CWaylineTUN/batch.h"

enum { ACTIVE = 4, ROLLED_BACK };

// An ordinary write failure owns its rollback. A dead creator cannot run
// this path, so the independent reader must handle every prefix of the set.
static int commit_batch(int dir, const uuid_t session, unsigned index, const char *name,
                        int *lease, BatchLinkAction link, int (*add)(const Route *, const char *), void (*release)(void)) {
    Batch batch = {0};
    *lease = -1;
    if (!prepare_batch(&batch, session, index)) return INVALID;
    *lease = lab_begin_batch(dir, session, index, name, &batch);
    if (*lease < 0) return INVALID;
    int journal = openat(dir, LAB_RECORD, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    bool active = journal >= 0 && install_batch(journal, session, index, name, &batch, link, add);
    if (journal >= 0) close(journal);
    if (active) return ACTIVE;
    release();
    close(*lease);
    *lease = -1;
    if (flock(dir, LOCK_UN)) return INVALID;
    int result = lab_recover(session, false);
    return result == CLEAN ? ROLLED_BACK : result;
}
