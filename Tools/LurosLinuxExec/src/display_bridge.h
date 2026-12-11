#ifndef LUROS_DISPLAY_BRIDGE_H
#define LUROS_DISPLAY_BRIDGE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
void display_bridge_init(const char *shm_path, const char *input_sock_path);
bool display_bridge_is_device_path(const char *gpath);
bool display_bridge_is_display_fd(int fd);
bool display_bridge_is_input_fd(int fd);
int display_bridge_open_device(const char *gpath, int darwin_flags);
void display_bridge_close_fd(int fd);
int64_t display_bridge_ioctl(int fd, uint64_t req, uint64_t arg);
int64_t display_bridge_read_input(int fd, void *buf, size_t count);
#endif
