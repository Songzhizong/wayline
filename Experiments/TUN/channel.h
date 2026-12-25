// Signed Darwin experiment channel shared by the offline and live probes.
#pragma once
#include <Security/Security.h>
#include <bsm/libbsm.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "handoff failed at %d\n", __LINE__); exit(1); } } while (0)
#define MODE(x) (strcmp(mode, x) == 0)
#define REQUIRE_ID(role) CFSTR("identifier \"local.wayline.tunlab." role "\" and certificate leaf = H\"" LEAF "\"")

static bool trusted(int socket, pid_t pid, uid_t uid, CFStringRef requirement) {
    audit_token_t token;
    socklen_t length = sizeof(token);
    CHECK(getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0 && length == sizeof(token));
    if (audit_token_to_pid(token) != pid || audit_token_to_euid(token) != uid) return false;
    CFDataRef data = CFDataCreate(NULL, (const UInt8 *)&token, length);
    const void *key = kSecGuestAttributeAudit;
    const void *value = data;
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, &key, &value, 1, NULL, NULL);
    SecCodeRef guest = NULL;
    SecRequirementRef req = NULL;
    CHECK(SecRequirementCreateWithString(requirement, 0, &req) == 0);
    CHECK(SecCodeCopyGuestWithAttributes(NULL, attrs, 0, &guest) == 0);
    OSStatus status = SecCodeCheckValidity(guest, 0, req);
    CFRelease(guest);
    CFRelease(req);
    CFRelease(attrs);
    CFRelease(data);
    CHECK(status == 0 || status == errSecCSReqFailed);
    return status == 0;
}

static void send_bytes(int s, const void *bytes, size_t n) {
    CHECK(send(s, bytes, n, 0) == (ssize_t)n);
}

static void receive(int s, void *bytes, size_t n) {
    CHECK(recv(s, bytes, n, MSG_WAITALL) == (ssize_t)n);
}

static int transfer(int s, int fd) {
    char tag = 'F';
    struct iovec data = { &tag, 1 };
    union { struct cmsghdr align; char bytes[CMSG_SPACE(sizeof(int))]; } control = {0};
    struct msghdr msg = { .msg_iov = &data, .msg_iovlen = 1,
                          .msg_control = control.bytes, .msg_controllen = sizeof(control) };
    struct cmsghdr *header = CMSG_FIRSTHDR(&msg);
    if (fd >= 0) {
        header->cmsg_level = SOL_SOCKET;
        header->cmsg_type = SCM_RIGHTS;
        header->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(header), &fd, sizeof(fd));
        CHECK(sendmsg(s, &msg, 0) == 1);
        return 0;
    }
    CHECK(recvmsg(s, &msg, 0) == 1 && tag == 'F' && !(msg.msg_flags & MSG_CTRUNC));
    CHECK(CMSG_FIRSTHDR(&msg) && header->cmsg_level == SOL_SOCKET && header->cmsg_type == SCM_RIGHTS);
    CHECK(header->cmsg_len == CMSG_LEN(sizeof(int)) && !CMSG_NXTHDR(&msg, header));
    memcpy(&fd, CMSG_DATA(header), sizeof(fd));
    return fd;
}

typedef struct { char installation[sizeof(INSTALL)]; unsigned char nonce[16]; } Claim;
typedef struct { Claim expected; uint64_t deadline; bool used; } Lease;

static bool claim(Lease *lease, const Claim *request) {
    if (lease->used || clock_gettime_nsec_np(CLOCK_MONOTONIC) >= lease->deadline ||
        memcmp(&lease->expected, request, sizeof(Claim))) return false;
    lease->used = true;
    return true;
}
