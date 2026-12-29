#pragma once
#include <stddef.h>

// Synchronous easy handle, owned by a single request. No callback escapes.
// Returns the HTTP status, -EMFILE/-ENFILE for descriptor exhaustion, or zero on other failures.
long wayline_http(int pid, const char *socket_path, const char *url, const char *method,
                  const void *body, size_t length, long timeout_ms, void *context,
                  size_t (*receive)(char *, size_t, size_t, void *),
                  int (*cancelled)(void *, int uploaded_socket));
