#include "display_bridge.h"
#include "display_proto.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define L_EAGAIN 11
#define L_EINVAL 22
#define L_ENOTTY 25
#define L_ENOENT 2

static char g_display_shm_path[PATH_MAX] = {0};
static char g_input_sock_path[PATH_MAX] = {0};

#define MAX_BRIDGE_FDS 16
#define INPUT_EVENT_QUEUE_CAP 64

typedef struct {
    bool active;
    int  fd;
    LurosDisplayHeader *hdr;
    size_t mapped_len;
    uint64_t last_fps_ns;
    uint32_t fps_frames;
} DisplayFdSlot;

typedef struct {
    bool active;
    int  fd;
    LurosInputEvent queue[INPUT_EVENT_QUEUE_CAP];
    size_t q_head;
    size_t q_tail;
} InputFdSlot;

static pthread_mutex_t g_bridge_lock = PTHREAD_MUTEX_INITIALIZER;
static DisplayFdSlot g_disp_slots[MAX_BRIDGE_FDS];
static InputFdSlot g_in_slots[MAX_BRIDGE_FDS];

static uint64_t monotonic_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static inline void *untag_ptr_local(uint64_t p) {
    if ((p & (1ULL << 55)) == 0) {
        return (void *)(uintptr_t)(p & 0x00FFFFFFFFFFFFFFULL);
    }
    return (void *)(uintptr_t)p;
}

void display_bridge_init(const char *shm_path, const char *input_sock_path) {
    const char *env_shm = shm_path && shm_path[0] ? shm_path : getenv("LUROS_DISPLAY_SHM");
    const char *env_in = input_sock_path && input_sock_path[0] ? input_sock_path : getenv("LUROS_INPUT_SOCK");
    if (env_shm && env_shm[0]) {
        snprintf(g_display_shm_path, sizeof(g_display_shm_path), "%s", env_shm);
        setenv("LUROS_DISPLAY_SHM", g_display_shm_path, 1);
    }
    if (env_in && env_in[0]) {
        snprintf(g_input_sock_path, sizeof(g_input_sock_path), "%s", env_in);
        setenv("LUROS_INPUT_SOCK", g_input_sock_path, 1);
    }
}

bool display_bridge_is_device_path(const char *gpath) {
    if (!gpath) return false;
    return strcmp(gpath, "/dev/luros_display") == 0 || strcmp(gpath, "/dev/input/event0") == 0;
}

static int open_display_fd(int darwin_flags) {
    if (!g_display_shm_path[0]) {
        snprintf(g_display_shm_path, sizeof(g_display_shm_path), "/tmp/luros_display.shm");
    }
    int oflags = (darwin_flags & O_CLOEXEC) | O_RDWR | O_CREAT;
    int fd = open(g_display_shm_path, oflags, 0644);
    if (fd < 0) return -1;

    uint32_t w = LUROS_DISPLAY_DEF_WIDTH;
    uint32_t h = LUROS_DISPLAY_DEF_HEIGHT;
    uint32_t stride = w * 4u;
    size_t buf_sz = (size_t)stride * (size_t)h;
    size_t total_sz = LUROS_DISPLAY_DATA_OFFSET + buf_sz * 2u;

    struct stat st;
    if (fstat(fd, &st) == 0 && (size_t)st.st_size < total_sz) {
        if (ftruncate(fd, (off_t)total_sz) != 0) {
            close(fd);
            return -1;
        }
    }

    void *m = mmap(NULL, LUROS_DISPLAY_DATA_OFFSET, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) {
        close(fd);
        return -1;
    }
    LurosDisplayHeader *hdr = (LurosDisplayHeader *)m;
    if (hdr->magic != LUROS_DISPLAY_MAGIC || hdr->version != LUROS_DISPLAY_VERSION ||
        hdr->width == 0 || hdr->height == 0 || hdr->stride == 0) {
        memset(hdr, 0, sizeof(*hdr));
        hdr->magic = LUROS_DISPLAY_MAGIC;
        hdr->version = LUROS_DISPLAY_VERSION;
        hdr->width = w;
        hdr->height = h;
        hdr->stride = stride;
        hdr->format = LUROS_DISPLAY_FMT_RGBA8888;
        hdr->active_buf = 0;
        hdr->frame_seq = 0;
        hdr->fps_x10 = 0;
        __sync_synchronize();
    }

    pthread_mutex_lock(&g_bridge_lock);
    DisplayFdSlot *slot = NULL;
    for (int i = 0; i < MAX_BRIDGE_FDS; i++) {
        if (!g_disp_slots[i].active) {
            slot = &g_disp_slots[i];
            break;
        }
    }
    if (!slot) {
        pthread_mutex_unlock(&g_bridge_lock);
        munmap(m, LUROS_DISPLAY_DATA_OFFSET);
        close(fd);
        errno = EMFILE;
        return -1;
    }
    slot->active = true;
    slot->fd = fd;
    slot->hdr = hdr;
    slot->mapped_len = LUROS_DISPLAY_DATA_OFFSET;
    slot->last_fps_ns = monotonic_ns();
    slot->fps_frames = 0;
    pthread_mutex_unlock(&g_bridge_lock);
    return fd;
}

static int open_input_fd(int darwin_flags) {
    if (!g_input_sock_path[0]) {
        snprintf(g_input_sock_path, sizeof(g_input_sock_path), "/tmp/luros_input.sock");
    }
    bool is_udp = strncmp(g_input_sock_path, "udp:", 4) == 0;
    int fd = socket(is_udp ? AF_INET : AF_UNIX, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    if (darwin_flags & O_CLOEXEC) fcntl(fd, F_SETFD, FD_CLOEXEC);
    if (darwin_flags & O_NONBLOCK) fcntl(fd, F_SETFL, O_NONBLOCK);

    if (is_udp) {
        const char *spec = g_input_sock_path + 4;
        const char *colon = strrchr(spec, ':');
        uint16_t port = colon ? (uint16_t)atoi(colon + 1) : 15556u;
        int yes = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
        struct sockaddr_in in4;
        memset(&in4, 0, sizeof(in4));
        in4.sin_len = sizeof(in4);
        in4.sin_family = AF_INET;
        in4.sin_port = htons(port);
        in4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        if (bind(fd, (struct sockaddr *)&in4, sizeof(in4)) != 0) {
            int err = errno;
            close(fd);
            errno = err;
            return -1;
        }
    } else {
        struct sockaddr_un addr;
        memset(&addr, 0, sizeof(addr));
        addr.sun_family = AF_UNIX;
        if (strlen(g_input_sock_path) >= sizeof(addr.sun_path)) {
            close(fd);
            errno = ENAMETOOLONG;
            return -1;
        }
        unlink(g_input_sock_path);
        snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", g_input_sock_path);
        if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
            int err = errno;
            close(fd);
            errno = err;
            return -1;
        }
        chmod(g_input_sock_path, 0666);
    }

    pthread_mutex_lock(&g_bridge_lock);
    InputFdSlot *slot = NULL;
    for (int i = 0; i < MAX_BRIDGE_FDS; i++) {
        if (!g_in_slots[i].active) {
            slot = &g_in_slots[i];
            break;
        }
    }
    if (!slot) {
        pthread_mutex_unlock(&g_bridge_lock);
        close(fd);
        errno = EMFILE;
        return -1;
    }
    slot->active = true;
    slot->fd = fd;
    slot->q_head = 0;
    slot->q_tail = 0;
    pthread_mutex_unlock(&g_bridge_lock);
    return fd;
}

int display_bridge_open_device(const char *gpath, int darwin_flags) {
    if (!gpath) {
        errno = ENOENT;
        return -1;
    }
    if (strcmp(gpath, "/dev/luros_display") == 0) {
        return open_display_fd(darwin_flags);
    }
    if (strcmp(gpath, "/dev/input/event0") == 0) {
        return open_input_fd(darwin_flags);
    }
    errno = ENOENT;
    return -1;
}

bool display_bridge_is_display_fd(int fd) {
    if (fd < 0) return false;
    pthread_mutex_lock(&g_bridge_lock);
    for (int i = 0; i < MAX_BRIDGE_FDS; i++) {
        if (g_disp_slots[i].active && g_disp_slots[i].fd == fd) {
            pthread_mutex_unlock(&g_bridge_lock);
            return true;
        }
    }
    pthread_mutex_unlock(&g_bridge_lock);
    return false;
}

bool display_bridge_is_input_fd(int fd) {
    if (fd < 0) return false;
    pthread_mutex_lock(&g_bridge_lock);
    for (int i = 0; i < MAX_BRIDGE_FDS; i++) {
        if (g_in_slots[i].active && g_in_slots[i].fd == fd) {
            pthread_mutex_unlock(&g_bridge_lock);
            return true;
        }
    }
    pthread_mutex_unlock(&g_bridge_lock);
    return false;
}

void display_bridge_close_fd(int fd) {
    if (fd < 0) return;
    pthread_mutex_lock(&g_bridge_lock);
    for (int i = 0; i < MAX_BRIDGE_FDS; i++) {
        if (g_disp_slots[i].active && g_disp_slots[i].fd == fd) {
            if (g_disp_slots[i].hdr) {
                munmap(g_disp_slots[i].hdr, g_disp_slots[i].mapped_len);
            }
            g_disp_slots[i].active = false;
            g_disp_slots[i].fd = -1;
            g_disp_slots[i].hdr = NULL;
        }
        if (g_in_slots[i].active && g_in_slots[i].fd == fd) {
            g_in_slots[i].active = false;
            g_in_slots[i].fd = -1;
            g_in_slots[i].q_head = 0;
            g_in_slots[i].q_tail = 0;
        }
    }
    pthread_mutex_unlock(&g_bridge_lock);
}

int64_t display_bridge_ioctl(int fd, uint64_t req, uint64_t arg) {
    pthread_mutex_lock(&g_bridge_lock);
    DisplayFdSlot *slot = NULL;
    for (int i = 0; i < MAX_BRIDGE_FDS; i++) {
        if (g_disp_slots[i].active && g_disp_slots[i].fd == fd) {
            slot = &g_disp_slots[i];
            break;
        }
    }
    if (!slot || !slot->hdr) {
        pthread_mutex_unlock(&g_bridge_lock);
        return -L_ENOTTY;
    }

    uint32_t req32 = (uint32_t)req;
    if (req32 == LUROS_DISP_IOCTL_GET_INFO) {
        if (!arg) {
            pthread_mutex_unlock(&g_bridge_lock);
            return -L_EINVAL;
        }
        LurosDisplayInfo *out = (LurosDisplayInfo *)untag_ptr_local(arg);
        uint32_t buf_sz = slot->hdr->stride * slot->hdr->height;
        out->width = slot->hdr->width;
        out->height = slot->hdr->height;
        out->stride = slot->hdr->stride;
        out->format = slot->hdr->format;
        out->data_offset = LUROS_DISPLAY_DATA_OFFSET;
        out->buf_size = buf_sz;
        out->total_size = (uint64_t)LUROS_DISPLAY_DATA_OFFSET + (uint64_t)buf_sz * 2ULL;
        pthread_mutex_unlock(&g_bridge_lock);
        return 0;
    }

    if (req32 == LUROS_DISP_IOCTL_PRESENT) {
        uint32_t buf_idx = arg ? (*(uint32_t *)untag_ptr_local(arg) & 1u) : 0u;
        slot->hdr->active_buf = buf_idx;
        slot->fps_frames++;
        uint64_t now = monotonic_ns();
        uint64_t dt = now - slot->last_fps_ns;
        if (dt >= 500000000ULL) {
            uint64_t fps_x10 = ((uint64_t)slot->fps_frames * 10000000000ULL) / dt;
            slot->hdr->fps_x10 = (uint32_t)fps_x10;
            slot->last_fps_ns = now;
            slot->fps_frames = 0;
        }
        __sync_synchronize();
        __sync_add_and_fetch(&slot->hdr->frame_seq, 1u);
        pthread_mutex_unlock(&g_bridge_lock);
        return 0;
    }

    pthread_mutex_unlock(&g_bridge_lock);
    return -L_ENOTTY;
}

static void enqueue_ev(InputFdSlot *slot, int64_t sec, int64_t usec, uint16_t type, uint16_t code, int32_t val) {
    size_t next = (slot->q_tail + 1u) % INPUT_EVENT_QUEUE_CAP;
    if (next == slot->q_head) return;
    slot->queue[slot->q_tail] = (LurosInputEvent){
        .tv_sec = sec,
        .tv_usec = usec,
        .type = type,
        .code = code,
        .value = val,
    };
    slot->q_tail = next;
}

int64_t display_bridge_read_input(int fd, void *buf, size_t count) {
    if (!buf || count < sizeof(LurosInputEvent)) {
        return -L_EINVAL;
    }

    pthread_mutex_lock(&g_bridge_lock);
    InputFdSlot *slot = NULL;
    for (int i = 0; i < MAX_BRIDGE_FDS; i++) {
        if (g_in_slots[i].active && g_in_slots[i].fd == fd) {
            slot = &g_in_slots[i];
            break;
        }
    }
    if (!slot) {
        pthread_mutex_unlock(&g_bridge_lock);
        return -L_EINVAL;
    }

    while (slot->q_head == slot->q_tail) {
        pthread_mutex_unlock(&g_bridge_lock);
        LurosTouchPacket pkt;
        ssize_t n = recv(fd, &pkt, sizeof(pkt), 0);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) return -L_EAGAIN;
            if (errno == EINTR) {
                pthread_mutex_lock(&g_bridge_lock);
                continue;
            }
            return -L_EINVAL;
        }
        if ((size_t)n < sizeof(pkt)) {
            pthread_mutex_lock(&g_bridge_lock);
            continue;
        }
        int64_t sec = (int64_t)(pkt.timestamp_us / 1000000ULL);
        int64_t usec = (int64_t)(pkt.timestamp_us % 1000000ULL);
        pthread_mutex_lock(&g_bridge_lock);
        if (!slot->active || slot->fd != fd) {
            pthread_mutex_unlock(&g_bridge_lock);
            return -L_EINVAL;
        }
        if (pkt.type == LUROS_TOUCH_DOWN) {
            enqueue_ev(slot, sec, usec, L_EV_ABS, L_ABS_MT_TRACKING_ID, pkt.pointer_id);
            enqueue_ev(slot, sec, usec, L_EV_ABS, L_ABS_MT_POSITION_X, pkt.x);
            enqueue_ev(slot, sec, usec, L_EV_ABS, L_ABS_MT_POSITION_Y, pkt.y);
            enqueue_ev(slot, sec, usec, L_EV_KEY, L_BTN_TOUCH, 1);
            enqueue_ev(slot, sec, usec, L_EV_SYN, L_SYN_REPORT, 0);
        } else if (pkt.type == LUROS_TOUCH_MOVE) {
            enqueue_ev(slot, sec, usec, L_EV_ABS, L_ABS_MT_TRACKING_ID, pkt.pointer_id);
            enqueue_ev(slot, sec, usec, L_EV_ABS, L_ABS_MT_POSITION_X, pkt.x);
            enqueue_ev(slot, sec, usec, L_EV_ABS, L_ABS_MT_POSITION_Y, pkt.y);
            enqueue_ev(slot, sec, usec, L_EV_SYN, L_SYN_REPORT, 0);
        } else {
            enqueue_ev(slot, sec, usec, L_EV_ABS, L_ABS_MT_TRACKING_ID, -1);
            enqueue_ev(slot, sec, usec, L_EV_KEY, L_BTN_TOUCH, 0);
            enqueue_ev(slot, sec, usec, L_EV_SYN, L_SYN_REPORT, 0);
        }
    }

    size_t written = 0;
    uint8_t *out = (uint8_t *)buf;
    while (slot->q_head != slot->q_tail && written + sizeof(LurosInputEvent) <= count) {
        memcpy(out + written, &slot->queue[slot->q_head], sizeof(LurosInputEvent));
        slot->q_head = (slot->q_head + 1u) % INPUT_EVENT_QUEUE_CAP;
        written += sizeof(LurosInputEvent);
    }
    pthread_mutex_unlock(&g_bridge_lock);
    return (int64_t)written;
}
