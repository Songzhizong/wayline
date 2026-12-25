// Only used by the fault experiment. Neither endpoint can specify a PID.
#pragma once
#include <errno.h>
#include <poll.h>
#include <unistd.h>

enum Event { INVALID_EVENT, APP_LOST, CORE_LOST, INJECT_CORE_EXIT, NORMAL_STOP };

static enum Event next_event(int app, int core) {
    struct pollfd channels[] = {{app, POLLIN, 0}, {core, POLLIN, 0}};
    int result;
    do {
        result = poll(channels, 2, -1);
    } while (result < 0 && errno == EINTR);
    if (result < 1) return INVALID_EVENT;
    char byte;
    if (channels[1].revents) {
        ssize_t n = read(core, &byte, 1);
        if (n == 0) return CORE_LOST;
        return n == 1 && byte == 'R' ? NORMAL_STOP : INVALID_EVENT;
    }
    ssize_t n = read(app, &byte, 1);
    if (n == 0) return APP_LOST;
    return n == 1 && byte == 'K' ? INJECT_CORE_EXIT : INVALID_EVENT;
}
