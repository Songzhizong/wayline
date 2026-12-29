#include "WaylineHTTP.h"
#include <curl/curl.h>
#include <pthread.h>
#include <errno.h>
#include <sys/un.h>

static pthread_once_t once = PTHREAD_ONCE_INIT;
static CURLcode ready;
static void initialize(void) { ready = curl_global_init(CURL_GLOBAL_DEFAULT); }

struct progress {
    int *socket;
    size_t length;
    void *context;
    int (*cancelled)(void *, int uploaded_socket);
};

static int check(void *arg, curl_off_t a, curl_off_t b, curl_off_t c, curl_off_t d) {
    struct progress *p = arg;
    // Publish a borrowed descriptor once, only after a complete request body.
    int fd = -1;
    if (p->length && d == (curl_off_t)p->length) {
        fd = *p->socket;
        p->length = 0;
    }
    return p->cancelled(p->context, fd);
}

// Check the actual connected peer before libcurl sends any bytes. A stale or
// substituted socket in the private directory must never receive credentials.
struct peer {
    int pid;
    int fd;
    int error;
};

static curl_socket_t open_local(void *context, curlsocktype type, struct curl_sockaddr *address) {
    struct peer *peer = context;
    if (address->family != AF_UNIX) return CURL_SOCKET_BAD;
    peer->fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (peer->fd < 0) peer->error = errno;
    return peer->fd;
}

static int verify(void *context, char *a, char *b, int c, int d) {
    struct peer *peer = context;
    pid_t pid;
    socklen_t size = sizeof(pid);
    return getsockopt(peer->fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0 &&
        pid == peer->pid ? CURL_PREREQFUNC_OK : CURL_PREREQFUNC_ABORT;
}

// A failed option must abort before performing the transfer, especially for UDS.
#define SET(option, value) if (curl_easy_setopt(handle, option, value) != CURLE_OK) goto end
long wayline_http(int pid, const char *socket_path, const char *url, const char *method,
                  const void *body, size_t length, long timeout_ms, void *context,
                  size_t (*receive)(char *, size_t, size_t, void *),
                  int (*cancelled)(void *, int uploaded_socket)) {
    if (pthread_once(&once, initialize) || ready != CURLE_OK) return 0;
    CURL *handle = curl_easy_init();
    if (!handle) return 0;
    long status = 0;
    struct curl_slist *headers = curl_slist_append(NULL, "Content-Type: application/json");
    if (!headers) goto end;
    SET(CURLOPT_UNIX_SOCKET_PATH, socket_path);
    struct peer peer = { pid, -1, 0 };
    struct progress progress = { &peer.fd, length, context, cancelled };
    SET(CURLOPT_OPENSOCKETDATA, &peer);
    SET(CURLOPT_OPENSOCKETFUNCTION, open_local);
    SET(CURLOPT_PREREQDATA, &peer);
    SET(CURLOPT_PREREQFUNCTION, verify);
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_URL, url);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_TIMEOUT_MS, timeout_ms);
    SET(CURLOPT_CUSTOMREQUEST, method);
    SET(CURLOPT_HTTPHEADER, headers);
    SET(CURLOPT_WRITEDATA, context);
    SET(CURLOPT_WRITEFUNCTION, receive);
    SET(CURLOPT_NOPROGRESS, 0L);
    SET(CURLOPT_XFERINFODATA, &progress);
    SET(CURLOPT_XFERINFOFUNCTION, check);
    if (length > 0) {
        SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)length);
        SET(CURLOPT_POSTFIELDS, body);
    }
    if (!cancelled(context, -1) && curl_easy_perform(handle) == CURLE_OK)
        curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &status);
    if (!status && (peer.error == EMFILE || peer.error == ENFILE)) status = -peer.error;
end:
    curl_easy_cleanup(handle);
    curl_slist_free_all(headers);
    return status;
}
