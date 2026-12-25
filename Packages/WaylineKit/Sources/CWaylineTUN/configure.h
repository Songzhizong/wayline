#pragma once
#include "address.h"
#include <sys/sockio.h>

static bool preflight(void) {
    Attached baseline = {0};
    return address_present() == 0 && !routes(4, classify, &baseline) && !baseline.other;
}

static bool assign_ipv4(int fd, const char *name, const char *address, uint32_t netmask) {
    struct sockaddr_in local = {.sin_len = sizeof(local), .sin_family = AF_INET,
                                .sin_addr.s_addr = inet_addr(address)};
    struct sockaddr_in mask = local;
    mask.sin_addr.s_addr = htonl(netmask);
    struct ifaliasreq request = {0};
    strlcpy(request.ifra_name, name, IFNAMSIZ);
    memcpy(&request.ifra_addr, &local, sizeof(local));
    memcpy(&request.ifra_broadaddr, &local, sizeof(local));
    memcpy(&request.ifra_mask, &mask, sizeof(mask));
    return !ioctl(fd, SIOCAIFADDR, &request);
}

static bool configure(const char *name) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return false;
    struct ifreq mtu = {0};
    strlcpy(mtu.ifr_name, name, IFNAMSIZ);
    mtu.ifr_mtu = LAB_MTU;
    bool ok = !ioctl(fd, SIOCSIFMTU, &mtu) && assign_ipv4(fd, name, LAB_IP, 0xfffffffc);
    close(fd);
    return ok;
}

static bool verify_profile(const char *name) {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct ifreq req = {0};
    strlcpy(req.ifr_name, name, IFNAMSIZ);
    if (fd < 0) return false;
    bool ok = !ioctl(fd, SIOCGIFMTU, &req) && req.ifr_mtu == LAB_MTU;
    close(fd);
    struct ifaddrs *list;
    if (!ok || getifaddrs(&list)) return false;
    unsigned matches = 0;
    for (struct ifaddrs *it = list; it; it = it->ifa_next) {
        if (strcmp(name, it->ifa_name) || !it->ifa_addr || it->ifa_addr->sa_family != AF_INET) continue;
        ok = ok && it->ifa_netmask && it->ifa_dstaddr && (it->ifa_flags & IFF_POINTOPOINT) &&
             ((struct sockaddr_in *)it->ifa_addr)->sin_addr.s_addr == inet_addr(LAB_IP) &&
             ((struct sockaddr_in *)it->ifa_dstaddr)->sin_addr.s_addr == inet_addr(LAB_IP) &&
             ntohl(((struct sockaddr_in *)it->ifa_netmask)->sin_addr.s_addr) == 0xfffffffc;
        matches++;
    }
    freeifaddrs(list);
    return ok && matches == 1;
}

static bool verify_address(const char *name, unsigned index) {
    Attached attached = {.index = index};
    return verify_profile(name) && !routes(4, classify, &attached) &&
           attached.hosts <= 1 && attached.networks <= 1 &&
           (attached.hosts + attached.networks) && !attached.other;
}
