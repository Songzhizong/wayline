#include "CRoutes.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <net/route.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

// Darwin routing messages use 32-bit padding, including on 64-bit systems.
static int address(const unsigned char *p, char *out, int *scope) {
  if (!p || p[0] < 2)
    return 0;
  if (p[1] == AF_INET && p[0] >= 8)
    return inet_ntop(AF_INET, p + 4, out, 64) ? 4 : 0;
  if (p[1] != AF_INET6 || p[0] < 24)
    return 0;
  struct sockaddr_in6 a = {0};
  memcpy(&a, p, p[0] < sizeof a ? p[0] : sizeof a);
  *scope = a.sin6_scope_id;
  if (IN6_IS_ADDR_LINKLOCAL(&a.sin6_addr) ||
      IN6_IS_ADDR_MC_LINKLOCAL(&a.sin6_addr)) {
    unsigned char *b = a.sin6_addr.s6_addr;
    if (!*scope)
      *scope = b[2] * 256 + b[3];
    b[2] = b[3] = 0;
  }
  return inet_ntop(AF_INET6, &a.sin6_addr, out, 64) ? 6 : 0;
}
static int decode(const unsigned char *p, size_t size, int mask, Route *r) {
  const unsigned char *a[RTAX_MAX] = {0};
  for (int i = 0; i < RTAX_MAX; i++)
    if (mask & (1 << i)) {
      if (!size)
        return EINVAL;
      size_t n = *p ? (*p + 3) & ~3 : 4;
      if (n > size)
        return EINVAL;
      a[i] = p;
      p += n;
      size -= n;
    }
  r->family = address(a[RTAX_DST], r->target, &r->scope);
  if (!r->family)
    return EINVAL;
  address(a[RTAX_GATEWAY], r->gateway, &r->gatewayScope);
  int bits = r->family == 4 ? 32 : 128, offset = r->family == 4 ? 4 : 8;
  const unsigned char *m = a[RTAX_NETMASK];
  r->prefix = -1;
  if (r->flags & RTF_HOST)
    r->prefix = bits;
  else if (m) {
    int ones = 0;
    for (int j = 0; j < bits; j++) {
      int pos = offset + j / 8;
      if (pos < m[0] && (m[pos] & (128 >> (j % 8)))) {
        if (ones != j)
          return 0;
        ones++;
      }
    }
    r->prefix = ones;
  }
  return 0;
}
int routes(int version, Receiver receive, void *context) {
  int mib[] = {CTL_NET,      PF_ROUTE, 0, version == 4 ? AF_INET : AF_INET6,
               NET_RT_DUMP2, 0};
  for (int attempt = 0; attempt < 3; attempt++) {
    size_t n = 0;
    if (sysctl(mib, 6, NULL, &n, NULL, 0))
      return errno;
    if (n > 64 * 1024 * 1024)
      return E2BIG;
    n += 4096;
    unsigned char *buf = malloc(n);
    if (!buf)
      return ENOMEM;
    if (sysctl(mib, 6, buf, &n, NULL, 0)) {
      int e = errno;
      free(buf);
      if (e == ENOMEM)
        continue;
      return e;
    }
    int status = 0;
    for (size_t i = 0; i < n;) {
      struct rt_msghdr2 h;
      if (n - i < sizeof h) {
        status = EINVAL;
        break;
      }
      memcpy(&h, buf + i, sizeof h);
      if (h.rtm_version != RTM_VERSION || h.rtm_msglen < sizeof h ||
          h.rtm_msglen > n - i) {
        status = EINVAL;
        break;
      }
      Route r = {.flags = h.rtm_flags, .index = h.rtm_index};
      if (decode(buf + i + sizeof h, h.rtm_msglen - sizeof h, h.rtm_addrs, &r))
        status = EINVAL;
      else
        receive(&r, context);
      i += h.rtm_msglen;
    }
    free(buf);
    return status;
  }
  return ENOMEM;
}
// Numeric destination only. The sole routing message is RTM_GET.
int lookup(int version, Route *result) {
  return lookupNumeric(version, version == 4 ? "192.0.2.1" : "2001:db8::1", result);
}
int lookupNumeric(int version, const char *address, Route *result) {
  if (!address || !result || (version != 4 && version != 6)) return EINVAL;
  struct {
    struct rt_msghdr h;
    union {
      struct sockaddr_in v4;
      struct sockaddr_in6 v6;
    } dst;
  } q = {0};
  if (version == 4) {
    q.dst.v4.sin_len = sizeof q.dst.v4;
    q.dst.v4.sin_family = AF_INET;
    if (inet_pton(AF_INET, address, &q.dst.v4.sin_addr) != 1) return EINVAL;
  } else {
    q.dst.v6.sin6_len = sizeof q.dst.v6;
    q.dst.v6.sin6_family = AF_INET6;
    if (inet_pton(AF_INET6, address, &q.dst.v6.sin6_addr) != 1) return EINVAL;
  }
  q.h.rtm_msglen = sizeof q.h + q.dst.v4.sin_len;
  q.h.rtm_version = RTM_VERSION;
  q.h.rtm_type = RTM_GET;
  q.h.rtm_addrs = RTA_DST;
  q.h.rtm_seq = 1;
  q.h.rtm_pid = getpid();
  int fd = socket(PF_ROUTE, SOCK_RAW, 0);
  if (fd < 0)
    return errno;
  int status = ETIMEDOUT;
  if (write(fd, &q, q.h.rtm_msglen) < 0)
    status = errno;
  else {
    struct pollfd f = {fd, POLLIN, 0};
    uint64_t until = clock_gettime_nsec_np(CLOCK_MONOTONIC) + 300000000;
    while (clock_gettime_nsec_np(CLOCK_MONOTONIC) < until &&
           poll(&f, 1, 300) > 0) {
      unsigned char buf[8192];
      ssize_t n = recv(fd, buf, sizeof buf, MSG_DONTWAIT);
      struct rt_msghdr h;
      if (n < (ssize_t)sizeof h)
        continue;
      memcpy(&h, buf, sizeof h);
      if (h.rtm_type != RTM_GET || h.rtm_pid != getpid() || h.rtm_seq != 1)
        continue;
      if (h.rtm_errno) {
        status = h.rtm_errno;
        break;
      }
      if (h.rtm_msglen < sizeof h || h.rtm_msglen > n) {
        status = EINVAL;
        break;
      }
      *result = (Route){.flags = h.rtm_flags, .index = h.rtm_index};
      status =
          decode(buf + sizeof h, h.rtm_msglen - sizeof h, h.rtm_addrs, result);
      break;
    }
  }
  close(fd);
  return status;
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
