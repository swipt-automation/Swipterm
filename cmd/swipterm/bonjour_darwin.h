#ifndef SWIPTERM_BONJOUR_DARWIN_H
#define SWIPTERM_BONJOUR_DARWIN_H

#include <arpa/inet.h>
#include <dns_sd.h>
#include <net/if.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdint.h>
#include <sys/socket.h>

DNSServiceErrorType swipterm_dnssd_browse(
    DNSServiceRef connection,
    DNSServiceRef *out_ref,
    const char *regtype,
    uintptr_t handle
);

DNSServiceErrorType swipterm_dnssd_resolve(
    DNSServiceRef connection,
    DNSServiceRef *out_ref,
    uint32_t interface_index,
    const char *name,
    const char *regtype,
    const char *domain,
    uintptr_t handle
);

DNSServiceErrorType swipterm_dnssd_getaddrinfo(
    DNSServiceRef connection,
    DNSServiceRef *out_ref,
    uint32_t interface_index,
    const char *hostname,
    uintptr_t handle
);

int swipterm_poll_two(int fd, int wake_fd, int timeout_ms, int *fd_ready, int *wake_ready);

#endif
