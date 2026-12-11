#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int read_whole(const char *path, char *buf, size_t cap, ssize_t *out_len) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    size_t off = 0;
    while (off + 1 < cap) {
        ssize_t n = read(fd, buf + off, cap - 1 - off);
        if (n < 0) {
            close(fd);
            return -1;
        }
        if (n == 0) break;
        off += (size_t)n;
    }
    close(fd);
    buf[off] = '\0';
    if (out_len) *out_len = (ssize_t)off;
    return 0;
}

int main(int argc, char **argv) {
    (void)argc;
    (void)argv;

    /* 1. Read file from --sysroot */
    char prop[512];
    ssize_t plen = 0;
    if (read_whole("/system/etc/build.prop", prop, sizeof(prop), &plen) != 0) {
        fprintf(stderr, "open /system/etc/build.prop failed: errno=%d\n", errno);
        return 1;
    }
    printf("build.prop (%zd bytes): %s", plen, prop);
    if (strstr(prop, "ro.product.cpu.abi=arm64-v8a") == NULL) {
        fprintf(stderr, "build.prop content mismatch\n");
        return 1;
    }

    /* 2. getdents64 via opendir/readdir inside --sysroot */
    DIR *d = opendir("/system/etc");
    if (!d) {
        fprintf(stderr, "opendir(/system/etc) failed: errno=%d\n", errno);
        return 1;
    }
    int found_prop = 0, found_hosts = 0;
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, "build.prop") == 0) found_prop = 1;
        if (strcmp(de->d_name, "hosts") == 0) found_hosts = 1;
    }
    closedir(d);
    printf("dir entries: build.prop=%d hosts=%d\n", found_prop, found_hosts);
    if (!found_prop || !found_hosts) {
        fprintf(stderr, "missing expected entries in /system/etc\n");
        return 1;
    }

    /* 3. /proc/self/maps */
    char maps[16384];
    ssize_t mlen = 0;
    if (read_whole("/proc/self/maps", maps, sizeof(maps), &mlen) != 0 || mlen == 0) {
        fprintf(stderr, "/proc/self/maps failed: errno=%d\n", errno);
        return 1;
    }
    if (strstr(maps, "r-xp") == NULL && strstr(maps, "rwxp") == NULL) {
        fprintf(stderr, "/proc/self/maps missing executable region:\n%s\n", maps);
        return 1;
    }

    /* 4. /proc/self/cmdline */
    char cmdline[1024];
    ssize_t clen = 0;
    if (read_whole("/proc/self/cmdline", cmdline, sizeof(cmdline), &clen) != 0 || clen <= 0) {
        fprintf(stderr, "/proc/self/cmdline failed\n");
        return 1;
    }
    int found_arg = 0;
    for (ssize_t i = 0; i < clen; ) {
        if (strcmp(cmdline + i, "hello_arg") == 0) found_arg = 1;
        i += (ssize_t)strlen(cmdline + i) + 1;
    }
    if (!found_arg) {
        fprintf(stderr, "/proc/self/cmdline missing hello_arg\n");
        return 1;
    }

    /* 5. /proc/self/auxv and readlink(/proc/self/exe) */
    char auxv[1024];
    ssize_t alen = 0;
    if (read_whole("/proc/self/auxv", auxv, sizeof(auxv), &alen) != 0 || alen < 32) {
        fprintf(stderr, "/proc/self/auxv failed (alen=%zd)\n", alen);
        return 1;
    }
    char exe[512];
    ssize_t elen = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    if (elen <= 0) {
        fprintf(stderr, "readlink(/proc/self/exe) failed\n");
        return 1;
    }
    exe[elen] = '\0';
    printf("proc maps=%zdB auxv=%zdB exe=%s\n", mlen, alen, exe);

    printf("ALL VFS & PROC CHECKS PASSED\n");
    return 0;
}
