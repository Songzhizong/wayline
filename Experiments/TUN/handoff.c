// Standalone signed Darwin fixture. No privileged operations or external fd input.
#include "channel.h"

static void core(int s, const char *mode) {
    CHECK(trusted(s, getppid(), getuid(), REQUIRE_ID("broker")));
    Claim request = { .installation = INSTALL };
    ssize_t n = recv(s, request.nonce, sizeof(request.nonce), MSG_WAITALL);
    if (n == 0) {
        CHECK(MODE("wrongSignerID") || MODE("wrongUser") || MODE("wrongPID"));
        return;
    }
    CHECK(n == sizeof(request.nonce));
    if (MODE("wrongInstall")) request.installation[0] ^= 1;
    if (MODE("stale")) request.nonce[0] ^= 1;
    send_bytes(s, &request, sizeof(request));
    char result;
    receive(s, &result, 1);
    if (result == 'N') {
        CHECK(MODE("wrongInstall") || MODE("stale") || MODE("expired"));
        return;
    }
    CHECK(result == 'Y');
    int fd = transfer(s, -1);
    if (MODE("interrupted")) _exit(0); // no acknowledgement, process drops its copy
    if (MODE("replay")) {
        send_bytes(s, &request, sizeof(request));
        receive(s, &result, 1);
        CHECK(result == 'N');
    } else {
        CHECK(MODE("ok"));
        char payload[16];
        receive(fd, payload, sizeof(payload));
        send_bytes(fd, payload, sizeof(payload));
    }
    close(fd);
}

static void broker(int s, pid_t child, const char *mode) {
    if (!trusted(s, MODE("wrongPID") ? getpid() : child, getuid() + MODE("wrongUser"), REQUIRE_ID("core"))) {
        CHECK(MODE("wrongSignerID") || MODE("wrongUser") || MODE("wrongPID"));
        return;
    }
    Lease lease = { .expected.installation = INSTALL, .deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) };
    if (!MODE("expired")) lease.deadline += 5000000000ULL;
    arc4random_buf(lease.expected.nonce, sizeof(lease.expected.nonce));
    send_bytes(s, lease.expected.nonce, sizeof(lease.expected.nonce));
    Claim request;
    receive(s, &request, sizeof(request));
    if (!claim(&lease, &request)) {
        CHECK(MODE("wrongInstall") || MODE("stale") || MODE("expired"));
        send_bytes(s, "N", 1);
        return;
    }
    int pair[2];
    CHECK(socketpair(AF_UNIX, SOCK_STREAM, 0, pair) == 0);
    send_bytes(s, "Y", 1);
    transfer(s, pair[1]);
    close(pair[1]);
    if (MODE("replay")) {
        receive(s, &request, sizeof(request));
        CHECK(!claim(&lease, &request));
        send_bytes(s, "N", 1);
    } else if (!MODE("interrupted")) {
        char challenge[16], reply[16];
        arc4random_buf(challenge, sizeof(challenge));
        send_bytes(pair[0], challenge, sizeof(challenge));
        receive(pair[0], reply, sizeof(reply));
        CHECK(!memcmp(challenge, reply, sizeof(reply)) && clock_gettime_nsec_np(CLOCK_MONOTONIC) < lease.deadline);
    }
    char extra;
    CHECK(read(pair[0], &extra, 1) == 0);
    close(pair[0]);
}

int main(int argc, char **argv) {
    CHECK(getuid() != 0 && geteuid() == getuid() && (argc == 2 || argc == 3));
    alarm(10);
    const char *mode = argv[1];
    struct sockaddr_un addr = { .sun_family = AF_UNIX, .sun_path = "handoff.sock" };
    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(sock >= 0);
    if (argc == 3) {
        CHECK(connect(sock, (struct sockaddr *)&addr, sizeof(addr)) == 0);
        core(sock, mode);
        close(sock);
        return 0;
    }
    CHECK(bind(sock, (struct sockaddr *)&addr, sizeof(addr)) == 0 && listen(sock, 1) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (!child) {
        close(sock);
        execl(MODE("wrongSignerID") ? "./other" : "./core", "core", mode, "child", NULL);
        _exit(1);
    }
    int s = accept(sock, NULL, NULL);
    CHECK(s >= 0);
    close(sock);
    unlink(addr.sun_path);
    broker(s, child, mode);
    close(s);
    int status;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    printf("PASS handoff %s\n", mode);
}
