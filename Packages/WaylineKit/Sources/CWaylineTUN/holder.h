// Only the signed single-target Helper may escalate. Keep the original lease
// layout readable by the core and by cooperative recovery tools.
#pragma once
#include "recovery.h"
#include <bsm/libbsm.h>
#include <libproc.h>
#include <sys/stat.h>
#include <unistd.h>
#include <stdlib.h>
#include <sys/xattr.h>

#define HOLDER_ATTRIBUTE "local.wayline.tun.holder.v1"
typedef struct {
    uuid_t session;
    audit_token_t token;
} Holder;

static bool remember_holder(int lease, const uuid_t session, audit_token_t token) {
    Holder holder = {.token = token};
    uuid_copy(holder.session, session);
    return !fsetxattr(lease, HOLDER_ATTRIBUTE, &holder, sizeof(holder), 0, XATTR_CREATE) &&
           !fsync(lease);
}

// Require the actual root-owned lease vnode in the authenticated receiver.
// A stale journal, reused PID, or signature alone cannot authorize a signal.
static bool holds_lease(pid_t pid, const struct stat *lease) {
    int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
    if (bytes <= 0 || bytes > (16 << 20)) return false;
    struct proc_fdinfo *list = malloc(bytes);
    if (!list) return false;
    int n = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, list, bytes);
    if (n > bytes) n = 0;
    bool found = false;
    for (int i = 0; i < n / (int)sizeof(*list); ++i) {
        if (list[i].proc_fdtype != PROX_FDTYPE_VNODE) continue;
        struct vnode_fdinfo file;
        if (proc_pidfdinfo(pid, list[i].proc_fd, PROC_PIDFDVNODEINFO, &file, sizeof(file)) == sizeof(file) &&
            file.pvi.vi_stat.vst_dev == (uint32_t)lease->st_dev &&
            file.pvi.vi_stat.vst_ino == lease->st_ino) {
            found = true;
            break;
        }
    }
    free(list);
    return found;
}

static bool read_holder(int fd, const uuid_t session, Holder *holder) {
    return fgetxattr(fd, HOLDER_ATTRIBUTE, holder, sizeof(*holder), 0, 0) == sizeof(*holder) &&
           !uuid_compare(holder->session, session);
}
