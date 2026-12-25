// Standalone session revocation. No route mutation, PID signalling or app IPC.
#include "recovery.h"
#include "address.h"
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#ifdef LAB_FIXTURE
#define DIRECTORY "state"
#define OWNER getuid()
#define WAIT_MS 400
#else
#define DIRECTORY LAB_DIRECTORY
#define OWNER 0
#define WAIT_MS 10000
#endif

#include "../../Packages/WaylineKit/Sources/CWaylineTUN/revocation.h"

#if !defined(LAB_MONITOR) && !defined(LAB_EMBED)
int main(int argc, char **argv) {
    uuid_t session;
    if (argc != 3 || (strcmp(argv[1], "--check") && strcmp(argv[1], "--recover")) ||
        uuid_parse(argv[2], session) || uuid_is_null(session)) return 64;
    bool check = !strcmp(argv[1], "--check");
#ifdef LAB_FIXTURE
    if (!geteuid() || getuid() != geteuid()) return 77;
#else
    if (!check && geteuid() != 0) return 77;
#endif
    int result = lab_recover(session, check);
    const char *messages[] = {"no pending session", "verification failed or busy",
                              "session conflict", "recovery pending"};
    puts(messages[result]);
    return result;
}
#endif
