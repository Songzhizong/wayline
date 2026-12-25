// Unprivileged test owner. Only ever holds a Unix socket pair.
#include "recovery.h"
#include <fcntl.h>
#include <stdio.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <unistd.h>

int main(int argc, char **argv) {
    uuid_t session;
    if (!geteuid() || argc != 3 || uuid_parse(argv[1], session)) return 1;
    alarm(8);
    int dir = open("state", O_DIRECTORY | O_RDONLY | O_NOFOLLOW);
    if (dir < 0 || flock(dir, LOCK_EX | LOCK_NB)) return 1;
    int lease = lab_begin(dir, session, 65535, "utun65535");
    if (lease < 0 || lab_begin(dir, session, 65535, "utun65535") >= 0) return 1;
    close(dir);
    if (!strcmp(argv[2], "exit")) return 0;
    int pair[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, pair)) return 1;
    puts("ready");
    fflush(stdout);
    if (!strcmp(argv[2], "wait")) {
        while (lab_active(lease, session)) usleep(10000);
    } else if (getchar() != 'x') return 1;
    close(pair[1]);
    char byte;
    if (read(pair[0], &byte, 1) != 0) return 1;
    close(pair[0]);
    close(lease);
    return 0;
}
