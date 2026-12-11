#ifndef LUROS_NET_EPOLL_H
#define LUROS_NET_EPOLL_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
static inline uintptr_t luros_untag_ptr(uint64_t p) { if ((p & (1ULL << 55)) == 0) return (uintptr_t)(p & 0x00FFFFFFFFFFFFFFULL); return (uintptr_t)p; }
int64_t net_sys_socket(uint64_t domain, uint64_t type, uint64_t protocol);
int64_t net_sys_socketpair(uint64_t domain, uint64_t type, uint64_t protocol, uint64_t sv_ptr);
int64_t net_sys_bind(int fd, uint64_t addr_ptr, uint64_t addrlen);
int64_t net_sys_listen(int fd, int backlog);
int64_t net_sys_accept(int fd, uint64_t addr_ptr, uint64_t addrlen_ptr, int flags);
int64_t net_sys_connect(int fd, uint64_t addr_ptr, uint64_t addrlen);
int64_t net_sys_getsockname(int fd, uint64_t addr_ptr, uint64_t addrlen_ptr, bool peer);
int64_t net_sys_sendto(int fd, uint64_t buf, size_t len, uint64_t flags, uint64_t addr_ptr, uint64_t addrlen);
int64_t net_sys_recvfrom(int fd, uint64_t buf, size_t len, uint64_t flags, uint64_t addr_ptr, uint64_t addrlen_ptr);
int64_t net_sys_setsockopt(int fd, int level, int optname, uint64_t optval, uint64_t optlen);
int64_t net_sys_getsockopt(int fd, int level, int optname, uint64_t optval, uint64_t optlen_ptr);
int64_t net_sys_shutdown(int fd, int how);
int64_t net_sys_sendmsg(int fd, uint64_t msg_ptr, uint64_t flags);
int64_t net_sys_recvmsg(int fd, uint64_t msg_ptr, uint64_t flags);
int64_t net_sys_epoll_create1(uint64_t flags);
int64_t net_sys_epoll_ctl(int epfd, int op, int fd, uint64_t event_ptr);
int64_t net_sys_epoll_pwait(int epfd, uint64_t events_ptr, int maxevents, int timeout_ms);
int64_t net_sys_epoll_pwait2(int epfd, uint64_t events_ptr, int maxevents, uint64_t ts_ptr);
int64_t net_sys_eventfd2(uint64_t initval, uint64_t flags);
bool net_eventfd_is_fd(int fd);
int64_t net_eventfd_read(int fd, void *buf, size_t len);
int64_t net_eventfd_write(int fd, const void *buf, size_t len);
bool net_handle_close(int fd);
int64_t net_sys_ppoll(uint64_t fds_ptr, uint64_t nfds, uint64_t ts_ptr);

#endif
