#pragma once
#include <stdint.h>
typedef struct {
  int family, prefix, flags, index, scope, gatewayScope;
  char target[64], gateway[64];
} Route;
typedef void (*Receiver)(Route *, void *);
int routes(int version, Receiver receive, void *context);
int lookupNumeric(int version, const char *address, Route *result);
int lookupScopedIPv4(const char *address, unsigned index, Route *result);
