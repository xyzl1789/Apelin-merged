#include "binder_client.h"
#include "binder_proto.h"
#include "net_epoll.h"
#include "syscalls.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define MAX_BINDER_FDS 16

typedef struct {
    bool active;
    int fd;
    uint8_t *mmap_base;
    size_t mmap_size;
    size_t mmap_cursor;
} BinderFD;

static BinderFD g_bfds[MAX_BINDER_FDS];
static pthread_mutex_t g_bfd_lock = PTHREAD_MUTEX_INITIALIZER;
static char g_binder_sock_path[PATH_MAX] = {0};

void binder_set_socket_path(const char *path) {
    if (path && path[0]) {
        snprintf(g_binder_sock_path, sizeof(g_binder_sock_path), "%s", path);
    } else {
        const char *env = getenv("LUROS_BINDER_SOCK");
        if (env && env[0]) {
            snprintf(g_binder_sock_path, sizeof(g_binder_sock_path), "%s", env);
        } else {
            const char *tmp = getenv("TMPDIR");
            if (!tmp || !tmp[0]) tmp = "/tmp";
            snprintf(g_binder_sock_path, sizeof(g_binder_sock_path), "%s/luros-binder.sock", tmp);
        }
    }
}

void binder_reset_after_fork(void) {
    for (int i = 0; i < MAX_BINDER_FDS; i++) {
        if (g_bfds[i].active) {
            close(g_bfds[i].fd);
            g_bfds[i].active = false;
        }
    }
}

bool binder_is_device_path(const char *guest_path) {
    if (!guest_path) return false;
    return strcmp(guest_path, "/dev/binder") == 0 ||
           strcmp(guest_path, "/dev/hwbinder") == 0 ||
           strcmp(guest_path, "/dev/vndbinder") == 0;
}

static BinderFD *find_bfd_locked(int fd) {
    for (int i = 0; i < MAX_BINDER_FDS; i++) {
        if (g_bfds[i].active && g_bfds[i].fd == fd) return &g_bfds[i];
    }
    return NULL;
}

int binder_open(int darwin_flags) {
    if (g_binder_sock_path[0] == '\0') {
        binder_set_socket_path(NULL);
    }

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    if (darwin_flags & O_CLOEXEC) {
        fcntl(fd, F_SETFD, FD_CLOEXEC);
    }

    struct sockaddr_un sun;
    binder_fill_sockaddr(g_binder_sock_path, &sun);
    if (connect(fd, (struct sockaddr *)&sun, sun.sun_len) < 0) {
        int err = errno;
        close(fd);
        errno = err;
        return -1;
    }

    BinderWireHdr hello = {
        .type = BMSG_HELLO,
        .sender_pid = (int32_t)getpid(),
        .sender_euid = (uint32_t)geteuid(),
    };
    BinderWireHdr ack;
    if (binder_wire_send(fd, &hello, NULL, NULL, NULL, 0) < 0 ||
        binder_wire_recv(fd, &ack, NULL, 0, NULL, NULL) < 0 ||
        ack.type != BMSG_OK) {
        close(fd);
        errno = ECONNREFUSED;
        return -1;
    }

    pthread_mutex_lock(&g_bfd_lock);
    BinderFD *slot = NULL;
    for (int i = 0; i < MAX_BINDER_FDS; i++) {
        if (!g_bfds[i].active) {
            slot = &g_bfds[i];
            break;
        }
    }
    if (!slot) {
        pthread_mutex_unlock(&g_bfd_lock);
        close(fd);
        errno = EMFILE;
        return -1;
    }
    memset(slot, 0, sizeof(*slot));
    slot->active = true;
    slot->fd = fd;
    pthread_mutex_unlock(&g_bfd_lock);
    return fd;
}

bool binder_is_fd(int fd) {
    pthread_mutex_lock(&g_bfd_lock);
    bool hit = find_bfd_locked(fd) != NULL;
    pthread_mutex_unlock(&g_bfd_lock);
    return hit;
}

int64_t binder_mmap(int fd, size_t len) {
    if (len == 0) return -22;
    void *mem = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) return darwin_errno_to_linux(errno);
    pthread_mutex_lock(&g_bfd_lock);
    BinderFD *b = find_bfd_locked(fd);
    if (b) {
        b->mmap_base = (uint8_t *)mem;
        b->mmap_size = len;
        b->mmap_cursor = 0;
    }
    pthread_mutex_unlock(&g_bfd_lock);
    return (int64_t)(uintptr_t)mem;
}

bool binder_close(int fd) {
    pthread_mutex_lock(&g_bfd_lock);
    BinderFD *b = find_bfd_locked(fd);
    if (!b) {
        pthread_mutex_unlock(&g_bfd_lock);
        return false;
    }
    b->active = false;
    pthread_mutex_unlock(&g_bfd_lock);
    close(fd);
    return true;
}

static uint8_t *alloc_rx_buffer(BinderFD *b, size_t bytes) {
    size_t aligned = (bytes + 15u) & ~(size_t)15u;
    if (!b->mmap_base || aligned > b->mmap_size) return NULL;
    if (b->mmap_cursor + aligned > b->mmap_size) {
        b->mmap_cursor = 0;
    }
    uint8_t *p = b->mmap_base + b->mmap_cursor;
    b->mmap_cursor += aligned;
    return p;
}

static void collect_tx_fds(
    const uint8_t *data,
    size_t data_size,
    const uint64_t *offsets,
    size_t num_offsets,
    int *out_fds,
    uint32_t *out_count
) {
    uint32_t cnt = 0;
    for (size_t i = 0; i < num_offsets; i++) {
        uint64_t off = offsets[i];
        if (off + sizeof(struct l_binder_fd_object) > data_size) continue;
        const struct l_binder_fd_object *fobj = (const struct l_binder_fd_object *)(data + off);
        if (fobj->hdr.type == L_BINDER_TYPE_FD && cnt < BINDER_WIRE_MAX_FDS) {
            out_fds[cnt++] = (int)fobj->fd;
        }
    }
    *out_count = cnt;
}

static void patch_rx_fds(
    uint8_t *data,
    size_t data_size,
    const uint64_t *offsets,
    size_t num_offsets,
    const int *in_fds,
    uint32_t in_count
) {
    uint32_t idx = 0;
    for (size_t i = 0; i < num_offsets && idx < in_count; i++) {
        uint64_t off = offsets[i];
        if (off + sizeof(struct l_binder_fd_object) > data_size) continue;
        struct l_binder_fd_object *fobj = (struct l_binder_fd_object *)(data + off);
        if (fobj->hdr.type == L_BINDER_TYPE_FD) {
            fobj->fd = (uint32_t)in_fds[idx++];
        }
    }
}

int64_t binder_ioctl(int fd, uint64_t req, uint64_t arg) {
    uint32_t req32 = (uint32_t)req;
    pthread_mutex_lock(&g_bfd_lock);
    BinderFD *b = find_bfd_locked(fd);
    pthread_mutex_unlock(&g_bfd_lock);
    if (!b) return -9; /* -EBADF */

    if (req32 == L_BINDER_VERSION) {
        if (!arg) return -14;
        struct l_binder_version *v = (struct l_binder_version *)luros_untag_ptr(arg);
        v->protocol_version = L_BINDER_CURRENT_PROTOCOL_VERSION;
        return 0;
    }
    if (req32 == L_BINDER_SET_MAX_THREADS ||
        req32 == L_BINDER_THREAD_EXIT ||
        req32 == L_BINDER_SET_IDLE_TIMEOUT ||
        req32 == L_BINDER_SET_IDLE_PRIORITY) {
        return 0;
    }
    if (req32 == L_BINDER_SET_CONTEXT_MGR || req32 == L_BINDER_SET_CONTEXT_MGR_EXT) {
        BinderWireHdr hdr = { .type = BMSG_SET_CONTEXT_MGR };
        if (req32 == L_BINDER_SET_CONTEXT_MGR_EXT && arg) {
            const struct l_flat_binder_object *obj =
                (const struct l_flat_binder_object *)luros_untag_ptr(arg);
            hdr.target_ptr = obj->binder;
            hdr.cookie = obj->cookie;
        }
        BinderWireHdr ack;
        if (binder_wire_send(fd, &hdr, NULL, NULL, NULL, 0) < 0 ||
            binder_wire_recv(fd, &ack, NULL, 0, NULL, NULL) < 0) {
            return -22;
        }
        return (ack.type == BMSG_OK) ? 0 : -16; /* -EBUSY */
    }

    if (req32 != L_BINDER_WRITE_READ) {
        return -25; /* -ENOTTY */
    }
    if (!arg) return -14;

    struct l_binder_write_read *bwr = (struct l_binder_write_read *)luros_untag_ptr(arg);
    const uint8_t *wbuf = (const uint8_t *)luros_untag_ptr(bwr->write_buffer);
    size_t wpos = 0;

    while (wpos + sizeof(uint32_t) <= bwr->write_size) {
        uint32_t cmd = 0;
        memcpy(&cmd, wbuf + wpos, sizeof(cmd));
        wpos += sizeof(cmd);

        if (cmd == L_BC_TRANSACTION || cmd == L_BC_REPLY) {
            if (wpos + sizeof(struct l_binder_transaction_data) > bwr->write_size) break;
            struct l_binder_transaction_data tr;
            memcpy(&tr, wbuf + wpos, sizeof(tr));
            wpos += sizeof(tr);

            const uint8_t *data = (const uint8_t *)luros_untag_ptr(tr.data.ptr.buffer);
            const uint64_t *offsets = (const uint64_t *)luros_untag_ptr(tr.data.ptr.offsets);
            int pass_fds[BINDER_WIRE_MAX_FDS];
            uint32_t fd_cnt = 0;
            if (tr.offsets_size > 0 && offsets && data) {
                collect_tx_fds(data, (size_t)tr.data_size, offsets,
                               (size_t)(tr.offsets_size / sizeof(uint64_t)), pass_fds, &fd_cnt);
            }

            BinderWireHdr hdr = {
                .type = (cmd == L_BC_TRANSACTION) ? BMSG_TXN : BMSG_REPLY,
                .target_handle = tr.target.handle,
                .code = tr.code,
                .flags = tr.flags,
                .data_size = (uint32_t)tr.data_size,
                .offsets_size = (uint32_t)tr.offsets_size,
                .fd_count = fd_cnt,
            };
            if (binder_wire_send(fd, &hdr, data, offsets, pass_fds, fd_cnt) < 0) {
                return -32; /* -EPIPE */
            }
        } else if (cmd == L_BC_FREE_BUFFER) {
            wpos += 8;
        } else if (cmd == L_BC_INCREFS || cmd == L_BC_ACQUIRE || cmd == L_BC_RELEASE || cmd == L_BC_DECREFS) {
            wpos += 4;
        } else if (cmd == L_BC_INCREFS_DONE || cmd == L_BC_ACQUIRE_DONE) {
            wpos += sizeof(struct l_binder_ptr_cookie);
        } else if (cmd == L_BC_REGISTER_LOOPER || cmd == L_BC_ENTER_LOOPER || cmd == L_BC_EXIT_LOOPER) {
            /* No payload */
        } else {
            break;
        }
    }
    bwr->write_consumed = wpos;

    if (bwr->read_size == 0) {
        return 0;
    }

    uint8_t *rbuf = (uint8_t *)luros_untag_ptr(bwr->read_buffer);
    size_t rpos = (size_t)bwr->read_consumed;
    size_t rcap = (size_t)bwr->read_size;
    if (rpos == 0 && rcap >= 4) {
        uint32_t noop = L_BR_NOOP;
        memcpy(rbuf + rpos, &noop, 4);
        rpos += 4;
    }

    static uint8_t rx_payload[BINDER_WIRE_MAX_PAYLOAD];
    while (rpos < rcap) {
        if (rpos > 4) {
            struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
            if (poll(&pfd, 1, 0) <= 0) break;
        }

        BinderWireHdr hdr;
        int rx_fds[BINDER_WIRE_MAX_FDS];
        uint32_t rx_fd_cnt = 0;
        if (binder_wire_recv(fd, &hdr, rx_payload, sizeof(rx_payload), rx_fds, &rx_fd_cnt) < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            return darwin_errno_to_linux(errno);
        }

        if (hdr.type == BMSG_TXN_COMPLETE) {
            if (rpos + 4 > rcap) break;
            uint32_t cmd = L_BR_TRANSACTION_COMPLETE;
            memcpy(rbuf + rpos, &cmd, 4);
            rpos += 4;
            continue;
        }
        if (hdr.type == BMSG_DEAD_REPLY) {
            if (rpos + 4 > rcap) break;
            uint32_t cmd = L_BR_DEAD_REPLY;
            memcpy(rbuf + rpos, &cmd, 4);
            rpos += 4;
            break;
        }
        if (hdr.type == BMSG_DELIVER_TXN || hdr.type == BMSG_DELIVER_REPLY) {
            size_t need = 4 + sizeof(struct l_binder_transaction_data);
            if (rpos + need > rcap) break;

            size_t total_sz = (size_t)hdr.data_size + (size_t)hdr.offsets_size;
            uint8_t *dst_mem = total_sz > 0 ? alloc_rx_buffer(b, total_sz) : NULL;
            if (total_sz > 0 && !dst_mem) {
                for (uint32_t i = 0; i < rx_fd_cnt; i++) close(rx_fds[i]);
                return -12;
            }
            if (total_sz > 0) {
                memcpy(dst_mem, rx_payload, total_sz);
                if (rx_fd_cnt > 0 && hdr.offsets_size > 0) {
                    patch_rx_fds(
                        dst_mem,
                        hdr.data_size,
                        (const uint64_t *)(dst_mem + hdr.data_size),
                        hdr.offsets_size / sizeof(uint64_t),
                        rx_fds,
                        rx_fd_cnt
                    );
                }
            }

            uint32_t cmd = (hdr.type == BMSG_DELIVER_TXN) ? L_BR_TRANSACTION : L_BR_REPLY;
            struct l_binder_transaction_data tr;
            memset(&tr, 0, sizeof(tr));
            tr.target.ptr = hdr.target_ptr;
            tr.cookie = hdr.cookie;
            tr.code = hdr.code;
            tr.flags = hdr.flags;
            tr.sender_pid = hdr.sender_pid;
            tr.sender_euid = hdr.sender_euid;
            tr.data_size = hdr.data_size;
            tr.offsets_size = hdr.offsets_size;
            if (hdr.data_size > 0) {
                tr.data.ptr.buffer = (uint64_t)(uintptr_t)dst_mem;
            }
            if (hdr.offsets_size > 0) {
                tr.data.ptr.offsets = (uint64_t)(uintptr_t)(dst_mem + hdr.data_size);
            }

            memcpy(rbuf + rpos, &cmd, 4);
            memcpy(rbuf + rpos + 4, &tr, sizeof(tr));
            rpos += need;
            break;
        }
    }

    bwr->read_consumed = rpos;
    return 0;
}
