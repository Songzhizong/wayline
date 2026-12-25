#if defined(TUN_HOLDER_RECOVERY) || defined(BATCH_FIXTURE)
#include "split.h"
#endif
enum { CLEAN, INVALID, CONFLICT, PENDING = LAB_PENDING };

typedef struct { uint32_t index; bool residual, addressed; } Observation;

static void inspect(Route *route, void *context) {
    Observation *state = context;
    if ((state->addressed && overlaps_lab(route)) || (uint32_t)route->index == state->index ||
        (route->family == 4 && !strcmp(route->target, LAB_TARGET) &&
         (route->prefix == 32 || route->prefix < 0)))
        state->residual = true;
}

static int detached(const LabRecord *record) {
    struct if_nameindex *interfaces = if_nameindex();
    if (!interfaces) return -1;
    Observation state = {.index = record->index, .addressed = record->version >= 2};
    for (struct if_nameindex *it = interfaces; it->if_index; ++it) {
        if (it->if_index == record->index || !strcmp(it->if_name, record->name))
            state.residual = true;
    }
    if_freenameindex(interfaces);
    if (routes(4, inspect, &state) || routes(6, inspect, &state)) return -1;
    if (state.addressed) {
        int present = address_present();
        if (present < 0) return -1;
        if (present) state.residual = true;
    }
    return !state.residual;
}

static int recover(int directory, int fd, const uuid_t expected, bool check, const char *core) {
    struct stat info;
    LabRecord record;
    if (fstat(fd, &info) || info.st_uid != OWNER || !lab_read(fd, &record)) return INVALID;
    if (uuid_compare(expected, record.session)) return CONFLICT;
#ifndef TUN_HOLDER_RECOVERY
#ifndef BATCH_FIXTURE
    if (record.version >= 3) return INVALID;
#endif
#endif
    if (check) return PENDING;

    uint8_t stop = 1;
    if (!record.revoked && (pwrite(fd, &stop, 1, 0) != 1 || fsync(fd))) return INVALID;
    // Only the session's holders release their copies. Never delete a route
    // matching just a destination or interface, even after the timeout.
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + WAIT_MS * 1000000ULL;
#ifdef TUN_HOLDER_RECOVERY
    // A stopped task cannot react to the revoked byte or socket EOF.
    uint64_t grace = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 2000000000ULL;
    bool escalated = false;
#else
    (void)core;
#endif
    bool exclusive = false;
    do {
        if (!exclusive) {
            exclusive = flock(fd, LOCK_EX | LOCK_NB) == 0;
            if (!exclusive && errno != EWOULDBLOCK) return INVALID;
#ifdef TUN_HOLDER_RECOVERY
            if (!exclusive && !escalated && clock_gettime_nsec_np(CLOCK_MONOTONIC) >= grace) {
                escalated = true;
                stop_holder(fd, expected, core);
            }
#endif
        }
        if (exclusive) {
            int clean = detached(&record);
            if (clean < 0) return record.version >= 3 ? PENDING : INVALID;
#if defined(TUN_HOLDER_RECOVERY) || defined(BATCH_FIXTURE)
            if (clean && (record.version == 4 || record.version == 5 || record.version == SPLIT_VERSION)) {
                Split split;
                if (!read_split(fd, expected, record.index, &split, record.version)) return INVALID;
                clean = split_matches(&split, 0, 0, NULL);
            }
            if (clean && record.version == 3) {
                Batch batch;
                if (!read_batch(fd, expected, record.index, &batch)) return INVALID;
                clean = batch_matches(&batch, record.index, 0);
            }
#endif
            if (clean) {
                struct stat current;
                if (fstatat(directory, LAB_RECORD, &current, AT_SYMLINK_NOFOLLOW) ||
                    current.st_dev != info.st_dev || current.st_ino != info.st_ino ||
                    current.st_nlink != 1) return CONFLICT;
                return unlinkat(directory, LAB_RECORD, 0) ? INVALID : CLEAN;
            }
        }
        usleep(50000);
    } while (clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline);
    return PENDING;
}

static int recover_in(const char *path, const uuid_t session, bool check, const char *core) {
    int directory = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (directory < 0) return errno == ENOENT ? CLEAN : INVALID;
    struct stat info;
    if (fstat(directory, &info) || info.st_uid != OWNER || (info.st_mode & 07777) != 0700 ||
        flock(directory, LOCK_EX | LOCK_NB)) {
        close(directory);
        return INVALID;
    }
    int fd = openat(directory, LAB_RECORD, (check ? O_RDONLY : O_RDWR) |
                    O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    int result = fd < 0 ? (errno == ENOENT ? CLEAN : INVALID) : recover(directory, fd, session, check, core);
    if (fd >= 0) close(fd);
    close(directory);
    return result;
}


static int recover_session(const uuid_t session, bool check, const char *core) {
    return recover_in(DIRECTORY, session, check, core);
}

int lab_recover(const uuid_t session, bool check) {
    return recover_session(session, check, NULL);
}
