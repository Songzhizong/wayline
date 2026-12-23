#include <arpa/inet.h>
#include <errno.h>
#include <unistd.h>
#include <string.h>
// Local negative control, no off-host probe and no listening service.
int main(int argc, char **argv) {
  if (argc != 2) return 2;
  int denied = strcmp(argv[1], "deny") == 0;
  for (int i = 0; i < 2; ++i) {
    int s = socket(AF_INET, i ? SOCK_DGRAM : SOCK_STREAM, 0);
    if (s < 0) return 3;
    struct sockaddr_in a = {.sin_len = sizeof a, .sin_family = AF_INET,
                            .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    int rc = bind(s, (void *)&a, sizeof a);
    int good = denied ? (rc == -1 && errno == EPERM) : rc == 0;
    close(s);
    if (!good) return 4;
  }
  return 0;
}
