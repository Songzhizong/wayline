#include "monitor.h"
#include <assert.h>
#include <stdio.h>
#include <sys/socket.h>

int main(void) {
    int app[2], core[2];
    assert(!pipe(app) && !socketpair(AF_UNIX, SOCK_STREAM, 0, core));
    assert(write(app[1], "XK", 2) == 2);
    assert(next_event(app[0], core[0]) == INVALID_EVENT);
    assert(next_event(app[0], core[0]) == INJECT_CORE_EXIT);
    assert(write(core[1], "R", 1) == 1);
    assert(next_event(app[0], core[0]) == NORMAL_STOP);
    close(app[1]);
    assert(next_event(app[0], core[0]) == APP_LOST);
    close(core[1]);
    assert(next_event(-1, core[0]) == CORE_LOST);
    close(app[0]);
    close(core[0]);
    puts("PASS monitor: invalid command, injection, stop, app EOF, core EOF");
}
