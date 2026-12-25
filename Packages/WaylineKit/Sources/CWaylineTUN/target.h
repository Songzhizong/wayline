// Only the fixed IPv4 host can be added.
#pragma once
#include "address.h"
#include <net/route.h>
#include <spawn.h>
#include <fcntl.h>
#include <sys/wait.h>
#include <unistd.h>

typedef struct { unsigned index, matches, conflicts; } TargetRoutes;

static void inspect_target(Route *route, void *context) {
    TargetRoutes *state = context;
    if (route->family != 4) return;
    if (!strcmp(route->target, LAB_TARGET)) {
        int required = RTF_UP | RTF_HOST | RTF_STATIC;
        if (state->index && (unsigned)route->index == state->index && route->prefix == 32 &&
            (route->flags & required) == required &&
            !(route->flags & (RTF_REJECT | RTF_BLACKHOLE | RTF_IFSCOPE))) state->matches++;
        else state->conflicts++;
    } else if (state->index && (unsigned)route->index == state->index) {
        Attached attached = {.index = state->index};
        classify(route, &attached);
        state->conflicts += attached.other;
    }
}

static inline bool target_route(unsigned index, unsigned *selected_index) {
    TargetRoutes state = {.index = index};
    Route selected = {0};
    if (routes(4, inspect_target, &state) || state.conflicts || state.matches != (index ? 1u : 0u) ||
        lookupNumeric(4, LAB_TARGET, &selected)) return false;
    if (selected_index) *selected_index = selected.index;
    if (!index) return selected.index > 0 && !strcmp(selected.target, "0.0.0.0") &&
                       (selected.prefix == 0 || selected.prefix == -1);
    return (unsigned)selected.index == index && selected.prefix == 32 &&
           !strcmp(selected.target, LAB_TARGET);
}

static inline bool target_ready(unsigned index) {
    return target_route(index, NULL);
}

static inline bool run_route(char *const args[]) {
    char *env[] = {NULL};
    posix_spawn_file_actions_t actions;
    if (posix_spawn_file_actions_init(&actions)) return false;
    pid_t pid;
    int error = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    if (!error) error = posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);
    if (!error) error = posix_spawn(&pid, "/sbin/route", &actions, NULL, args, env);
    posix_spawn_file_actions_destroy(&actions);
    int status;
    return !error && waitpid(pid, &status, 0) == pid && WIFEXITED(status) && !WEXITSTATUS(status);
}

// Creator uses RTM_ADD only. No replacement or deletion on the recovery path.
static inline bool add_target(const char *name) {
    char *args[] = {"route", "-n", "add", "-host", LAB_TARGET, "-interface", (char *)name, NULL};
    return run_route(args);
}
