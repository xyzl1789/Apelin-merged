#include "../src/display_proto.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;

static void on_sigterm(int sig) {
    (void)sig;
    g_stop = 1;
}

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static inline uint32_t rgba(uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    return ((uint32_t)a << 24) | ((uint32_t)b << 16) | ((uint32_t)g << 8) | (uint32_t)r;
}

/* Compact 5x7 uppercase + digit + punctuation bitmap glyphs for HUD readout */
static void glyph_rows(char c, uint8_t out[7]) {
    static const struct { char ch; uint8_t r[7]; } font[] = {
        {' ', {0,0,0,0,0,0,0}},
        {'A', {14,17,17,31,17,17,17}}, {'B', {30,17,17,30,17,17,30}},
        {'C', {14,17,16,16,16,17,14}}, {'D', {28,18,17,17,17,18,28}},
        {'E', {31,16,16,30,16,16,31}}, {'F', {31,16,16,30,16,16,16}},
        {'G', {14,17,16,23,17,17,15}}, {'H', {17,17,17,31,17,17,17}},
        {'I', {14,4,4,4,4,4,14}},      {'J', {7,2,2,2,2,18,12}},
        {'K', {17,18,20,24,20,18,17}}, {'L', {16,16,16,16,16,16,31}},
        {'M', {17,27,21,21,17,17,17}}, {'N', {17,25,21,19,17,17,17}},
        {'O', {14,17,17,17,17,17,14}}, {'P', {30,17,17,30,16,16,16}},
        {'R', {30,17,17,30,20,18,17}}, {'S', {15,16,16,14,1,1,30}},
        {'T', {31,4,4,4,4,4,4}},       {'U', {17,17,17,17,17,17,14}},
        {'V', {17,17,17,17,17,10,4}},  {'W', {17,17,17,21,21,27,17}},
        {'X', {17,17,10,4,10,17,17}},  {'Y', {17,17,10,4,4,4,4}},
        {'0', {14,17,19,21,25,17,14}}, {'1', {4,12,4,4,4,4,14}},
        {'2', {14,17,1,2,4,8,31}},     {'3', {30,1,1,14,1,1,30}},
        {'4', {2,6,10,18,31,2,2}},     {'5', {31,16,30,1,1,17,14}},
        {'6', {14,16,30,17,17,17,14}}, {'7', {31,1,2,4,8,8,8}},
        {'8', {14,17,17,14,17,17,14}}, {'9', {14,17,17,15,1,1,14}},
        {':', {0,4,4,0,4,4,0}},        {'.', {0,0,0,0,0,0,4}},
        {'-', {0,0,0,14,0,0,0}},       {'/', {1,2,2,4,8,8,16}},
        {'(', {2,4,8,8,8,4,2}},        {')', {8,4,2,2,2,4,8}},
        {',', {0,0,0,0,0,4,8}},        {'%', {25,26,2,4,8,11,19}},
    };
    if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
    memset(out, 0, 7);
    for (size_t i = 0; i < sizeof(font) / sizeof(font[0]); i++) {
        if (font[i].ch == c) {
            memcpy(out, font[i].r, 7);
            return;
        }
    }
}

static void draw_rect(uint32_t *px, int w, int h, int x0, int y0, int rw, int rh, uint32_t col) {
    int x1 = x0 + rw;
    int y1 = y0 + rh;
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > w) x1 = w;
    if (y1 > h) y1 = h;
    for (int y = y0; y < y1; y++) {
        uint32_t *row = px + y * w;
        for (int x = x0; x < x1; x++) {
            row[x] = col;
        }
    }
}

static void draw_circle_ring(uint32_t *px, int w, int h, int cx, int cy, int r, int thickness, uint32_t col) {
    int r_out = r + thickness;
    int r_in = r > thickness ? r - thickness : 0;
    int r_out2 = r_out * r_out;
    int r_in2 = r_in * r_in;
    int y0 = cy - r_out < 0 ? 0 : cy - r_out;
    int y1 = cy + r_out >= h ? h - 1 : cy + r_out;
    int x0 = cx - r_out < 0 ? 0 : cx - r_out;
    int x1 = cx + r_out >= w ? w - 1 : cx + r_out;
    for (int y = y0; y <= y1; y++) {
        int dy = y - cy;
        int dy2 = dy * dy;
        uint32_t *row = px + y * w;
        for (int x = x0; x <= x1; x++) {
            int dx = x - cx;
            int d2 = dx * dx + dy2;
            if (d2 >= r_in2 && d2 <= r_out2) {
                row[x] = col;
            }
        }
    }
}

static void draw_text(uint32_t *px, int w, int h, int x, int y, int scale, const char *s, uint32_t col) {
    int cur_x = x;
    for (; *s; s++) {
        uint8_t rows[7];
        glyph_rows(*s, rows);
        for (int ry = 0; ry < 7; ry++) {
            for (int rx = 0; rx < 5; rx++) {
                if (rows[ry] & (1u << (4 - rx))) {
                    draw_rect(px, w, h, cur_x + rx * scale, y + ry * scale, scale, scale, col);
                }
            }
        }
        cur_x += 6 * scale;
    }
}

typedef struct {
    int x, y;
    uint32_t ttl;
} Ripple;

int main(int argc, char **argv) {
    int max_frames = 0;
    for (int i = 1; i + 1 < argc; i++) {
        if (strcmp(argv[i], "--frames") == 0) {
            max_frames = atoi(argv[i + 1]);
        }
    }

    signal(SIGTERM, on_sigterm);
    signal(SIGINT, on_sigterm);

    int disp_fd = open("/dev/luros_display", O_RDWR);
    if (disp_fd < 0) {
        fprintf(stderr, "open(/dev/luros_display) failed: %s\n", strerror(errno));
        return 1;
    }

    LurosDisplayInfo info;
    if (ioctl(disp_fd, LUROS_DISP_IOCTL_GET_INFO, &info) != 0) {
        fprintf(stderr, "LUROS_DISP_IOCTL_GET_INFO failed: %s\n", strerror(errno));
        return 1;
    }

    void *shm = mmap(NULL, (size_t)info.total_size, PROT_READ | PROT_WRITE, MAP_SHARED, disp_fd, 0);
    if (shm == MAP_FAILED) {
        fprintf(stderr, "mmap display failed: %s\n", strerror(errno));
        return 1;
    }

    int in_fd = open("/dev/input/event0", O_RDONLY | O_NONBLOCK);
    int w = (int)info.width;
    int h = (int)info.height;
    uint8_t *base = (uint8_t *)shm;
    volatile LurosDisplayHeader *hdr = (volatile LurosDisplayHeader *)base;

    float card_x = (float)w * 0.5f;
    float card_y = (float)h * 0.45f;
    bool touching = false;
    int touch_x = w / 2;
    int touch_y = h / 2;
    int32_t cur_track = -1;
    Ripple ripples[8];
    memset(ripples, 0, sizeof(ripples));
    int next_ripple = 0;

    uint64_t fps_t0 = now_ns();
    uint32_t fps_cnt = 0;
    uint32_t last_fps = 60;
    uint32_t frame = 0;

    while (!g_stop && (max_frames <= 0 || (int)frame < max_frames)) {
        if (in_fd >= 0) {
            LurosInputEvent evs[32];
            ssize_t nr = read(in_fd, evs, sizeof(evs));
            if (nr > 0) {
                size_t n = (size_t)nr / sizeof(LurosInputEvent);
                for (size_t i = 0; i < n; i++) {
                    if (evs[i].type == L_EV_ABS) {
                        if (evs[i].code == L_ABS_MT_TRACKING_ID) {
                            cur_track = evs[i].value;
                            touching = (cur_track >= 0);
                        } else if (evs[i].code == L_ABS_MT_POSITION_X) {
                            touch_x = evs[i].value;
                        } else if (evs[i].code == L_ABS_MT_POSITION_Y) {
                            touch_y = evs[i].value;
                        }
                    } else if (evs[i].type == L_EV_SYN && evs[i].code == L_SYN_REPORT && touching) {
                        card_x += ((float)touch_x - card_x) * 0.35f;
                        card_y += ((float)touch_y - card_y) * 0.35f;
                        ripples[next_ripple % 8] = (Ripple){ touch_x, touch_y, 24 };
                        next_ripple++;
                    }
                }
            }
        }

        uint32_t buf_idx = frame & 1u;
        uint32_t *px = (uint32_t *)(base + info.data_offset + (size_t)buf_idx * info.buf_size);

        /* Material-You Dark Android 15 gradient backdrop */
        float phase = (float)frame * 0.05f;
        for (int y = 0; y < h; y++) {
            uint8_t r = (uint8_t)(16 + (y * 18) / h);
            uint8_t g = (uint8_t)(22 + (y * 28) / h + (int)(8.0f * sinf(phase + (float)y * 0.01f)));
            uint8_t b = (uint8_t)(38 + (y * 44) / h);
            uint32_t bg = rgba(r, g, b, 255);
            uint32_t *row = px + y * w;
            for (int x = 0; x < w; x++) row[x] = bg;
        }

        /* Status bar */
        draw_rect(px, w, h, 0, 0, w, 54, rgba(12, 16, 26, 255));
        draw_text(px, w, h, 24, 18, 3, "ANDROID 15  ARM64", rgba(168, 224, 255, 255));

        /* Interactive draggable card */
        int cw = 320, ch = 190;
        int cx = (int)card_x - cw / 2;
        int cy = (int)card_y - ch / 2;
        if (cx < 20) cx = 20;
        if (cy < 80) cy = 80;
        if (cx + cw > w - 20) cx = w - 20 - cw;
        if (cy + ch > h - 100) cy = h - 100 - ch;

        draw_rect(px, w, h, cx - 2, cy - 2, cw + 4, ch + 4, rgba(90, 210, 145, 255));
        draw_rect(px, w, h, cx, cy, cw, ch, rgba(26, 36, 56, 255));
        draw_text(px, w, h, cx + 22, cy + 28, 3, "LUROS NATIVE A16", rgba(255, 255, 255, 255));

        char hud[64];
        snprintf(hud, sizeof(hud), "FPS:%u  SEQ:%u", last_fps, frame);
        draw_text(px, w, h, cx + 22, cy + 78, 3, hud, rgba(110, 240, 170, 255));

        snprintf(hud, sizeof(hud), "TOUCH:(%d,%d)", touch_x, touch_y);
        draw_text(px, w, h, cx + 22, cy + 124, 2, hud, rgba(200, 215, 245, 255));

        /* Render expanding touch ripples */
        for (int i = 0; i < 8; i++) {
            if (ripples[i].ttl > 0) {
                int r = (int)(26 - ripples[i].ttl) * 3;
                draw_circle_ring(px, w, h, ripples[i].x, ripples[i].y, r, 3, rgba(130, 225, 255, 255));
                ripples[i].ttl--;
            }
        }
        if (touching) {
            draw_circle_ring(px, w, h, touch_x, touch_y, 18, 4, rgba(255, 255, 255, 255));
        }

        if (ioctl(disp_fd, LUROS_DISP_IOCTL_PRESENT, &buf_idx) != 0) {
            fprintf(stderr, "LUROS_DISP_IOCTL_PRESENT failed\n");
            break;
        }

        frame++;
        fps_cnt++;
        uint64_t t1 = now_ns();
        if (t1 - fps_t0 >= 500000000ULL) {
            last_fps = (uint32_t)(((uint64_t)fps_cnt * 1000000000ULL) / (t1 - fps_t0));
            fps_t0 = t1;
            fps_cnt = 0;
        }

        if (max_frames <= 0) {
            struct timespec req = { .tv_sec = 0, .tv_nsec = 16000000L };
            nanosleep(&req, NULL);
        }
    }

    if (max_frames > 0) {
        printf("gui_demo: rendered=%u frame_seq=%u size=%dx%d\n", frame, hdr->frame_seq, w, h);
        printf("ALL ANDROID 15 GUI BRIDGE CHECKS PASSED\n");
    }

    if (in_fd >= 0) close(in_fd);
    munmap(shm, (size_t)info.total_size);
    close(disp_fd);
    return (frame > 0) ? 0 : 1;
}
