#include "bonjour_darwin.h"
#include <errno.h>

extern void swiptermBrowseCallback(
    uint32_t flags,
    uint32_t interfaceIndex,
    int32_t errorCode,
    char *serviceName,
    char *regtype,
    char *replyDomain,
    uintptr_t handle
);

extern void swiptermResolveCallback(
    DNSServiceRef sdRef,
    uint32_t flags,
    uint32_t interfaceIndex,
    int32_t errorCode,
    char *fullname,
    char *hosttarget,
    uint16_t port,
    uint16_t txtLen,
    void *txtRecord,
    uintptr_t handle
);

extern void swiptermAddrCallback(
    uint32_t flags,
    uint32_t interfaceIndex,
    int32_t errorCode,
    char *hostname,
    int family,
    void *addrBytes,
    uint32_t scopeID,
    uintptr_t handle
);

static void DNSSD_API on_browse(
    DNSServiceRef sdRef,
    DNSServiceFlags flags,
    uint32_t interfaceIndex,
    DNSServiceErrorType errorCode,
    const char *serviceName,
    const char *regtype,
    const char *replyDomain,
    void *context
) {
    (void)sdRef;
    swiptermBrowseCallback(
        (uint32_t)flags,
        interfaceIndex,
        (int32_t)errorCode,
        (char *)serviceName,
        (char *)regtype,
        (char *)replyDomain,
        (uintptr_t)context
    );
}

static void DNSSD_API on_resolve(
    DNSServiceRef sdRef,
    DNSServiceFlags flags,
    uint32_t interfaceIndex,
    DNSServiceErrorType errorCode,
    const char *fullname,
    const char *hosttarget,
    uint16_t port,
    uint16_t txtLen,
    const unsigned char *txtRecord,
    void *context
) {
    swiptermResolveCallback(
        sdRef,
        (uint32_t)flags,
        interfaceIndex,
        (int32_t)errorCode,
        (char *)fullname,
        (char *)hosttarget,
        ntohs(port),
        txtLen,
        (void *)txtRecord,
        (uintptr_t)context
    );
}

static void DNSSD_API on_addrinfo(
    DNSServiceRef sdRef,
    DNSServiceFlags flags,
    uint32_t interfaceIndex,
    DNSServiceErrorType errorCode,
    const char *hostname,
    const struct sockaddr *address,
    uint32_t ttl,
    void *context
) {
    (void)sdRef;
    (void)ttl;
    int family = 0;
    const void *bytes = NULL;
    uint32_t scope = 0;
    if (address != NULL) {
        family = address->sa_family;
        if (family == AF_INET) {
            const struct sockaddr_in *in4 = (const struct sockaddr_in *)address;
            bytes = &in4->sin_addr;
        } else if (family == AF_INET6) {
            const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)address;
            bytes = &in6->sin6_addr;
            scope = in6->sin6_scope_id;
        }
    }
    swiptermAddrCallback(
        (uint32_t)flags,
        interfaceIndex,
        (int32_t)errorCode,
        (char *)hostname,
        family,
        (void *)bytes,
        scope,
        (uintptr_t)context
    );
}

DNSServiceErrorType swipterm_dnssd_browse(
    DNSServiceRef connection,
    DNSServiceRef *out_ref,
    const char *regtype,
    uintptr_t handle
) {
    *out_ref = connection;
    return DNSServiceBrowse(
        out_ref,
        kDNSServiceFlagsShareConnection,
        kDNSServiceInterfaceIndexAny,
        regtype,
        NULL,
        on_browse,
        (void *)handle
    );
}

DNSServiceErrorType swipterm_dnssd_resolve(
    DNSServiceRef connection,
    DNSServiceRef *out_ref,
    uint32_t interface_index,
    const char *name,
    const char *regtype,
    const char *domain,
    uintptr_t handle
) {
    *out_ref = connection;
    return DNSServiceResolve(
        out_ref,
        kDNSServiceFlagsShareConnection,
        interface_index,
        name,
        regtype,
        domain,
        on_resolve,
        (void *)handle
    );
}

DNSServiceErrorType swipterm_dnssd_getaddrinfo(
    DNSServiceRef connection,
    DNSServiceRef *out_ref,
    uint32_t interface_index,
    const char *hostname,
    uintptr_t handle
) {
    *out_ref = connection;
    return DNSServiceGetAddrInfo(
        out_ref,
        kDNSServiceFlagsShareConnection,
        interface_index,
        kDNSServiceProtocol_IPv4 | kDNSServiceProtocol_IPv6,
        hostname,
        on_addrinfo,
        (void *)handle
    );
}

int swipterm_poll_two(int fd, int wake_fd, int timeout_ms, int *fd_ready, int *wake_ready) {
    struct pollfd fds[2];
    fds[0].fd = fd;
    fds[0].events = POLLIN;
    fds[0].revents = 0;
    fds[1].fd = wake_fd;
    fds[1].events = POLLIN;
    fds[1].revents = 0;
    int rc;
    do {
        rc = poll(fds, 2, timeout_ms);
    } while (rc < 0 && errno == EINTR);
    *fd_ready = (fds[0].revents != 0) ? 1 : 0;
    *wake_ready = (fds[1].revents != 0) ? 1 : 0;
    return rc;
}
