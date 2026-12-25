#ifndef TUN_LAB_RECOVERY_H
#define TUN_LAB_RECOVERY_H
#include <stdbool.h>
#include <stdint.h>
#include <uuid/uuid.h>

#define LAB_IP "198.18.0.1"
#define LAB_MTU 1500
#define LAB_TARGET "192.0.2.12"
#define LAB_PENDING 3
#define LAB_RECORD "session"
#ifndef LAB_DIRECTORY
#define LAB_DIRECTORY "/private/var/run/local.wayline.tun"
#endif

// Native, same-boot journal. The first byte alone changes during revocation.
// Creator holds the directory lock until publication. Never replace a live inode.
typedef struct {
    uint8_t revoked;
    uint8_t version;
    uuid_t session;
    uint32_t index;
    char name[16];
} LabRecord;

// Each owner must hold a shared lock on this read-only file description
// BEFORE receiving a tunnel fd, and close the tunnel BEFORE releasing it.
int lab_recover(const uuid_t session, bool check);
bool lab_read(int fd, LabRecord *record);
bool lab_active(int lease, const uuid_t expected);
struct Split;
int lab_begin_split(int directory, const uuid_t session, uint32_t index, const char *name,
                    const struct Split *split, bool scoped);
struct Batch;
int lab_begin_batch(int directory, const uuid_t session, uint32_t index, const char *name,
                    const struct Batch *batch);
int lab_begin(int directory, const uuid_t session, uint32_t index, const char *name);
#endif
