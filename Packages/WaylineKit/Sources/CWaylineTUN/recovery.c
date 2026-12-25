#include "split.h"
#include <fcntl.h>
#include <net/if.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static bool valid(const LabRecord *record) {
    char canonical[IFNAMSIZ] = {0};
    unsigned int unit;
    if (!record->index || record->index > UINT16_MAX || (record->version < 1 || record->version > SPLIT_VERSION) ||
        record->revoked > 1 || uuid_is_null(record->session) ||
        !memchr(record->name, 0, sizeof(record->name)) ||
        sscanf(record->name, "utun%5u", &unit) != 1) return false;
    snprintf(canonical, sizeof(canonical), "utun%u", unit);
    return !memcmp(record->name, canonical, sizeof(canonical));
}

bool lab_read(int fd, LabRecord *record) {
    struct stat info;
    return fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_nlink == 1 &&
           (info.st_mode & 07777) == 0600 && info.st_size == sizeof(*record) &&
           pread(fd, record, sizeof(*record), 0) == sizeof(*record) && valid(record);
}

bool lab_active(int lease, const uuid_t expected) {
    LabRecord record;
    return lab_read(lease, &record) && !record.revoked && !uuid_compare(record.session, expected);
}

int lab_begin(int directory, const uuid_t session, uint32_t index, const char *name) {
    return lab_begin_batch(directory, session, index, name, NULL);
}

static int publish(int directory, const uuid_t session, uint32_t index, const char *name,
                   uint8_t version, const char *attribute, const void *intent, size_t size) {
    LabRecord record = {.version = version, .index = index};
    uuid_copy(record.session, session);
    if (strlcpy(record.name, name, sizeof(record.name)) >= sizeof(record.name) || !valid(&record))
        return -1;
    // Caller holds the same exclusive directory lock as recover. Fail closed on
    // partial publication. No route change or handoff before successful return.
    struct stat info;
    if (fstat(directory, &info) || !S_ISDIR(info.st_mode) || info.st_uid != geteuid() ||
        (info.st_mode & 07777) != 0700 || flock(directory, LOCK_EX | LOCK_NB)) return -1;
    int writer = openat(directory, LAB_RECORD, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (writer < 0) return -1;
    bool saved = (!intent || !fsetxattr(writer, attribute, intent, size, 0, XATTR_CREATE)) &&
                 write(writer, &record, sizeof(record)) == sizeof(record) && fsync(writer) == 0;
    if (close(writer) || !saved) {
        unlinkat(directory, LAB_RECORD, 0);
        return -1;
    }
    int lease = openat(directory, LAB_RECORD, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_SHLOCK);
    if (lease >= 0 && !lab_active(lease, session)) {
        close(lease);
        return -1;
    }
    return lease;
}

int lab_begin_batch(int directory, const uuid_t session, uint32_t index, const char *name,
                    const Batch *batch) {
#ifdef TUN_UNADDRESSED
    if (batch) return -1;
    return publish(directory, session, index, name, 1, NULL, NULL, 0);
#else
    return publish(directory, session, index, name, batch ? 3 : 2, BATCH_ATTRIBUTE, batch, sizeof(*batch));
#endif
}

int lab_begin_split(int directory, const uuid_t session, uint32_t index, const char *name,
                    const Split *split, bool scoped) {
    if (!split || !valid_split(split, session, index)) return -1;
    return publish(directory, session, index, name, scoped ? 5 : SPLIT_VERSION,
                   scoped ? SCOPED_ATTRIBUTE : SPLIT_ATTRIBUTE, split, sizeof(*split));
}
