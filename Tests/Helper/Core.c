// Isolated signed stand-in. Listen only on ephemeral loopback and a private
// Unix socket so ListenerOwner observes real macOS process descriptors.
#include <arpa/inet.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

int main(int argc, char **argv) {
    alarm(45);
    char cwd[1024];
    if (!getuid() || argc != 2 ||
        !getcwd(cwd, sizeof(cwd)) || strcmp(cwd, getenv("HOME")) || strcmp(cwd, getenv("TMPDIR")) ||
        !strstr(cwd, "/private/tmp/wlh.")) return 1;
    if (!strcmp(argv[1], "verify-native-detach-v1")) {
        const char *id = getenv("WAYLINE_RECOVER_SESSION");
        return !id || strlen(id) != 36 || !access("../blocked", F_OK);
    }
    if (strcmp(argv[1], "run-managed-v1") || atoi(getenv("WAYLINE_APP_PID")) != getppid() ||
        atoi(getenv("WAYLINE_APP_UID")) != getuid()) return 1;
    int tcp = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t length = sizeof(addr);
    int controller = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un path = {.sun_family = AF_UNIX, .sun_path = "../core.sock"};
    if (bind(tcp, (struct sockaddr *)&addr, length) || listen(tcp, 1) ||
        getsockname(tcp, (struct sockaddr *)&addr, &length) ||
        bind(controller, (struct sockaddr *)&path, sizeof(path)) || listen(controller, 1) ||
        write(1, &addr.sin_port, 2) != 2) return 2;
    char command;
    while (read(0, &command, 1) == 1) {
        if (command == 'X') return 3;
        if (command == 'H') signal(SIGTERM, SIG_IGN);
        char grant[37] = {0};
        if (command == 'M' && (readlink("../grant", grant, 36) != 36 ||
                               symlink(grant, "../mounted"))) return 5;
        if (write(1, &command, 1) != 1) return 4;
        if (command == 'M') {
            while (readlink("../grant", grant, 36) > 0) usleep(25000);
            if (unlink("../mounted")) return 6;
        }
        if (command == 'H') {
            alarm(20);
            for (;;) pause();
        }
    }
    return 0;
}
