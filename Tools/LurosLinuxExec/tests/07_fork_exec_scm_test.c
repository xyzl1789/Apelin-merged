#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 0x0001U
#endif

static int memfd_create_local(const char *name, unsigned int flags) {
    return (int)syscall(SYS_memfd_create, name, flags);
}

static int send_fd(int sock, int fd) {
    char buf[4] = {'O', 'K', '\0', '\0'};
    struct iovec iov = { .iov_base = buf, .iov_len = sizeof(buf) };
    char cbuf[CMSG_SPACE(sizeof(int))];
    memset(cbuf, 0, sizeof(cbuf));

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = cbuf;
    msg.msg_controllen = sizeof(cbuf);

    struct cmsghdr *cm = CMSG_FIRSTHDR(&msg);
    cm->cmsg_level = SOL_SOCKET;
    cm->cmsg_type = SCM_RIGHTS;
    cm->cmsg_len = CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(cm), &fd, sizeof(fd));

    return sendmsg(sock, &msg, 0) < 0 ? -1 : 0;
}

int main(void) {
    int mfd = memfd_create_local("luros_shm", MFD_CLOEXEC);
    if (mfd < 0 || ftruncate(mfd, 4096) != 0) {
        perror("memfd_create/ftruncate");
        return 1;
    }

    char *shm = (char *)mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, mfd, 0);
    if (shm == MAP_FAILED) {
        perror("parent mmap");
        return 1;
    }
    snprintf(shm, 4096, "PARENT_SHM_DATA");

    int sv[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
        perror("socketpair");
        return 1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        perror("fork");
        return 1;
    }
    if (pid == 0) {
        close(sv[0]);
        char fd_str[32];
        snprintf(fd_str, sizeof(fd_str), "%d", sv[1]);
        char *cargv[] = { (char *)"/bin/child_helper", fd_str, NULL };
        execve("/bin/child_helper", cargv, NULL);
        _exit(127);
    }

    close(sv[1]);
    if (send_fd(sv[0], mfd) != 0) {
        perror("send_fd");
        return 1;
    }
    close(sv[0]);

    int status = 0;
    if (waitpid(pid, &status, 0) != pid) {
        perror("waitpid");
        return 1;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 77) {
        fprintf(stderr, "unexpected child exit status=%d\n", status);
        return 1;
    }

    if (strcmp(shm, "CHILD_SHM_REPLY") != 0) {
        fprintf(stderr, "parent expected CHILD_SHM_REPLY, got '%s'\n", shm);
        return 1;
    }

    munmap(shm, 4096);
    close(mfd);
    printf("child_pid=%d shm='%s'\n", (int)pid, "CHILD_SHM_REPLY");
    printf("ALL FORK EXEC & SCM_RIGHTS CHECKS PASSED\n");
    return 0;
}
