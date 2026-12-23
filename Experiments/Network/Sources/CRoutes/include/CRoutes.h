#include <stdint.h>
typedef struct {
  int family, prefix, flags, index, scope, gatewayScope;
  char target[64], gateway[64];
} Route;
typedef void (*Receiver)(Route *, void *);
int routes(int version, Receiver receive, void *context);
int lookup(int version, Route *result);
int routeMonitor(void);
int routeEvent(int fd);
int lookupNumeric(int version, const char *address, Route *result);
