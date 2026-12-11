#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <unistd.h>

static int recv_fd(int sock) {
    char buf[16] = {0};
    struct iovec iov = { .iov_base = buf, .iov_len = sizeof(buf) };
    char cbuf[CMSG_SPACE(sizeof(int))];
    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cbuf;
    msg.msg_controllen = sizeof(cbuf);

    if (recvmsg(sock, &msg, 0) <= 0) return -1;
    for (struct cmsghdr *cm = CMSG_FIRSTHDR(&msg); cm != NULL; cm = CMSG_NXTHDR(&msg, cm)) {
        if (cm->cmsg_level == SOL_SOCKET && cm->cmsg_type == SCM_RIGHTS) {
            int fd = -1;
            memcpy(&fd, CMSG_DATA(cm), sizeof(fd));
            return fd;
        }
    }
    return -1;
}

int main(int argc, char **argv) {
    if (argc >= 3 && strcmp(argv[1], "--adb-echo") == 0) {
        printf("ADB_CHILD_OK:%s:pid=%d\n", argv[2], (int)getpid());
        return 0;
    }

    if (argc < 2) return 2;
    int sock = atoi(argv[1]);
    int mfd = recv_fd(sock);
    if (mfd < 0) {
        fprintf(stderr, "child recv_fd failed\n");
        return 3;
    }

    char *shm = (char *)mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, mfd, 0);
    if (shm == MAP_FAILED) {
        fprintf(stderr, "child mmap failed errno=%d\n", errno);
        return 4;
    }
    if (strcmp(shm, "PARENT_SHM_DATA") != 0) {
        fprintf(stderr, "child unexpected shm: %s\n", shm);
        return 5;
    }
    snprintf(shm, 4096, "CHILD_SHM_REPLY");
    munmap(shm, 4096);
    close(mfd);
    close(sock);
    return 77;
}
