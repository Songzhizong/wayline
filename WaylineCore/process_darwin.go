package main

/*
#include <arpa/inet.h>
#include <libproc.h>
#include <stdlib.h>
#include <unistd.h>

// Only inspect established IPv4 loopback pairs ending at our listener.
// The source port alone may belong to several different connections.
static int matches_peer(pid_t pid, int fd, uint16_t source, uint16_t listener) {
    struct socket_fdinfo socket;
    if (proc_pidfdinfo(pid, fd, PROC_PIDFDSOCKETINFO, &socket, sizeof(socket)) != sizeof(socket)
        || socket.psi.soi_kind != SOCKINFO_TCP) return 0;
    const struct tcp_sockinfo *tcp = &socket.psi.soi_proto.pri_tcp;
    const struct in_sockinfo *ip = &tcp->tcpsi_ini;
    return tcp->tcpsi_state == TSI_S_ESTABLISHED && (ip->insi_vflag & INI_IPV4)
        && ip->insi_laddr.ina_46.i46a_addr4.s_addr == htonl(INADDR_LOOPBACK)
        && ip->insi_faddr.ina_46.i46a_addr4.s_addr == htonl(INADDR_LOOPBACK)
        && ip->insi_lport == htons(source) && ip->insi_fport == htons(listener);
}

static pid_t peer_owner(uid_t uid, uint16_t source, uint16_t listener, char *path) {
    int size = proc_listpids(PROC_UID_ONLY, uid, NULL, 0);
    if (size <= 0 || size > 1024*1024) return 0;
    size += 64 * sizeof(pid_t);
    pid_t *pids = malloc(size);
    if (!pids) return 0;
    int count = proc_listpids(PROC_UID_ONLY, uid, pids, size);
    pid_t owner = 0, result = 0;
    int fd = -1;
    struct proc_fdinfo *files = NULL;
    int capacity = 0;
    if (count <= 0 || count >= size) goto done;
    for (int i = 0; i < count / (int)sizeof(pid_t); ++i) {
        pid_t pid = pids[i];
        if (pid <= 1) continue;
        int bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, NULL, 0);
        if (bytes <= 0) continue;
        if (bytes >= capacity) {
            if (bytes > 16*1024*1024) goto done;
            capacity = bytes + 32 * sizeof(*files);
            free(files);
            files = malloc(capacity);
            if (!files) goto done;
        }
        bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, files, capacity);
        if (bytes >= capacity) goto done;
        for (int j = 0; j < bytes / (int)sizeof(*files); ++j) {
            if (files[j].proc_fdtype != PROX_FDTYPE_SOCKET ||
                !matches_peer(pid, files[j].proc_fd, source, listener)) continue;
            if (owner && owner != pid) goto done;
            owner = pid;
            fd = files[j].proc_fd;
            break;
        }
    }
    // Read a path only for the unique owner. Recheck after the scan in
    // case a process exited or its descriptor was reused in the meantime.
    struct proc_bsdinfo info;
    if (owner && proc_pidinfo(owner, PROC_PIDTBSDINFO, 0, &info, sizeof(info)) == sizeof(info)
        && info.pbi_uid == uid && proc_pidpath(owner, path, PROC_PIDPATHINFO_MAXSIZE) > 0
        && matches_peer(owner, fd, source, listener)) {
        result = owner;
    }
done:
    free(files);
    free(pids);
    return result;
}
*/
import "C"

func localTCPPeer(source, listener uint16) (int, string) {
	return tcpPeerForUID(desktopUID(), source, listener)
}

func tcpPeerForUID(uid uint32, source, listener uint16) (int, string) {
	if source == 0 || listener == 0 {
		return 0, ""
	}
	var path [C.PROC_PIDPATHINFO_MAXSIZE]C.char
	pid := C.peer_owner(C.uid_t(uid), C.uint16_t(source), C.uint16_t(listener), &path[0])
	if pid <= 0 {
		return 0, ""
	}
	return int(pid), C.GoString(&path[0])
}
