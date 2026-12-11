#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/utsname.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
    printf("Bionic test started (argc=%d, argv0=%s)\n", argc, argc > 0 ? argv[0] : "(null)");

    /* 1. uname */
    struct utsname u;
    if (uname(&u) != 0) {
        fprintf(stderr, "uname failed: errno=%d\n", errno);
        return 1;
    }
    printf("uname: sysname=%s nodename=%s release=%s machine=%s\n",
           u.sysname, u.nodename, u.release, u.machine);
    if (strcmp(u.sysname, "Linux") != 0 || strcmp(u.machine, "aarch64") != 0) {
        fprintf(stderr, "unexpected uname fields\n");
        return 1;
    }

    /* 2. getpid / clock_gettime */
    pid_t pid = getpid();
    struct timespec t0, t1;
    if (clock_gettime(CLOCK_MONOTONIC, &t0) != 0) {
        fprintf(stderr, "clock_gettime failed: errno=%d\n", errno);
        return 1;
    }
    printf("pid=%d monotonic=%lld.%09ld\n", (int)pid, (long long)t0.tv_sec, t0.tv_nsec);

    /* 3. malloc / free multi-MB */
    size_t sz = 4 * 1024 * 1024;
    uint8_t *buf = (uint8_t *)malloc(sz);
    if (!buf) {
        fprintf(stderr, "malloc(4MB) failed\n");
        return 1;
    }
    for (size_t i = 0; i < sz; i += 4096) {
        buf[i] = (uint8_t)((i >> 12) & 0xFF);
    }
    uint64_t sum = 0;
    for (size_t i = 0; i < sz; i += 4096) {
        sum += buf[i];
    }
    free(buf);
    printf("malloc 4MB check sum=%llu\n", (unsigned long long)sum);

    /* 4. file create / write / fstat / read / unlink */
    const char *tmp_path = "./build/bionic_tmp_test.txt";
    int fd = open(tmp_path, O_CREAT | O_RDWR | O_TRUNC, 0644);
    if (fd < 0) {
        fprintf(stderr, "open(%s) failed: errno=%d\n", tmp_path, errno);
        return 1;
    }
    const char *payload = "Bionic file I/O payload OK";
    size_t plen = strlen(payload);
    if ((size_t)write(fd, payload, plen) != plen) {
        fprintf(stderr, "write failed: errno=%d\n", errno);
        close(fd);
        return 1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || (size_t)st.st_size != plen) {
        fprintf(stderr, "fstat mismatch: errno=%d size=%lld\n", errno, (long long)st.st_size);
        close(fd);
        return 1;
    }
    lseek(fd, 0, SEEK_SET);
    char rbuf[64] = {0};
    if ((size_t)read(fd, rbuf, plen) != plen || strcmp(rbuf, payload) != 0) {
        fprintf(stderr, "readback mismatch\n");
        close(fd);
        return 1;
    }
    close(fd);
    if (unlink(tmp_path) != 0) {
        fprintf(stderr, "unlink failed: errno=%d\n", errno);
        return 1;
    }

    /* 5. TLS errno check */
    errno = 0;
    int bad_fd = open("/nonexistent_luros_bionic_probe_path_12345", O_RDONLY);
    if (bad_fd >= 0 || errno != ENOENT) {
        fprintf(stderr, "expected ENOENT(%d), got fd=%d errno=%d\n", ENOENT, bad_fd, errno);
        return 1;
    }

    clock_gettime(CLOCK_MONOTONIC, &t1);
    double ms = (double)(t1.tv_sec - t0.tv_sec) * 1000.0 + (double)(t1.tv_nsec - t0.tv_nsec) / 1e6;
    printf("elapsed=%.3f ms\n", ms);
    printf("ALL BIONIC CHECKS PASSED\n");
    return 0;
}
