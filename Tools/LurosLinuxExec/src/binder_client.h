#ifndef LUROS_BINDER_CLIENT_H
#define LUROS_BINDER_CLIENT_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
void binder_set_socket_path(const char *path);
void binder_reset_after_fork(void);
bool binder_is_device_path(const char *guest_path);
int binder_open(int darwin_flags);
bool binder_is_fd(int fd);
int64_t binder_mmap(int fd, size_t len);
int64_t binder_ioctl(int fd, uint64_t req, uint64_t arg);
bool binder_close(int fd);
#endif
