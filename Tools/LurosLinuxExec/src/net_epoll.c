#include "net_epoll.h"
#include "syscalls.h"
#include "vfs.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

/* Linux socket constants */
#define L_AF_UNIX  1
#define L_AF_INET  2
#define L_AF_INET6 10

#define L_SOCK_NONBLOCK 0x800
#define L_SOCK_CLOEXEC  0x80000

#define L_SOL_SOCKET   1
#define L_SO_REUSEADDR 2
#define L_SO_ERROR     4
#define L_SO_SNDBUF    7
#define L_SO_RCVBUF    8
#define L_SO_KEEPALIVE 9
#define L_SO_RCVTIMEO  20
#define L_SO_SNDTIMEO  21
#define L_SO_PEERCRED  17

#define L_IPPROTO_TCP  6
#define L_TCP_NODELAY  1

#define L_MSG_PEEK     0x2
#define L_MSG_DONTWAIT 0x40
#define L_MSG_NOSIGNAL 0x4000

/* Linux epoll constants */
#define L_EPOLL_CLOEXEC 02000000
#define L_EPOLL_CTL_ADD 1
#define L_EPOLL_CTL_DEL 2
#define L_EPOLL_CTL_MOD 3

#define L_EPOLLIN      0x00000001u
#define L_EPOLLPRI     0x00000002u
#define L_EPOLLOUT     0x00000004u
#define L_EPOLLERR     0x00000008u
#define L_EPOLLHUP     0x00000010u
#define L_EPOLLRDNORM  0x00000040u
#define L_EPOLLWRNORM  0x00000100u
#define L_EPOLLRDHUP   0x00002000u
#define L_EPOLLONESHOT 0x40000000u
#define L_EPOLLET      0x80000000u

/* Linux eventfd constants */
#define L_EFD_SEMAPHORE 1
#define L_EFD_NONBLOCK  04000
#define L_EFD_CLOEXEC   02000000

struct linux_epoll_event {
    uint32_t events;
    uint32_t pad;
    uint64_t data;
};
_Static_assert(sizeof(struct linux_epoll_event) == 16, "arm64 epoll_event must be 16 bytes");

struct linux_sockaddr_storage {
    uint16_t ss_family;
    uint8_t  data[126];
};

struct linux_sockaddr_un {
    uint16_t sun_family;
    char     sun_path[108];
};

struct linux_sockaddr_in6 {
    uint16_t sin6_family;
    uint16_t sin6_port;
    uint32_t sin6_flowinfo;
    uint8_t  sin6_addr[16];
    uint32_t sin6_scope_id;
};

struct linux_timespec_ne {
    int64_t tv_sec;
    int64_t tv_nsec;
};

struct linux_timeval_ne {
    int64_t tv_sec;
    int64_t tv_usec;
};

struct linux_pollfd {
    int32_t fd;
    int16_t events;
    int16_t revents;
};

static int map_domain_linux_to_darwin(uint64_t dom) {
    switch (dom) {
    case L_AF_UNIX:  return AF_UNIX;
    case L_AF_INET:  return AF_INET;
    case L_AF_INET6: return AF_INET6;
    default: return -1;
    }
}

static void apply_sock_flags(int fd, uint64_t ltype) {
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    if (ltype & L_SOCK_CLOEXEC) {
        fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
    if (ltype & L_SOCK_NONBLOCK) {
        int fl = fcntl(fd, F_GETFL);
        if (fl >= 0) fcntl(fd, F_SETFL, fl | O_NONBLOCK);
    }
}

static uint64_t fnv1a_64(const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint64_t h = 0xcbf29ce484222325ULL;
    for (size_t i = 0; i < len; i++) {
        h ^= p[i];
        h *= 0x100000001b3ULL;
    }
    return h;
}

static void make_abstract_unix_path(const char *abs_name, size_t abs_len, char *out, size_t out_sz) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !tmp[0]) tmp = "/tmp";
    uint64_t h = fnv1a_64(abs_name, abs_len);
    snprintf(out, out_sz, "%s/luros-abs-%016llx.sock", tmp, (unsigned long long)h);
}

static int linux_sockaddr_to_darwin(
    const void *laddr_ptr,
    socklen_t laddrlen,
    struct sockaddr_storage *daddr,
    socklen_t *daddrlen,
    bool *is_abstract_unix
) {
    if (is_abstract_unix) *is_abstract_unix = false;
    if (!laddr_ptr || laddrlen < 2) return -EINVAL;
    uint16_t lfam = 0;
    memcpy(&lfam, laddr_ptr, sizeof(lfam));
    memset(daddr, 0, sizeof(*daddr));

    if (lfam == L_AF_INET) {
        if (laddrlen < sizeof(struct sockaddr_in)) return -EINVAL;
        struct sockaddr_in *sin = (struct sockaddr_in *)daddr;
        memcpy(sin, laddr_ptr, sizeof(struct sockaddr_in));
        sin->sin_len = sizeof(struct sockaddr_in);
        sin->sin_family = AF_INET;
        *daddrlen = sizeof(struct sockaddr_in);
        return 0;
    }
    if (lfam == L_AF_INET6) {
        if (laddrlen < sizeof(struct linux_sockaddr_in6)) return -EINVAL;
        const struct linux_sockaddr_in6 *lin6 = (const struct linux_sockaddr_in6 *)laddr_ptr;
        struct sockaddr_in6 *din6 = (struct sockaddr_in6 *)daddr;
        din6->sin6_len = sizeof(struct sockaddr_in6);
        din6->sin6_family = AF_INET6;
        din6->sin6_port = lin6->sin6_port;
        din6->sin6_flowinfo = lin6->sin6_flowinfo;
        memcpy(&din6->sin6_addr, lin6->sin6_addr, 16);
        din6->sin6_scope_id = lin6->sin6_scope_id;
        *daddrlen = sizeof(struct sockaddr_in6);
        return 0;
    }
    if (lfam == L_AF_UNIX) {
        const struct linux_sockaddr_un *lun = (const struct linux_sockaddr_un *)laddr_ptr;
        struct sockaddr_un *dun = (struct sockaddr_un *)daddr;
        dun->sun_family = AF_UNIX;
        size_t path_bytes = (size_t)laddrlen > 2 ? (size_t)laddrlen - 2 : 0;
        if (path_bytes > sizeof(lun->sun_path)) path_bytes = sizeof(lun->sun_path);
        if (path_bytes > 0 && lun->sun_path[0] == '\0') {
            if (is_abstract_unix) *is_abstract_unix = true;
            make_abstract_unix_path(lun->sun_path + 1, path_bytes - 1, dun->sun_path, sizeof(dun->sun_path));
        } else if (path_bytes > 0) {
            char raw[128];
            size_t copy = path_bytes < sizeof(raw) - 1 ? path_bytes : sizeof(raw) - 1;
            memcpy(raw, lun->sun_path, copy);
            raw[copy] = '\0';
            vfs_resolve_path(-100, raw, dun->sun_path, sizeof(dun->sun_path));
        }
        dun->sun_len = (uint8_t)(offsetof(struct sockaddr_un, sun_path) + strlen(dun->sun_path) + 1);
        *daddrlen = dun->sun_len;
        return 0;
    }
    return -EAFNOSUPPORT;
}

static void darwin_sockaddr_to_linux(
    const struct sockaddr_storage *daddr,
    socklen_t daddrlen,
    void *laddr_ptr,
    uint32_t *laddrlen_ptr
) {
    if (!laddrlen_ptr) return;
    uint32_t cap = *laddrlen_ptr;
    struct linux_sockaddr_storage out;
    memset(&out, 0, sizeof(out));
    uint32_t actual_len = 2;

    if (daddr->ss_family == AF_INET) {
        const struct sockaddr_in *din = (const struct sockaddr_in *)daddr;
        struct sockaddr_in *lin = (struct sockaddr_in *)&out;
        memcpy(lin, din, sizeof(struct sockaddr_in));
        out.ss_family = L_AF_INET;
        actual_len = sizeof(struct sockaddr_in);
    } else if (daddr->ss_family == AF_INET6) {
        const struct sockaddr_in6 *din6 = (const struct sockaddr_in6 *)daddr;
        struct linux_sockaddr_in6 *lin6 = (struct linux_sockaddr_in6 *)&out;
        lin6->sin6_family = L_AF_INET6;
        lin6->sin6_port = din6->sin6_port;
        lin6->sin6_flowinfo = din6->sin6_flowinfo;
        memcpy(lin6->sin6_addr, &din6->sin6_addr, 16);
        lin6->sin6_scope_id = din6->sin6_scope_id;
        actual_len = sizeof(struct linux_sockaddr_in6);
    } else if (daddr->ss_family == AF_UNIX) {
        const struct sockaddr_un *dun = (const struct sockaddr_un *)daddr;
        struct linux_sockaddr_un *lun = (struct linux_sockaddr_un *)&out;
        lun->sun_family = L_AF_UNIX;
        if (daddrlen > offsetof(struct sockaddr_un, sun_path)) {
            snprintf(lun->sun_path, sizeof(lun->sun_path), "%s", dun->sun_path);
            actual_len = (uint32_t)(2 + strlen(lun->sun_path) + 1);
        } else {
            actual_len = 2;
        }
    }

    if (laddr_ptr && cap > 0) {
        uint32_t to_copy = actual_len < cap ? actual_len : cap;
        memcpy(laddr_ptr, &out, to_copy);
    }
    *laddrlen_ptr = actual_len;
}

static int map_msg_flags(uint64_t lflags) {
    int df = 0;
    if (lflags & L_MSG_PEEK) df |= MSG_PEEK;
    if (lflags & L_MSG_DONTWAIT) df |= MSG_DONTWAIT;
    return df;
}

int64_t net_sys_socket(uint64_t domain, uint64_t type, uint64_t protocol) {
    int ddom = map_domain_linux_to_darwin(domain);
    if (ddom < 0) return darwin_errno_to_linux(EAFNOSUPPORT);
    int dtype = (int)(type & 0xFu);
    int fd = socket(ddom, dtype, (int)protocol);
    if (fd < 0) return darwin_errno_to_linux(errno);
    apply_sock_flags(fd, type);
    return fd;
}

int64_t net_sys_socketpair(uint64_t domain, uint64_t type, uint64_t protocol, uint64_t sv_ptr) {
    int ddom = map_domain_linux_to_darwin(domain);
    if (ddom < 0) return darwin_errno_to_linux(EAFNOSUPPORT);
    int dtype = (int)(type & 0xFu);
    int fds[2];
    if (socketpair(ddom, dtype, (int)protocol, fds) < 0) {
        return darwin_errno_to_linux(errno);
    }
    apply_sock_flags(fds[0], type);
    apply_sock_flags(fds[1], type);
    memcpy((void *)luros_untag_ptr(sv_ptr), fds, sizeof(fds));
    return 0;
}

int64_t net_sys_bind(int fd, uint64_t addr_ptr, uint64_t addrlen) {
    struct sockaddr_storage daddr;
    socklen_t dlen = 0;
    bool is_abs = false;
    int rc = linux_sockaddr_to_darwin((const void *)luros_untag_ptr(addr_ptr), (socklen_t)addrlen,
                                      &daddr, &dlen, &is_abs);
    if (rc < 0) return darwin_errno_to_linux(-rc);
    if (is_abs) {
        const struct sockaddr_un *dun = (const struct sockaddr_un *)&daddr;
        unlink(dun->sun_path);
    }
    int r = bind(fd, (const struct sockaddr *)&daddr, dlen);
    return r < 0 ? darwin_errno_to_linux(errno) : 0;
}

int64_t net_sys_listen(int fd, int backlog) {
    int r = listen(fd, backlog);
    return r < 0 ? darwin_errno_to_linux(errno) : 0;
}

int64_t net_sys_accept(int fd, uint64_t addr_ptr, uint64_t addrlen_ptr, int flags) {
    struct sockaddr_storage daddr;
    socklen_t dlen = sizeof(daddr);
    int cfd = accept(fd, addr_ptr ? (struct sockaddr *)&daddr : NULL, addr_ptr ? &dlen : NULL);
    if (cfd < 0) return darwin_errno_to_linux(errno);
    apply_sock_flags(cfd, (uint64_t)flags);
    if (addr_ptr && addrlen_ptr) {
        darwin_sockaddr_to_linux(&daddr, dlen,
                                 (void *)luros_untag_ptr(addr_ptr),
                                 (uint32_t *)luros_untag_ptr(addrlen_ptr));
    }
    return cfd;
}

int64_t net_sys_connect(int fd, uint64_t addr_ptr, uint64_t addrlen) {
    struct sockaddr_storage daddr;
    socklen_t dlen = 0;
    int rc = linux_sockaddr_to_darwin((const void *)luros_untag_ptr(addr_ptr), (socklen_t)addrlen,
                                      &daddr, &dlen, NULL);
    if (rc < 0) return darwin_errno_to_linux(-rc);
    int r = connect(fd, (const struct sockaddr *)&daddr, dlen);
    return r < 0 ? darwin_errno_to_linux(errno) : 0;
}

int64_t net_sys_getsockname(int fd, uint64_t addr_ptr, uint64_t addrlen_ptr, bool peer) {
    struct sockaddr_storage daddr;
    socklen_t dlen = sizeof(daddr);
    int r = peer ? getpeername(fd, (struct sockaddr *)&daddr, &dlen)
                 : getsockname(fd, (struct sockaddr *)&daddr, &dlen);
    if (r < 0) return darwin_errno_to_linux(errno);
    darwin_sockaddr_to_linux(&daddr, dlen,
                             (void *)luros_untag_ptr(addr_ptr),
                             (uint32_t *)luros_untag_ptr(addrlen_ptr));
    return 0;
}

int64_t net_sys_sendto(int fd, uint64_t buf, size_t len, uint64_t flags, uint64_t addr_ptr, uint64_t addrlen) {
    const void *ubuf = (const void *)luros_untag_ptr(buf);
    int dflags = map_msg_flags(flags);
    if (addr_ptr) {
        struct sockaddr_storage daddr;
        socklen_t dlen = 0;
        int rc = linux_sockaddr_to_darwin((const void *)luros_untag_ptr(addr_ptr), (socklen_t)addrlen,
                                          &daddr, &dlen, NULL);
        if (rc < 0) return darwin_errno_to_linux(-rc);
        ssize_t r = sendto(fd, ubuf, len, dflags, (const struct sockaddr *)&daddr, dlen);
        return r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
    }
    ssize_t r = send(fd, ubuf, len, dflags);
    return r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
}

int64_t net_sys_recvfrom(int fd, uint64_t buf, size_t len, uint64_t flags, uint64_t addr_ptr, uint64_t addrlen_ptr) {
    void *ubuf = (void *)luros_untag_ptr(buf);
    int dflags = map_msg_flags(flags);
    struct sockaddr_storage daddr;
    socklen_t dlen = sizeof(daddr);
    ssize_t r = recvfrom(fd, ubuf, len, dflags,
                         addr_ptr ? (struct sockaddr *)&daddr : NULL,
                         addr_ptr ? &dlen : NULL);
    if (r < 0) return darwin_errno_to_linux(errno);
    if (addr_ptr && addrlen_ptr) {
        darwin_sockaddr_to_linux(&daddr, dlen,
                                 (void *)luros_untag_ptr(addr_ptr),
                                 (uint32_t *)luros_untag_ptr(addrlen_ptr));
    }
    return (int64_t)r;
}

static int map_sockopt(int level, int optname, int *dlevel, int *dopt) {
    if (level == L_SOL_SOCKET) {
        *dlevel = SOL_SOCKET;
        switch (optname) {
        case L_SO_REUSEADDR: *dopt = SO_REUSEADDR; return 0;
        case L_SO_ERROR:     *dopt = SO_ERROR; return 0;
        case L_SO_SNDBUF:    *dopt = SO_SNDBUF; return 0;
        case L_SO_RCVBUF:    *dopt = SO_RCVBUF; return 0;
        case L_SO_KEEPALIVE: *dopt = SO_KEEPALIVE; return 0;
        case L_SO_RCVTIMEO:  *dopt = SO_RCVTIMEO; return 0;
        case L_SO_SNDTIMEO:  *dopt = SO_SNDTIMEO; return 0;
        default: return -1;
        }
    }
    if (level == L_IPPROTO_TCP) {
        *dlevel = IPPROTO_TCP;
        if (optname == L_TCP_NODELAY) {
            *dopt = TCP_NODELAY;
            return 0;
        }
        return -1;
    }
    return -1;
}

int64_t net_sys_setsockopt(int fd, int level, int optname, uint64_t optval, uint64_t optlen) {
    int dlevel = 0, dopt = 0;
    if (map_sockopt(level, optname, &dlevel, &dopt) < 0) {
        return 0;
    }
    const void *valp = (const void *)luros_untag_ptr(optval);
    if (dlevel == SOL_SOCKET && (dopt == SO_RCVTIMEO || dopt == SO_SNDTIMEO)) {
        if (optlen < sizeof(struct linux_timeval_ne)) return -22;
        const struct linux_timeval_ne *ltv = (const struct linux_timeval_ne *)valp;
        struct timeval dtv = { .tv_sec = (time_t)ltv->tv_sec, .tv_usec = (suseconds_t)ltv->tv_usec };
        int r = setsockopt(fd, dlevel, dopt, &dtv, sizeof(dtv));
        return r < 0 ? darwin_errno_to_linux(errno) : 0;
    }
    int r = setsockopt(fd, dlevel, dopt, valp, (socklen_t)optlen);
    return r < 0 ? darwin_errno_to_linux(errno) : 0;
}

int64_t net_sys_getsockopt(int fd, int level, int optname, uint64_t optval, uint64_t optlen_ptr) {
    void *valp = (void *)luros_untag_ptr(optval);
    socklen_t *lenp = (socklen_t *)luros_untag_ptr(optlen_ptr);
    if (level == L_SOL_SOCKET && optname == L_SO_PEERCRED) {
        struct ucred_compat {
            int32_t pid;
            uint32_t uid;
            uint32_t gid;
        } uc = { .pid = getpid(), .uid = geteuid(), .gid = getegid() };
        if (valp && lenp && *lenp >= sizeof(uc)) {
            memcpy(valp, &uc, sizeof(uc));
            *lenp = sizeof(uc);
        }
        return 0;
    }
    int dlevel = 0, dopt = 0;
    if (map_sockopt(level, optname, &dlevel, &dopt) < 0) {
        return -92; /* -ENOPROTOOPT */
    }
    int r = getsockopt(fd, dlevel, dopt, valp, lenp);
    if (r == 0 && dlevel == SOL_SOCKET && dopt == SO_ERROR && valp && lenp && *lenp >= 4) {
        int err = *(int *)valp;
        if (err > 0) {
            *(int *)valp = (int)(-darwin_errno_to_linux(err));
        }
    }
    return r < 0 ? darwin_errno_to_linux(errno) : 0;
}

int64_t net_sys_shutdown(int fd, int how) {
    int r = shutdown(fd, how);
    return r < 0 ? darwin_errno_to_linux(errno) : 0;
}

struct linux_msghdr {
    uint64_t msg_name;
    uint32_t msg_namelen;
    uint32_t _pad0;
    uint64_t msg_iov;
    uint64_t msg_iovlen;
    uint64_t msg_control;
    uint64_t msg_controllen;
    uint32_t msg_flags;
    uint32_t _pad1;
};
_Static_assert(sizeof(struct linux_msghdr) == 56, "linux_msghdr must be 56 bytes");

struct linux_cmsghdr {
    uint64_t cmsg_len;
    int32_t  cmsg_level;
    int32_t  cmsg_type;
};
_Static_assert(sizeof(struct linux_cmsghdr) == 16, "linux_cmsghdr must be 16 bytes");

int64_t net_sys_sendmsg(int fd, uint64_t msg_ptr, uint64_t flags) {
    if (!msg_ptr) return -14;
    const struct linux_msghdr *lmsg = (const struct linux_msghdr *)luros_untag_ptr(msg_ptr);

    struct sockaddr_storage daddr;
    socklen_t daddrlen = 0;
    void *dname = NULL;
    if (lmsg->msg_name && lmsg->msg_namelen > 0) {
        int rc = linux_sockaddr_to_darwin((const void *)luros_untag_ptr(lmsg->msg_name),
                                          (socklen_t)lmsg->msg_namelen, &daddr, &daddrlen, NULL);
        if (rc < 0) return darwin_errno_to_linux(-rc);
        dname = &daddr;
    }

    size_t iovcnt = (size_t)lmsg->msg_iovlen;
    if (iovcnt > 1024) return -22;
    struct iovec stack_iov[16];
    struct iovec *diov = (iovcnt <= 16) ? stack_iov : (struct iovec *)malloc(iovcnt * sizeof(struct iovec));
    if (!diov && iovcnt > 0) return -12;

    const struct iovec *siov = (const struct iovec *)luros_untag_ptr(lmsg->msg_iov);
    for (size_t i = 0; i < iovcnt; i++) {
        diov[i].iov_base = (void *)luros_untag_ptr((uint64_t)(uintptr_t)siov[i].iov_base);
        diov[i].iov_len = siov[i].iov_len;
    }

    int fds[32];
    int nfds = 0;
    if (lmsg->msg_control && lmsg->msg_controllen >= sizeof(struct linux_cmsghdr)) {
        const uint8_t *ctrl = (const uint8_t *)luros_untag_ptr(lmsg->msg_control);
        size_t off = 0;
        while (off + sizeof(struct linux_cmsghdr) <= lmsg->msg_controllen) {
            const struct linux_cmsghdr *lc = (const struct linux_cmsghdr *)(ctrl + off);
            if (lc->cmsg_len < sizeof(struct linux_cmsghdr) || off + lc->cmsg_len > lmsg->msg_controllen) {
                break;
            }
            if (lc->cmsg_level == L_SOL_SOCKET && lc->cmsg_type == 1 /* SCM_RIGHTS */) {
                size_t data_bytes = (size_t)lc->cmsg_len - sizeof(struct linux_cmsghdr);
                size_t cnt = data_bytes / sizeof(int32_t);
                const int32_t *in_fds = (const int32_t *)(ctrl + off + sizeof(struct linux_cmsghdr));
                for (size_t k = 0; k < cnt && nfds < 32; k++) {
                    fds[nfds++] = in_fds[k];
                }
            }
            size_t adv = ((size_t)lc->cmsg_len + 7) & ~(size_t)7;
            if (adv == 0) break;
            off += adv;
        }
    }

    uint8_t cbuf[CMSG_SPACE(sizeof(int) * 32)];
    struct msghdr dmsg;
    memset(&dmsg, 0, sizeof(dmsg));
    dmsg.msg_name = dname;
    dmsg.msg_namelen = daddrlen;
    dmsg.msg_iov = diov;
    dmsg.msg_iovlen = (int)iovcnt;
    if (nfds > 0) {
        memset(cbuf, 0, sizeof(cbuf));
        dmsg.msg_control = cbuf;
        dmsg.msg_controllen = (socklen_t)CMSG_SPACE((size_t)nfds * sizeof(int));
        struct cmsghdr *cm = CMSG_FIRSTHDR(&dmsg);
        cm->cmsg_level = SOL_SOCKET;
        cm->cmsg_type = SCM_RIGHTS;
        cm->cmsg_len = (socklen_t)CMSG_LEN((size_t)nfds * sizeof(int));
        memcpy(CMSG_DATA(cm), fds, (size_t)nfds * sizeof(int));
    }

    ssize_t r = sendmsg(fd, &dmsg, map_msg_flags(flags));
    int err = errno;
    if (diov != stack_iov) free(diov);
    return r < 0 ? darwin_errno_to_linux(err) : (int64_t)r;
}

int64_t net_sys_recvmsg(int fd, uint64_t msg_ptr, uint64_t flags) {
    if (!msg_ptr) return -14;
    struct linux_msghdr *lmsg = (struct linux_msghdr *)luros_untag_ptr(msg_ptr);

    size_t iovcnt = (size_t)lmsg->msg_iovlen;
    if (iovcnt > 1024) return -22;
    struct iovec stack_iov[16];
    struct iovec *diov = (iovcnt <= 16) ? stack_iov : (struct iovec *)malloc(iovcnt * sizeof(struct iovec));
    if (!diov && iovcnt > 0) return -12;

    const struct iovec *siov = (const struct iovec *)luros_untag_ptr(lmsg->msg_iov);
    for (size_t i = 0; i < iovcnt; i++) {
        diov[i].iov_base = (void *)luros_untag_ptr((uint64_t)(uintptr_t)siov[i].iov_base);
        diov[i].iov_len = siov[i].iov_len;
    }

    struct sockaddr_storage daddr;
    uint8_t cbuf[CMSG_SPACE(sizeof(int) * 32)];
    struct msghdr dmsg;
    memset(&dmsg, 0, sizeof(dmsg));
    if (lmsg->msg_name && lmsg->msg_namelen > 0) {
        dmsg.msg_name = &daddr;
        dmsg.msg_namelen = sizeof(daddr);
    }
    dmsg.msg_iov = diov;
    dmsg.msg_iovlen = (int)iovcnt;
    if (lmsg->msg_control && lmsg->msg_controllen > 0) {
        dmsg.msg_control = cbuf;
        dmsg.msg_controllen = sizeof(cbuf);
    }

    ssize_t r = recvmsg(fd, &dmsg, map_msg_flags(flags));
    int err = errno;
    if (diov != stack_iov) free(diov);
    if (r < 0) return darwin_errno_to_linux(err);

    if (lmsg->msg_name && lmsg->msg_namelen > 0 && dmsg.msg_namelen > 0) {
        uint32_t nl = lmsg->msg_namelen;
        darwin_sockaddr_to_linux(&daddr, dmsg.msg_namelen, (void *)luros_untag_ptr(lmsg->msg_name), &nl);
        lmsg->msg_namelen = nl;
    }

    uint32_t out_flags = 0;
    if (dmsg.msg_flags & MSG_TRUNC) out_flags |= 0x20;
    if (dmsg.msg_flags & MSG_CTRUNC) out_flags |= 0x08;
    lmsg->msg_flags = out_flags;

    if (lmsg->msg_control && lmsg->msg_controllen > 0) {
        uint8_t *lctrl = (uint8_t *)luros_untag_ptr(lmsg->msg_control);
        size_t lcap = (size_t)lmsg->msg_controllen;
        size_t loff = 0;
        for (struct cmsghdr *cm = CMSG_FIRSTHDR(&dmsg); cm != NULL; cm = CMSG_NXTHDR(&dmsg, cm)) {
            if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS) {
                size_t dbytes = (size_t)cm->cmsg_len - CMSG_LEN(0);
                size_t cnt = dbytes / sizeof(int);
                size_t need = sizeof(struct linux_cmsghdr) + cnt * sizeof(int32_t);
                size_t aligned = (need + 7) & ~(size_t)7;
                if (loff + need > lcap) {
                    lmsg->msg_flags |= 0x08; /* MSG_CTRUNC */
                    break;
                }
                struct linux_cmsghdr *lc = (struct linux_cmsghdr *)(lctrl + loff);
                lc->cmsg_len = need;
                lc->cmsg_level = L_SOL_SOCKET;
                lc->cmsg_type = 1; /* SCM_RIGHTS */
                int *in_fds = (int *)CMSG_DATA(cm);
                int32_t *out_fds = (int32_t *)(lctrl + loff + sizeof(struct linux_cmsghdr));
                for (size_t k = 0; k < cnt; k++) {
                    if (flags & 0x40000000u /* MSG_CMSG_CLOEXEC */) {
                        fcntl(in_fds[k], F_SETFD, FD_CLOEXEC);
                    }
                    out_fds[k] = in_fds[k];
                }
                loff += (loff + aligned <= lcap) ? aligned : need;
            }
        }
        lmsg->msg_controllen = loff;
    }

    return (int64_t)r;
}

/* ==================== epoll backed by kqueue ==================== */

#define MAX_EPOLLS 32
#define MAX_WATCHES 128

typedef struct {
    bool active;
    int fd;
    uint32_t events;
    uint64_t data;
} EpollWatch;

typedef struct {
    bool active;
    int epfd;
    EpollWatch watches[MAX_WATCHES];
} EpollInstance;

static EpollInstance g_epolls[MAX_EPOLLS];
static pthread_mutex_t g_epoll_lock = PTHREAD_MUTEX_INITIALIZER;

static EpollInstance *find_epoll_locked(int epfd) {
    for (int i = 0; i < MAX_EPOLLS; i++) {
        if (g_epolls[i].active && g_epolls[i].epfd == epfd) {
            return &g_epolls[i];
        }
    }
    return NULL;
}

int64_t net_sys_epoll_create1(uint64_t flags) {
    int kq = kqueue();
    if (kq < 0) return darwin_errno_to_linux(errno);
    if (flags & L_EPOLL_CLOEXEC) {
        fcntl(kq, F_SETFD, FD_CLOEXEC);
    }
    pthread_mutex_lock(&g_epoll_lock);
    EpollInstance *slot = NULL;
    for (int i = 0; i < MAX_EPOLLS; i++) {
        if (!g_epolls[i].active) {
            slot = &g_epolls[i];
            break;
        }
    }
    if (!slot) {
        pthread_mutex_unlock(&g_epoll_lock);
        close(kq);
        return -24; /* -EMFILE */
    }
    memset(slot, 0, sizeof(*slot));
    slot->active = true;
    slot->epfd = kq;
    pthread_mutex_unlock(&g_epoll_lock);
    return kq;
}

static void kq_delete_fd(int epfd, int fd) {
    struct kevent kev[2];
    EV_SET(&kev[0], fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
    EV_SET(&kev[1], fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL);
    kevent(epfd, &kev[0], 1, NULL, 0, NULL);
    kevent(epfd, &kev[1], 1, NULL, 0, NULL);
}

int64_t net_sys_epoll_ctl(int epfd, int op, int fd, uint64_t event_ptr) {
    struct linux_epoll_event lev;
    if (op != L_EPOLL_CTL_DEL) {
        if (!event_ptr) return -14; /* -EFAULT */
        memcpy(&lev, (const void *)luros_untag_ptr(event_ptr), sizeof(lev));
    }

    pthread_mutex_lock(&g_epoll_lock);
    EpollInstance *inst = find_epoll_locked(epfd);
    if (!inst) {
        pthread_mutex_unlock(&g_epoll_lock);
        return -9; /* -EBADF */
    }

    EpollWatch *found = NULL;
    EpollWatch *free_slot = NULL;
    for (int i = 0; i < MAX_WATCHES; i++) {
        if (inst->watches[i].active && inst->watches[i].fd == fd) {
            found = &inst->watches[i];
            break;
        }
        if (!inst->watches[i].active && !free_slot) {
            free_slot = &inst->watches[i];
        }
    }

    if (op == L_EPOLL_CTL_DEL) {
        if (!found) {
            pthread_mutex_unlock(&g_epoll_lock);
            return -2; /* -ENOENT */
        }
        kq_delete_fd(epfd, fd);
        found->active = false;
        pthread_mutex_unlock(&g_epoll_lock);
        return 0;
    }

    if (op == L_EPOLL_CTL_ADD) {
        if (found) {
            pthread_mutex_unlock(&g_epoll_lock);
            return -17; /* -EEXIST */
        }
        if (!free_slot) {
            pthread_mutex_unlock(&g_epoll_lock);
            return -12; /* -ENOMEM */
        }
        found = free_slot;
    } else if (op == L_EPOLL_CTL_MOD) {
        if (!found) {
            pthread_mutex_unlock(&g_epoll_lock);
            return -2; /* -ENOENT */
        }
        kq_delete_fd(epfd, fd);
    } else {
        pthread_mutex_unlock(&g_epoll_lock);
        return -22; /* -EINVAL */
    }

    found->active = true;
    found->fd = fd;
    found->events = lev.events;
    found->data = lev.data;

    uint16_t kflags = EV_ADD | EV_ENABLE;
    if (lev.events & L_EPOLLET) kflags |= EV_CLEAR;
    if (lev.events & L_EPOLLONESHOT) kflags |= EV_ONESHOT;

    struct kevent kev[2];
    int nkev = 0;
    if (lev.events & (L_EPOLLIN | L_EPOLLRDNORM | L_EPOLLPRI | L_EPOLLRDHUP)) {
        EV_SET(&kev[nkev++], fd, EVFILT_READ, kflags, 0, 0, found);
    }
    if (lev.events & (L_EPOLLOUT | L_EPOLLWRNORM)) {
        EV_SET(&kev[nkev++], fd, EVFILT_WRITE, kflags, 0, 0, found);
    }
    if (nkev > 0) {
        if (kevent(epfd, kev, nkev, NULL, 0, NULL) < 0) {
            int err = errno;
            found->active = false;
            pthread_mutex_unlock(&g_epoll_lock);
            return darwin_errno_to_linux(err);
        }
    }

    pthread_mutex_unlock(&g_epoll_lock);
    return 0;
}

static int64_t do_epoll_wait_ts(int epfd, uint64_t events_ptr, int maxevents, const struct timespec *ts_ptr) {
    if (maxevents <= 0 || !events_ptr) return -22;
    if (maxevents > 128) maxevents = 128;

    struct kevent kevs[128];
    int n = kevent(epfd, NULL, 0, kevs, maxevents, ts_ptr);
    if (n < 0) return darwin_errno_to_linux(errno);

    struct linux_epoll_event *out = (struct linux_epoll_event *)luros_untag_ptr(events_ptr);
    int out_count = 0;

    pthread_mutex_lock(&g_epoll_lock);
    EpollInstance *inst = find_epoll_locked(epfd);
    for (int i = 0; i < n; i++) {
        uint32_t ev = 0;
        if (kevs[i].filter == EVFILT_READ) {
            ev |= L_EPOLLIN;
            if (kevs[i].flags & EV_EOF) ev |= (L_EPOLLHUP | L_EPOLLRDHUP);
        } else if (kevs[i].filter == EVFILT_WRITE) {
            ev |= L_EPOLLOUT;
            if (kevs[i].flags & EV_EOF) ev |= L_EPOLLHUP;
        }
        if (kevs[i].flags & EV_ERROR) {
            ev |= L_EPOLLERR;
        }

        uint64_t data = (uint64_t)kevs[i].ident;
        if (inst) {
            for (int w = 0; w < MAX_WATCHES; w++) {
                if (inst->watches[w].active && inst->watches[w].fd == (int)kevs[i].ident) {
                    data = inst->watches[w].data;
                    break;
                }
            }
        }
        out[out_count].events = ev;
        out[out_count].pad = 0;
        out[out_count].data = data;
        out_count++;
    }
    pthread_mutex_unlock(&g_epoll_lock);
    return out_count;
}

int64_t net_sys_epoll_pwait(int epfd, uint64_t events_ptr, int maxevents, int timeout_ms) {
    struct timespec ts;
    const struct timespec *ts_ptr = NULL;
    if (timeout_ms >= 0) {
        ts.tv_sec = timeout_ms / 1000;
        ts.tv_nsec = (long)(timeout_ms % 1000) * 1000000L;
        ts_ptr = &ts;
    }
    return do_epoll_wait_ts(epfd, events_ptr, maxevents, ts_ptr);
}

int64_t net_sys_epoll_pwait2(int epfd, uint64_t events_ptr, int maxevents, uint64_t ts_ptr) {
    struct timespec ts;
    const struct timespec *p = NULL;
    if (ts_ptr) {
        const struct linux_timespec_ne *lts = (const struct linux_timespec_ne *)luros_untag_ptr(ts_ptr);
        ts.tv_sec = (time_t)lts->tv_sec;
        ts.tv_nsec = (long)lts->tv_nsec;
        p = &ts;
    }
    return do_epoll_wait_ts(epfd, events_ptr, maxevents, p);
}

/* ==================== eventfd2 backed by pipe ==================== */

#define MAX_EVENTFDS 64

typedef struct {
    bool active;
    int read_fd;
    int write_fd;
    uint64_t counter;
    bool semaphore;
    bool nonblock;
    bool signaled;
} EventFdEntry;

static EventFdEntry g_eventfds[MAX_EVENTFDS];
static pthread_mutex_t g_efd_lock = PTHREAD_MUTEX_INITIALIZER;

static EventFdEntry *find_efd_locked(int fd) {
    for (int i = 0; i < MAX_EVENTFDS; i++) {
        if (g_eventfds[i].active && g_eventfds[i].read_fd == fd) {
            return &g_eventfds[i];
        }
    }
    return NULL;
}

int64_t net_sys_eventfd2(uint64_t initval, uint64_t flags) {
    int fds[2];
    if (pipe(fds) < 0) return darwin_errno_to_linux(errno);
    if (flags & L_EFD_CLOEXEC) {
        fcntl(fds[0], F_SETFD, FD_CLOEXEC);
        fcntl(fds[1], F_SETFD, FD_CLOEXEC);
    }

    pthread_mutex_lock(&g_efd_lock);
    EventFdEntry *slot = NULL;
    for (int i = 0; i < MAX_EVENTFDS; i++) {
        if (!g_eventfds[i].active) {
            slot = &g_eventfds[i];
            break;
        }
    }
    if (!slot) {
        pthread_mutex_unlock(&g_efd_lock);
        close(fds[0]);
        close(fds[1]);
        return -24;
    }

    slot->active = true;
    slot->read_fd = fds[0];
    slot->write_fd = fds[1];
    slot->counter = initval;
    slot->semaphore = (flags & L_EFD_SEMAPHORE) != 0;
    slot->nonblock = (flags & L_EFD_NONBLOCK) != 0;
    slot->signaled = false;

    if (initval > 0) {
        uint8_t b = 1;
        if (write(fds[1], &b, 1) == 1) {
            slot->signaled = true;
        }
    }
    pthread_mutex_unlock(&g_efd_lock);
    return fds[0];
}

bool net_eventfd_is_fd(int fd) {
    pthread_mutex_lock(&g_efd_lock);
    bool found = find_efd_locked(fd) != NULL;
    pthread_mutex_unlock(&g_efd_lock);
    return found;
}

int64_t net_eventfd_read(int fd, void *buf, size_t len) {
    if (len < sizeof(uint64_t)) return -22; /* -EINVAL */
    pthread_mutex_lock(&g_efd_lock);
    EventFdEntry *e = find_efd_locked(fd);
    if (!e) {
        pthread_mutex_unlock(&g_efd_lock);
        return -9;
    }
    while (e->counter == 0) {
        if (e->nonblock) {
            pthread_mutex_unlock(&g_efd_lock);
            return -11; /* -EAGAIN */
        }
        pthread_mutex_unlock(&g_efd_lock);
        struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
        poll(&pfd, 1, -1);
        pthread_mutex_lock(&g_efd_lock);
        e = find_efd_locked(fd);
        if (!e) {
            pthread_mutex_unlock(&g_efd_lock);
            return -9;
        }
    }

    uint64_t val = e->semaphore ? 1 : e->counter;
    e->counter -= val;
    if (e->counter == 0 && e->signaled) {
        uint8_t b = 0;
        (void)read(e->read_fd, &b, 1);
        e->signaled = false;
    }
    pthread_mutex_unlock(&g_efd_lock);
    memcpy(buf, &val, sizeof(val));
    return (int64_t)sizeof(val);
}

int64_t net_eventfd_write(int fd, const void *buf, size_t len) {
    if (len < sizeof(uint64_t)) return -22;
    uint64_t inc = 0;
    memcpy(&inc, buf, sizeof(inc));
    if (inc == UINT64_MAX) return -22;

    pthread_mutex_lock(&g_efd_lock);
    EventFdEntry *e = find_efd_locked(fd);
    if (!e) {
        pthread_mutex_unlock(&g_efd_lock);
        return -9;
    }
    if (inc > UINT64_MAX - 1 - e->counter) {
        pthread_mutex_unlock(&g_efd_lock);
        return -11; /* -EAGAIN */
    }
    e->counter += inc;
    if (e->counter > 0 && !e->signaled) {
        uint8_t b = 1;
        if (write(e->write_fd, &b, 1) == 1) {
            e->signaled = true;
        }
    }
    pthread_mutex_unlock(&g_efd_lock);
    return (int64_t)sizeof(inc);
}

bool net_handle_close(int fd) {
    /* Clean epoll entries */
    pthread_mutex_lock(&g_epoll_lock);
    for (int i = 0; i < MAX_EPOLLS; i++) {
        if (!g_epolls[i].active) continue;
        if (g_epolls[i].epfd == fd) {
            g_epolls[i].active = false;
        } else {
            for (int w = 0; w < MAX_WATCHES; w++) {
                if (g_epolls[i].watches[w].active && g_epolls[i].watches[w].fd == fd) {
                    kq_delete_fd(g_epolls[i].epfd, fd);
                    g_epolls[i].watches[w].active = false;
                }
            }
        }
    }
    pthread_mutex_unlock(&g_epoll_lock);

    /* Clean eventfd */
    pthread_mutex_lock(&g_efd_lock);
    EventFdEntry *e = find_efd_locked(fd);
    if (e) {
        int rfd = e->read_fd;
        int wfd = e->write_fd;
        e->active = false;
        pthread_mutex_unlock(&g_efd_lock);
        close(rfd);
        close(wfd);
        return true;
    }
    pthread_mutex_unlock(&g_efd_lock);
    return false;
}

int64_t net_sys_ppoll(uint64_t fds_ptr, uint64_t nfds, uint64_t ts_ptr) {
    if (nfds > 1024) return -22;
    struct linux_pollfd *lfds = (struct linux_pollfd *)luros_untag_ptr(fds_ptr);
    struct pollfd stack_pfds[64];
    struct pollfd *pfds = (nfds <= 64) ? stack_pfds : (struct pollfd *)malloc((size_t)nfds * sizeof(struct pollfd));
    if (!pfds && nfds > 0) return -12;

    for (uint64_t i = 0; i < nfds; i++) {
        pfds[i].fd = lfds[i].fd;
        pfds[i].events = lfds[i].events;
        pfds[i].revents = 0;
    }

    int timeout_ms = -1;
    if (ts_ptr) {
        const struct linux_timespec_ne *lts = (const struct linux_timespec_ne *)luros_untag_ptr(ts_ptr);
        int64_t ms = lts->tv_sec * 1000 + lts->tv_nsec / 1000000;
        if (ms < 0) ms = 0;
        if (ms > INT_MAX) ms = INT_MAX;
        timeout_ms = (int)ms;
    }

    int r = poll(pfds, (nfds_t)nfds, timeout_ms);
    int err = errno;
    if (r >= 0) {
        for (uint64_t i = 0; i < nfds; i++) {
            lfds[i].revents = pfds[i].revents;
        }
    }
    if (pfds != stack_pfds) free(pfds);
    return r < 0 ? darwin_errno_to_linux(err) : r;
}
