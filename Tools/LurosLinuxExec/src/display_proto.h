#ifndef LUROS_DISPLAY_PROTO_H
#define LUROS_DISPLAY_PROTO_H
#include <stdint.h>
#define LUROS_DISPLAY_MAGIC 0x4C555244u
#define LUROS_DISPLAY_VERSION 1u
#define LUROS_DISPLAY_FMT_RGBA8888 1u
#define LUROS_DISPLAY_DATA_OFFSET 4096u
#define LUROS_DISPLAY_DEF_WIDTH 540u
#define LUROS_DISPLAY_DEF_HEIGHT 1170u
#define LUROS_DISP_IOCTL_GET_INFO 0x80204C01u
#define LUROS_DISP_IOCTL_PRESENT 0x40044C02u
#define LUROS_TOUCH_DOWN 0u
#define LUROS_TOUCH_MOVE 1u
#define LUROS_TOUCH_UP 2u
#define LUROS_TOUCH_CANCEL 3u
#define L_EV_SYN 0x00
#define L_EV_KEY 0x01
#define L_EV_ABS 0x03
#define L_SYN_REPORT 0
#define L_BTN_TOUCH 0x14a
#define L_ABS_MT_POSITION_X 0x35
#define L_ABS_MT_POSITION_Y 0x36
#define L_ABS_MT_TRACKING_ID 0x39
typedef struct { uint32_t magic; uint32_t version; uint32_t width; uint32_t height; uint32_t stride; uint32_t format; uint32_t active_buf; uint32_t frame_seq; uint32_t fps_x10; uint32_t flags; uint32_t reserved[6]; } LurosDisplayHeader;
typedef struct { uint32_t width; uint32_t height; uint32_t stride; uint32_t format; uint32_t data_offset; uint32_t buf_size; uint64_t total_size; } LurosDisplayInfo;
typedef struct { uint32_t type; int32_t pointer_id; int32_t x; int32_t y; uint64_t timestamp_us; } LurosTouchPacket;
typedef struct { int64_t tv_sec; int64_t tv_usec; uint16_t type; uint16_t code; int32_t value; } LurosInputEvent;
#endif
