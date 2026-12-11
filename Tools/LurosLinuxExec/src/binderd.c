#include "binder_proto.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#define MAX_CLIENTS     64
#define MAX_NODES       256
#define MAX_HANDLES     256
#define MAX_REPLY_STACK 64

typedef struct {
    bool active;
    uint32_t id;
    int owner_client;
    uint64_t local_ptr;
    uint64_t local_cookie;
} BinderNode;

typedef struct {
    bool active;
    uint32_t handle;
    uint32_t node_id;
} HandleEntry;

typedef struct {
    int caller_client;
} ReplyTarget;

typedef struct {
    bool active;
    int id;
    int fd;
    int32_t pid;
    uint32_t uid;
    HandleEntry handles[MAX_HANDLES];
    uint32_t next_handle;
    ReplyTarget reply_stack[MAX_REPLY_STACK];
    int reply_depth;
} BinderClient;

static BinderClient g_clients[MAX_CLIENTS];
static BinderNode g_nodes[MAX_NODES];
static uint32_t g_next_node_id = 1;
static int g_ctx_mgr_client = -1;
static uint64_t g_ctx_mgr_ptr = 0;
static uint64_t g_ctx_mgr_cookie = 0;

static BinderNode *find_or_create_node(int owner_client, uint64_t ptr, uint64_t cookie) {
    for (int i = 0; i < MAX_NODES; i++) {
        if (g_nodes[i].active &&
            g_nodes[i].owner_client == owner_client &&
            g_nodes[i].local_ptr == ptr) {
            return &g_nodes[i];
        }
    }
    for (int i = 0; i < MAX_NODES; i++) {
        if (!g_nodes[i].active) {
            g_nodes[i].active = true;
            g_nodes[i].id = g_next_node_id++;
            g_nodes[i].owner_client = owner_client;
            g_nodes[i].local_ptr = ptr;
            g_nodes[i].local_cookie = cookie;
            return &g_nodes[i];
        }
    }
    return NULL;
}

static BinderNode *find_node_by_id(uint32_t node_id) {
    for (int i = 0; i < MAX_NODES; i++) {
        if (g_nodes[i].active && g_nodes[i].id == node_id) {
            return &g_nodes[i];
        }
    }
    return NULL;
}

static uint32_t alloc_handle_for_node(BinderClient *dest, uint32_t node_id) {
    for (int i = 0; i < MAX_HANDLES; i++) {
        if (dest->handles[i].active && dest->handles[i].node_id == node_id) {
            return dest->handles[i].handle;
        }
    }
    for (int i = 0; i < MAX_HANDLES; i++) {
        if (!dest->handles[i].active) {
            dest->handles[i].active = true;
            dest->handles[i].handle = dest->next_handle++;
            dest->handles[i].node_id = node_id;
            return dest->handles[i].handle;
        }
    }
    return 0;
}

static BinderNode *resolve_handle(BinderClient *src, uint32_t handle) {
    for (int i = 0; i < MAX_HANDLES; i++) {
        if (src->handles[i].active && src->handles[i].handle == handle) {
            return find_node_by_id(src->handles[i].node_id);
        }
    }
    return NULL;
}

static void marshal_objects(
    BinderClient *src,
    BinderClient *dest,
    uint8_t *data,
    uint32_t data_size,
    const uint64_t *offsets,
    uint32_t num_offsets
) {
    for (uint32_t i = 0; i < num_offsets; i++) {
        uint64_t off = offsets[i];
        if (off + sizeof(struct l_flat_binder_object) > data_size) continue;
        struct l_flat_binder_object *obj = (struct l_flat_binder_object *)(data + off);
        uint32_t t = obj->hdr.type;
        if (t == L_BINDER_TYPE_BINDER || t == L_BINDER_TYPE_WEAK_BINDER) {
            BinderNode *node = find_or_create_node(src->id, obj->binder, obj->cookie);
            if (!node) continue;
            if (dest->id == src->id) {
                continue;
            }
            uint32_t h = alloc_handle_for_node(dest, node->id);
            obj->hdr.type = (t == L_BINDER_TYPE_BINDER) ? L_BINDER_TYPE_HANDLE : L_BINDER_TYPE_WEAK_HANDLE;
            obj->handle = h;
            obj->cookie = 0;
        } else if (t == L_BINDER_TYPE_HANDLE || t == L_BINDER_TYPE_WEAK_HANDLE) {
            BinderNode *node = resolve_handle(src, obj->handle);
            if (!node) continue;
            if (node->owner_client == dest->id) {
                obj->hdr.type = (t == L_BINDER_TYPE_HANDLE) ? L_BINDER_TYPE_BINDER : L_BINDER_TYPE_WEAK_BINDER;
                obj->binder = node->local_ptr;
                obj->cookie = node->local_cookie;
            } else {
                uint32_t h = alloc_handle_for_node(dest, node->id);
                obj->handle = h;
            }
        }
    }
}

static void drop_client(int kq, BinderClient *c) {
    struct kevent kev;
    EV_SET(&kev, c->fd, EVFILT_READ, EV_DELETE, 0, 0, NULL);
    kevent(kq, &kev, 1, NULL, 0, NULL);
    close(c->fd);
    if (g_ctx_mgr_client == c->id) {
        g_ctx_mgr_client = -1;
        g_ctx_mgr_ptr = 0;
        g_ctx_mgr_cookie = 0;
    }
    for (int i = 0; i < MAX_NODES; i++) {
        if (g_nodes[i].active && g_nodes[i].owner_client == c->id) {
            g_nodes[i].active = false;
        }
    }
    memset(c, 0, sizeof(*c));
}

static void handle_client_msg(int kq, BinderClient *src) {
    static uint8_t payload[BINDER_WIRE_MAX_PAYLOAD];
    BinderWireHdr hdr;
    int in_fds[BINDER_WIRE_MAX_FDS];
    uint32_t in_fd_count = 0;

    if (binder_wire_recv(src->fd, &hdr, payload, sizeof(payload), in_fds, &in_fd_count) < 0) {
        drop_client(kq, src);
        return;
    }

    switch (hdr.type) {
    case BMSG_HELLO: {
        src->pid = hdr.sender_pid;
        src->uid = hdr.sender_euid;
        BinderWireHdr ack = { .type = BMSG_OK };
        binder_wire_send(src->fd, &ack, NULL, NULL, NULL, 0);
        break;
    }
    case BMSG_SET_CONTEXT_MGR: {
        if (g_ctx_mgr_client >= 0 && g_ctx_mgr_client != src->id) {
            BinderWireHdr err = { .type = BMSG_ERR };
            binder_wire_send(src->fd, &err, NULL, NULL, NULL, 0);
        } else {
            g_ctx_mgr_client = src->id;
            g_ctx_mgr_ptr = hdr.target_ptr;
            g_ctx_mgr_cookie = hdr.cookie;
            BinderWireHdr ack = { .type = BMSG_OK };
            binder_wire_send(src->fd, &ack, NULL, NULL, NULL, 0);
        }
        break;
    }
    case BMSG_TXN: {
        BinderClient *dest = NULL;
        uint64_t dest_ptr = 0;
        uint64_t dest_cookie = 0;
        if (hdr.target_handle == 0) {
            if (g_ctx_mgr_client >= 0 && g_clients[g_ctx_mgr_client].active) {
                dest = &g_clients[g_ctx_mgr_client];
                dest_ptr = g_ctx_mgr_ptr;
                dest_cookie = g_ctx_mgr_cookie;
            }
        } else {
            BinderNode *node = resolve_handle(src, hdr.target_handle);
            if (node && node->owner_client >= 0 && g_clients[node->owner_client].active) {
                dest = &g_clients[node->owner_client];
                dest_ptr = node->local_ptr;
                dest_cookie = node->local_cookie;
            }
        }

        if (!dest) {
            for (uint32_t i = 0; i < in_fd_count; i++) close(in_fds[i]);
            BinderWireHdr dead = { .type = BMSG_DEAD_REPLY };
            binder_wire_send(src->fd, &dead, NULL, NULL, NULL, 0);
            break;
        }

        uint8_t *data = payload;
        uint64_t *offsets = (uint64_t *)(payload + hdr.data_size);
        uint32_t num_offsets = hdr.offsets_size / (uint32_t)sizeof(uint64_t);
        marshal_objects(src, dest, data, hdr.data_size, offsets, num_offsets);

        if (!(hdr.flags & L_TF_ONE_WAY)) {
            if (dest->reply_depth < MAX_REPLY_STACK) {
                dest->reply_stack[dest->reply_depth++].caller_client = src->id;
            }
        }

        BinderWireHdr complete = { .type = BMSG_TXN_COMPLETE };
        binder_wire_send(src->fd, &complete, NULL, NULL, NULL, 0);

        BinderWireHdr deliv = {
            .type = BMSG_DELIVER_TXN,
            .target_ptr = dest_ptr,
            .cookie = dest_cookie,
            .code = hdr.code,
            .flags = hdr.flags,
            .sender_pid = src->pid,
            .sender_euid = src->uid,
            .data_size = hdr.data_size,
            .offsets_size = hdr.offsets_size,
            .fd_count = in_fd_count,
        };
        binder_wire_send(dest->fd, &deliv, data, offsets, in_fds, in_fd_count);
        for (uint32_t i = 0; i < in_fd_count; i++) close(in_fds[i]);
        break;
    }
    case BMSG_REPLY: {
        BinderClient *caller = NULL;
        if (src->reply_depth > 0) {
            int cid = src->reply_stack[--src->reply_depth].caller_client;
            if (cid >= 0 && cid < MAX_CLIENTS && g_clients[cid].active) {
                caller = &g_clients[cid];
            }
        }
        if (!caller) {
            for (uint32_t i = 0; i < in_fd_count; i++) close(in_fds[i]);
            BinderWireHdr dead = { .type = BMSG_DEAD_REPLY };
            binder_wire_send(src->fd, &dead, NULL, NULL, NULL, 0);
            break;
        }

        uint8_t *data = payload;
        uint64_t *offsets = (uint64_t *)(payload + hdr.data_size);
        uint32_t num_offsets = hdr.offsets_size / (uint32_t)sizeof(uint64_t);
        marshal_objects(src, caller, data, hdr.data_size, offsets, num_offsets);

        BinderWireHdr complete = { .type = BMSG_TXN_COMPLETE };
        binder_wire_send(src->fd, &complete, NULL, NULL, NULL, 0);

        BinderWireHdr deliv = {
            .type = BMSG_DELIVER_REPLY,
            .code = hdr.code,
            .flags = hdr.flags,
            .sender_pid = src->pid,
            .sender_euid = src->uid,
            .data_size = hdr.data_size,
            .offsets_size = hdr.offsets_size,
            .fd_count = in_fd_count,
        };
        binder_wire_send(caller->fd, &deliv, data, offsets, in_fds, in_fd_count);
        for (uint32_t i = 0; i < in_fd_count; i++) close(in_fds[i]);
        break;
    }
    default:
        for (uint32_t i = 0; i < in_fd_count; i++) close(in_fds[i]);
        break;
    }
}

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);

    const char *sock_path = getenv("LUROS_BINDER_SOCK");
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--socket") == 0 && i + 1 < argc) {
            sock_path = argv[++i];
        }
    }
    char default_sock[PATH_MAX];
    if (!sock_path || !sock_path[0]) {
        const char *tmp = getenv("TMPDIR");
        if (!tmp || !tmp[0]) tmp = "/tmp";
        snprintf(default_sock, sizeof(default_sock), "%s/luros-binder.sock", tmp);
        sock_path = default_sock;
    }

    struct sockaddr_un sun;
    binder_fill_sockaddr(sock_path, &sun);

    unlink(sun.sun_path);
    int listen_fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (listen_fd < 0) {
        perror("luros-binderd socket");
        return 1;
    }
    if (bind(listen_fd, (struct sockaddr *)&sun, sun.sun_len) < 0) {
        perror("luros-binderd bind/listen");
        close(listen_fd);
        return 1;
    }
    chmod(sun.sun_path, 0666);
    if (listen(listen_fd, 32) < 0) {
        perror("luros-binderd bind/listen");
        close(listen_fd);
        return 1;
    }

    int kq = kqueue();
    if (kq < 0) {
        perror("luros-binderd kqueue");
        close(listen_fd);
        return 1;
    }

    struct kevent ev;
    EV_SET(&ev, listen_fd, EVFILT_READ, EV_ADD | EV_ENABLE, 0, 0, NULL);
    kevent(kq, &ev, 1, NULL, 0, NULL);

    struct kevent events[32];
    while (1) {
        int n = kevent(kq, NULL, 0, events, 32, NULL);
        if (n < 0) {
            if (errno == EINTR) continue;
            break;
        }
        for (int i = 0; i < n; i++) {
            int fd = (int)events[i].ident;
            if (fd == listen_fd) {
                int cfd = accept(listen_fd, NULL, NULL);
                if (cfd < 0) continue;
                int one = 1;
                setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
                BinderClient *slot = NULL;
                int slot_idx = -1;
                for (int k = 0; k < MAX_CLIENTS; k++) {
                    if (!g_clients[k].active) {
                        slot = &g_clients[k];
                        slot_idx = k;
                        break;
                    }
                }
                if (!slot) {
                    close(cfd);
                    continue;
                }
                memset(slot, 0, sizeof(*slot));
                slot->active = true;
                slot->id = slot_idx;
                slot->fd = cfd;
                slot->next_handle = 1;

                struct kevent cev;
                EV_SET(&cev, cfd, EVFILT_READ, EV_ADD | EV_ENABLE, 0, 0, slot);
                kevent(kq, &cev, 1, NULL, 0, NULL);
            } else {
                BinderClient *c = (BinderClient *)events[i].udata;
                if (c && c->active) {
                    handle_client_msg(kq, c);
                }
            }
        }
    }

    close(kq);
    close(listen_fd);
    return 0;
}
