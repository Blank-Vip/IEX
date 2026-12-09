// The iOS app supplies the callbacks from its linked tsnet library. The iSH
// executable, standalone tools and off-device builds keep ordinary sockets.
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#if defined(__APPLE__) && TARGET_OS_IPHONE
#include <arpa/inet.h>
extern int ZeTSGuestEnabled(void) __attribute__((weak_import));
extern int ZeTSGuestRoute(int,int,unsigned char *,int,int,int) __attribute__((weak_import));
extern int ZeTSGuestReverse(int,int,int,int,unsigned char *) __attribute__((weak_import));
extern void ZeTSGuestClose(int) __attribute__((weak_import));

static int ze_guest_destination(struct fd *fd, struct sockaddr *sa) {
    if (!sa || !ZeTSGuestEnabled || !ZeTSGuestRoute || !ZeTSGuestEnabled()) return 0;
    int af = sa->sa_family;
    int udp = fd->socket.type == SOCK_DGRAM_;
    if ((af != AF_INET && af != AF_INET6) ||
        (!udp && fd->socket.type != SOCK_STREAM_) ||
        (fd->socket.protocol && fd->socket.protocol != (udp ? IPPROTO_UDP : IPPROTO_TCP))) return 0;
    struct sockaddr_in *v4 = (void *)sa;
    struct sockaddr_in6 *v6 = (void *)sa;
    int port = ntohs(af == AF_INET ? v4->sin_port : v6->sin6_port);
    if (port == 0) return 0;
    if (af == AF_INET && (ntohl(v4->sin_addr.s_addr) >> 24) == 127 && port != 53) return 0;
    if (af == AF_INET6 && (v6->sin6_scope_id || (IN6_IS_ADDR_LOOPBACK(&v6->sin6_addr) && port != 53))) return 0;
    // Pin each relay to this socket's local source port. The kernel would
    // otherwise select a port only after connect()/sendto().
    struct sockaddr_storage source = {0};
    socklen_t len = sizeof(source);
    if (getsockname(fd->real_fd,(void *)&source,&len) < 0) return errno_map();
    in_port_t *srcport = af == AF_INET ? &((struct sockaddr_in *)&source)->sin_port : &((struct sockaddr_in6 *)&source)->sin6_port;
    if (!*srcport) {
        if (bind(fd->real_fd,(void *)&source,len) < 0 && errno != EINVAL) return errno_map();
        if (getsockname(fd->real_fd,(void *)&source,&len) < 0 || !*srcport) return _ENETUNREACH;
    }
    int routed = ZeTSGuestRoute(fd->real_fd,udp,af == AF_INET ? (void *)&v4->sin_addr : (void *)&v6->sin6_addr,
                                af == AF_INET ? 4 : 16,port,ntohs(*srcport));
    if (routed < 0) return _ENETUNREACH;
    if (!routed) return 0;
    if (af == AF_INET) {
        v4->sin_port=htons(routed); v4->sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    } else {
        v6->sin6_port=htons(routed); v6->sin6_addr=in6addr_loopback;
        v6->sin6_scope_id=0;
    }
    return 0;
}

static void ze_guest_original(struct fd *fd, struct sockaddr *sa, size_t length) {
    if (!sa || !ZeTSGuestReverse || length < sizeof(sa->sa_family)+1) return;
    int udp = fd->socket.type == SOCK_DGRAM_;
    if (sa->sa_family == AF_INET && length >= sizeof(struct sockaddr_in)) {
        struct sockaddr_in *a = (void *)sa;
        if (a->sin_addr.s_addr != htonl(INADDR_LOOPBACK)) return;
        int port = ZeTSGuestReverse(fd->real_fd,udp,4,ntohs(a->sin_port),(void *)&a->sin_addr);
        if (port) a->sin_port=htons(port);
    }
    if (sa->sa_family == AF_INET6 && length >= sizeof(struct sockaddr_in6)) {
        struct sockaddr_in6 *a = (void *)sa;
        if (!IN6_IS_ADDR_LOOPBACK(&a->sin6_addr)) return;
        int port = ZeTSGuestReverse(fd->real_fd,udp,6,ntohs(a->sin6_port),(void *)&a->sin6_addr);
        if (port) a->sin6_port=htons(port);
    }
}

static void ze_guest_closed(struct fd *fd) {
    if (ZeTSGuestClose) ZeTSGuestClose(fd->real_fd);
}
#else
static inline int ze_guest_destination(struct fd *fd, struct sockaddr *sa) { (void)fd; (void)sa; return 0; }
static inline void ze_guest_original(struct fd *fd, struct sockaddr *sa, size_t len) { (void)fd; (void)sa; (void)len; }
static inline void ze_guest_closed(struct fd *fd) { (void)fd; }
#endif
