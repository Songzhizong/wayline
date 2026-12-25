// Process-shared synthetic network, private on-disk lease. No system routes.
#define LAB_FIXTURE
#define LAB_EMBED
#include "recover.c"
#include "batch.h"
#include <assert.h>
#include <sys/mman.h>
#include <sys/wait.h>

enum { INDEX = 65535 };
enum Fault { NONE, BEFORE, FAILED_ACK, CRASH_BEFORE, CRASH_AFTER, BAD_READ, REDIRECT, REPLACE, RACE, LOWER_FAILED, EARLY_UP, RAISE_FAILED, DRIFT_ON_UP, LOST_RECEIVER };
typedef struct {
    Route original, tunnel[TARGET_COUNT], foreign;
    unsigned attempts, at, opened;
    bool down;
    enum Fault fault;
    bool unreadable, change_during_lookup, delay_detach;
} Network;
static Network *net;
static uuid_t session;
static int *receiver;

// Only these two functions supply observations to the transaction.
int routes(int version, Receiver receive, void *context) {
    if (net->unreadable) return EIO;
    if (version != 4) return 0;
    receive(&net->original, context);
    for (unsigned i = 0; i < TARGET_COUNT; i++)
        if (net->tunnel[i].family) receive(&net->tunnel[i], context);
    if (net->foreign.family) receive(&net->foreign, context);
    return 0;
}

int lookupNumeric(int version, const char *address, Route *result) {
    assert(version == 4);
    if (net->unreadable) return EIO;
    *result = net->original;
    for (unsigned i = 0; i < TARGET_COUNT; ++i) {
        if (strcmp(address, targets[i])) continue;
        if (net->tunnel[i].family && !(net->fault == REDIRECT && net->attempts == net->at))
            *result = net->tunnel[i];
        if (net->foreign.family && !strcmp(net->foreign.target, address)) *result = net->foreign;
        if (net->change_during_lookup && i == TARGET_COUNT - 1) {
            net->change_during_lookup = false;
            net->foreign = planned(0, 9);
        }
        result->flags |= RTF_DONE;
        return 0;
    }
    return EINVAL;
}

static bool change_link(const char *name, unsigned index, BatchLink action) {
    assert(!strcmp(name, "utun65535") && index == INDEX);
    if (action == LOWER) {
        assert(!net->attempts && !net->down);
        if (net->fault == LOWER_FAILED) return false;
        net->down = true;
        return true;
    }
    if (action == REQUIRE_DOWN) return net->down;
    assert(action == RAISE && net->down && net->attempts == TARGET_COUNT && !net->opened);
    for (unsigned i = 0; i < TARGET_COUNT; i++) {
        Route expected = planned(i, INDEX);
        assert(same_route(&net->tunnel[i], &expected));
    }
    if (net->fault == RAISE_FAILED) return false;
    net->opened++;
    net->down = false;
    if (net->fault == DRIFT_ON_UP) net->tunnel[0].flags |= RTF_BLACKHOLE;
    return true;
}

static int add_only(const Route *row, const char *name) {
    assert(!strcmp(name, "utun65535"));
    assert(net->down && !net->opened);
    // An independent opener must see the complete set before even slot 0.
    int fd = open("state/session", O_RDONLY | O_NOFOLLOW);
    Batch intent;
    assert(fd >= 0 && lab_active(fd, session) && read_batch(fd, session, INDEX, &intent));
    assert(same_route(&intent.original, &net->original));
    close(fd);
    unsigned i = net->attempts++;
    assert(i < TARGET_COUNT && !net->tunnel[i].family);
    Route expected = planned(i, INDEX);
    assert(same_route(row, &expected));
    enum Fault fault = net->attempts == net->at ? net->fault : NONE;
    if (fault == CRASH_BEFORE) _exit(71);
    if (fault == BEFORE) return EIO;
    if (fault == RACE) net->foreign = planned(i, 9);
    if (net->foreign.family && !strcmp(net->foreign.target, row->target)) return EEXIST;
    net->tunnel[i] = *row;
    if (fault == LOST_RECEIVER) assert(!flock(*receiver, LOCK_UN));
    if (fault == EARLY_UP) net->down = false;
    if (fault == CRASH_AFTER) _exit(72);
    if (fault == FAILED_ACK) return EIO;
    if (fault == BAD_READ) net->unreadable = true;
    if (fault == REPLACE) {
        // A later write must not conceal a change to an earlier slot.
        net->tunnel[0] = (Route){0};
        net->foreign = planned(0, 9);
    }
    return 0;
}

static int lock_dir(void) {
    int dir = open("state", O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    assert(dir >= 0 && !flock(dir, LOCK_EX | LOCK_NB));
    return dir;
}

static void detach(void);

static int start(int *lease) {
    int dir = lock_dir();
    receiver = lease;
    int result = commit_batch(dir, session, INDEX, "utun65535", lease, change_link, add_only, detach);
    receiver = NULL;
    close(dir);
    return result;
}

static int retry(const uuid_t id) {
    return lab_recover(id, false);
}

static void reset(enum Fault fault, unsigned at) {
    assert(access("state/session", F_OK) && errno == ENOENT);
    uuid_generate(session);
    *net = (Network){.fault = fault, .at = at, .original = {
        .family = 4, .index = 3, .target = "0.0.0.0", .gateway = "192.0.2.1",
        .flags = RTF_UP | RTF_GATEWAY}};
}

static void detach(void) {
    // Simulate last descriptor release by the OS. Foreign entries survive
    // even if every observable field matches a previously installed row.
    if (!net->delay_detach) memset(net->tunnel, 0, sizeof(net->tunnel));
}

static void clean(void) {
    assert(retry(session) == CLEAN && retry(session) == CLEAN);
    assert(access("state/session", F_OK) && errno == ENOENT);
}

static void interrupted(void) {
    for (unsigned at = 1; at <= TARGET_COUNT; at++) {
        for (enum Fault fault = BEFORE; fault <= REDIRECT; fault++) {
            reset(fault, at);
            Route before = net->original;
            pid_t child = fork();
            assert(child >= 0);
            if (!child) {
                int lease;
                int result = start(&lease);
                assert(result == (fault == BAD_READ ? PENDING : ROLLED_BACK));
                assert(lease == -1);
                _exit(0);
            }
            int status;
            assert(waitpid(child, &status, 0) == child && WIFEXITED(status));
            assert(WEXITSTATUS(status) == (fault == CRASH_BEFORE ? 71 : fault == CRASH_AFTER ? 72 : 0));
            assert(net->attempts == at && !net->opened);
            unsigned written = fault == CRASH_AFTER ? at : fault == CRASH_BEFORE ? at - 1 : 0;
            if (fault != CRASH_BEFORE && fault != CRASH_AFTER && fault != BAD_READ)
                assert(access("state/session", F_OK) && errno == ENOENT);
            for (unsigned i = 0; i < TARGET_COUNT; ++i)
                assert(!!net->tunnel[i].family == (i < written));
            if (written) assert(retry(session) == PENDING);
            detach();
            if (fault == BAD_READ) assert(retry(session) == PENDING);
            net->unreadable = false;
            clean();
            assert(same_route(&net->original, &before));
        }
    }
    puts("PASS each write: failure, uncertain ACK, process exit before/after ADD, missing readback, wrong effective route");
}

static void activation(void) {
    int lease;
    for (enum Fault fault = LOWER_FAILED; fault <= DRIFT_ON_UP; fault++) {
        reset(fault, 1);
        assert(start(&lease) == ROLLED_BACK && lease == -1);
        assert(net->attempts == (fault == LOWER_FAILED ? 0u : fault == EARLY_UP ? 1u : TARGET_COUNT));
        assert(net->opened == (fault == DRIFT_ON_UP));
        clean();
    }
    for (unsigned at = 1; at <= TARGET_COUNT; at++) {
        reset(LOST_RECEIVER, at);
        assert(start(&lease) == ROLLED_BACK && !net->opened && net->attempts == at);
        clean();
    }
    reset(NONE, 0);
    assert(start(&lease) == ACTIVE && net->opened == 1 && !net->down);
    close(lease);
    detach();
    clean();
    puts("PASS down through both writes, failed transitions, premature up, lease loss, readback after activation");
}

static void readback(void) {
    reset(NONE, 0);
    int lease;
    assert(start(&lease) == ACTIVE);
    Batch saved;
    assert(read_batch(lease, session, INDEX, &saved));
    assert(active_paths(INDEX));
    net->unreadable = true;
    assert(!active_paths(INDEX));
    net->unreadable = false;
    net->foreign = net->tunnel[1];
    assert(!batch_matches(&saved, INDEX, TARGET_COUNT)); // duplicate
    net->foreign = (Route){0};
    for (unsigned i = 0; i < TARGET_COUNT; ++i) {
        Route expected = net->tunnel[i];
        net->tunnel[i].flags |= RTF_BLACKHOLE;
        assert(!active_paths(INDEX));
        assert(!batch_matches(&saved, INDEX, TARGET_COUNT));
        net->tunnel[i] = expected;
        net->tunnel[i].index = 9;
        assert(!active_paths(INDEX));
        assert(!batch_matches(&saved, INDEX, TARGET_COUNT));
        net->tunnel[i] = expected;
    }
    Route unrelated = {.family = 4, .target = "203.0.113.10", .prefix = 32, .index = 9};
    net->foreign = unrelated;
    assert(batch_matches(&saved, INDEX, TARGET_COUNT));
    detach();
    close(lease);
    clean();
    assert(same_route(&net->foreign, &unrelated));
    puts("PASS duplicate, blackhole and wrong interface rejected, unrelated route preserved");
}

static void conflicts(void) {
    int lease;
    for (unsigned i = 0; i < TARGET_COUNT; i++) {
        reset(NONE, 0);
        net->foreign = planned(i, 9);
        assert(start(&lease) == INVALID && lease == -1 && !net->attempts);
        reset(RACE, i + 1);
        assert(start(&lease) == PENDING && net->attempts == i + 1 && lease == -1);
        Route other = planned(i, 9);
        assert(retry(session) == PENDING && same_route(&net->foreign, &other));
        net->foreign = (Route){0};
        clean();
    }
    reset(REPLACE, TARGET_COUNT);
    assert(start(&lease) == PENDING && net->attempts == TARGET_COUNT && lease == -1);
    assert(retry(session) == PENDING && net->foreign.index == 9);
    net->foreign = (Route){0};
    clean();
    puts("PASS pre-existing target, concurrent ADD and earlier route replaced during commit");
}

static void ownership(void) {
    int lease;
    reset(NONE, 0);
    assert(start(&lease) == ACTIVE && net->attempts == TARGET_COUNT);
    uuid_t old;
    uuid_copy(old, session);
    assert(retry(session) == PENDING && !lab_active(lease, session));
    close(lease);
    detach();
    clean();

    reset(NONE, 0);
    assert(start(&lease) == ACTIVE);
    assert(retry(old) == CONFLICT && lab_active(lease, session));
    close(lease);
    detach();
    net->foreign = planned(1, INDEX);
    Route identical = net->foreign;
    assert(retry(session) == PENDING && same_route(&net->foreign, &identical));
    net->foreign.index = 9;
    net->foreign.flags |= RTF_IFSCOPE;
    assert(retry(session) == PENDING && net->foreign.index == 9);
    net->foreign = (Route){0};
    Route baseline = net->original;
    strcpy(net->original.gateway, "192.0.2.2");
    assert(retry(session) == PENDING && !strcmp(net->original.gateway, "192.0.2.2"));
    int second;
    assert(start(&second) == INVALID && second == -1);
    net->original = baseline;
    clean();
    puts("PASS live lease, stale UUID, reused interface, scoped conflict, gateway drift and repeated recovery");
}

static void pending(void) {
    int lease;
    reset(FAILED_ACK, 2);
    net->delay_detach = true;
    assert(start(&lease) == PENDING && lease == -1);
    assert(net->tunnel[0].family && net->tunnel[1].family);
    net->tunnel[0] = (Route){0};
    assert(retry(session) == PENDING);
    net->delay_detach = false;
    detach();
    net->change_during_lookup = true;
    assert(retry(session) == PENDING && net->foreign.index == 9);
    net->foreign = (Route){0};
    clean();

    reset(NONE, 0);
    assert(start(&lease) == ACTIVE);
    Batch saved;
    assert(read_batch(lease, session, INDEX, &saved));
    close(lease);
    detach();
    int fd = open("state/session", O_RDWR | O_NOFOLLOW);
    assert(fd >= 0 && !fremovexattr(fd, BATCH_ATTRIBUTE, 0));
    assert(retry(session) == INVALID);
    assert(!fsetxattr(fd, BATCH_ATTRIBUTE, &saved, sizeof(saved) - 1, 0, XATTR_CREATE));
    assert(retry(session) == INVALID);
    Batch stale = saved;
    uuid_generate(stale.session);
    assert(!fsetxattr(fd, BATCH_ATTRIBUTE, &stale, sizeof(stale), 0, XATTR_REPLACE));
    assert(retry(session) == INVALID);
    stale = saved;
    stale.additions[1] = stale.original; // A journal cannot authorize a default route.
    assert(!fsetxattr(fd, BATCH_ATTRIBUTE, &stale, sizeof(stale), 0, XATTR_REPLACE));
    assert(retry(session) == INVALID);
    assert(!fsetxattr(fd, BATCH_ATTRIBUTE, &saved, sizeof(saved), 0, XATTR_REPLACE));
    close(fd);
    clean();
    puts("PASS deferred detach, change during recovery, missing, truncated and wrong-session intent");
}

int main(void) {
    if (!getuid() || getuid() != geteuid()) return 77;
    umask(0077);
    assert(!mkdir("state", 0700));
    net = mmap(NULL, sizeof(*net), PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0);
    assert(net != MAP_FAILED);
    interrupted();
    activation();
    readback();
    conflicts();
    ownership();
    pending();
    assert(!rmdir("state"));
    return 0;
}
