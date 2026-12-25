// No privileges, signals, or network. Exercise the same holder proof as the Helper.
#include "../../Packages/WaylineKit/Sources/CWaylineTUN/holder.h"
#include <assert.h>
#include <fcntl.h>

int main(void) {
    assert(getuid() != 0);
    char path[] = "lease.XXXXXX";
    int fd = mkstemp(path);
    struct stat inode;
    uuid_t current, stale;
    uuid_generate(current);
    uuid_generate(stale);
    Holder holder;
    audit_token_t token = {0}; // Opaque fixture only, never used for signalling.
    assert(fd >= 0 && !fstat(fd, &inode));
    assert(!read_holder(fd, current, &holder));
    assert(remember_holder(fd, current, token));
    assert(!remember_holder(fd, stale, token));
    assert(!read_holder(fd, stale, &holder));
    assert(read_holder(fd, current, &holder));
    assert(holds_lease(getpid(), &inode));
    assert(!unlink(path));
    int replacement = open(path, O_RDWR | O_CREAT | O_EXCL, 0600);
    assert(replacement >= 0 && !unlink(path));
    assert(!read_holder(replacement, current, &holder));
    assert(!fsetxattr(replacement, HOLDER_ATTRIBUTE, &holder, sizeof(holder)-1, 0, XATTR_CREATE));
    assert(!read_holder(replacement, current, &holder));
    assert(!close(fd));
    assert(!holds_lease(getpid(), &inode));
    return close(replacement);
}
