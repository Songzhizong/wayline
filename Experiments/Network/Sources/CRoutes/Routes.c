#include "../../../../Packages/WaylineKit/Sources/CWaylineTUN/Routes.c"
int lookup(int version, Route *result) {
  return lookupNumeric(version, version == 4 ? "192.0.2.1" : "2001:db8::1", result);
}
int routeMonitor(void) { return socket(PF_ROUTE, SOCK_RAW, 0); }
int routeEvent(int fd) {
  unsigned char b[4096];
  ssize_t n = recv(fd, b, sizeof b, MSG_DONTWAIT);
  if (n < 0)
    return (errno == EAGAIN) ? -1 : -2;
  if (n < 4)
    return 0;
  switch (b[3]) {
  case RTM_ADD:
  case RTM_DELETE:
  case RTM_CHANGE:
    if (n >= sizeof(struct rt_msghdr)) {
      struct rt_msghdr h;
      memcpy(&h, b, sizeof h);
      if (h.rtm_flags & (RTF_LLINFO | RTF_WASCLONED))
        return 0;
    }
    return 1;
  case RTM_IFINFO:
  case RTM_NEWADDR:
  case RTM_DELADDR:
    return 2;
  default:
    return 0;
  }
}
