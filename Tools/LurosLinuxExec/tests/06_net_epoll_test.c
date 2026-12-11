#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

_Static_assert(sizeof(struct epoll_event) == 16, "arm64 epoll_event must be 16 bytes");

struct server_args {
    int tcp_listen;
    int unix_listen;
    int efd;
    volatile int failed;
};

static void *epoll_server_thread(void *raw) {
    struct server_args *args = (struct server_args *)raw;
    int epfd = epoll_create1(EPOLL_CLOEXEC);
    if (epfd < 0) {
        perror("epoll_create1");
        args->failed = 1;
        return NULL;
    }

    struct epoll_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.events = EPOLLIN;
    ev.data.u64 = 1;
    if (epoll_ctl(epfd, EPOLL_CTL_ADD, args->tcp_listen, &ev) != 0) {
        perror("epoll_ctl tcp");
        args->failed = 1;
        close(epfd);
        return NULL;
    }
    ev.data.u64 = 2;
    if (epoll_ctl(epfd, EPOLL_CTL_ADD, args->unix_listen, &ev) != 0) {
        perror("epoll_ctl unix");
        args->failed = 1;
        close(epfd);
        return NULL;
    }
    ev.data.u64 = 3;
    if (epoll_ctl(epfd, EPOLL_CTL_ADD, args->efd, &ev) != 0) {
        perror("epoll_ctl efd");
        args->failed = 1;
        close(epfd);
        return NULL;
    }

    int done = 0;
    struct epoll_event events[8];
    while (!done) {
        int n = epoll_wait(epfd, events, 8, 5000);
        if (n <= 0) {
            fprintf(stderr, "epoll_wait timeout or error n=%d errno=%d\n", n, errno);
            args->failed = 1;
            break;
        }
        for (int i = 0; i < n; i++) {
            uint64_t tag = events[i].data.u64;
            if (tag == 1) {
                int c = accept(args->tcp_listen, NULL, NULL);
                if (c >= 0) {
                    char buf[32] = {0};
                    ssize_t r = recv(c, buf, sizeof(buf) - 1, 0);
                    if (r == 8 && memcmp(buf, "ping-tcp", 8) == 0) {
                        send(c, "pong-tcp", 8, 0);
                    } else {
                        args->failed = 1;
                    }
                    close(c);
                }
            } else if (tag == 2) {
                int c = accept(args->unix_listen, NULL, NULL);
                if (c >= 0) {
                    char buf[32] = {0};
                    ssize_t r = recv(c, buf, sizeof(buf) - 1, 0);
                    if (r == 9 && memcmp(buf, "ping-unix", 9) == 0) {
                        send(c, "pong-unix", 9, 0);
                    } else {
                        args->failed = 1;
                    }
                    close(c);
                }
            } else if (tag == 3) {
                uint64_t val = 0;
                if (read(args->efd, &val, sizeof(val)) != sizeof(val) || val == 0) {
                    args->failed = 1;
                }
                done = 1;
            }
        }
    }

    close(epfd);
    return NULL;
}

int main(void) {
    /* 1. Setup TCP loopback listener */
    int tcp_fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (tcp_fd < 0) {
        perror("socket tcp");
        return 1;
    }
    int one = 1;
    setsockopt(tcp_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    sin.sin_port = 0;
    if (bind(tcp_fd, (struct sockaddr *)&sin, sizeof(sin)) != 0 || listen(tcp_fd, 4) != 0) {
        perror("bind/listen tcp");
        return 1;
    }
    socklen_t slen = sizeof(sin);
    if (getsockname(tcp_fd, (struct sockaddr *)&sin, &slen) != 0) {
        perror("getsockname tcp");
        return 1;
    }
    uint16_t tcp_port = ntohs(sin.sin_port);

    /* 2. Setup abstract AF_UNIX listener */
    int unix_fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (unix_fd < 0) {
        perror("socket unix");
        return 1;
    }
    struct sockaddr_un sun;
    memset(&sun, 0, sizeof(sun));
    sun.sun_family = AF_UNIX;
    const char *abs_name = "luros_m15_test";
    sun.sun_path[0] = '\0';
    memcpy(sun.sun_path + 1, abs_name, strlen(abs_name));
    socklen_t sun_len = (socklen_t)(offsetof(struct sockaddr_un, sun_path) + 1 + strlen(abs_name));
    if (bind(unix_fd, (struct sockaddr *)&sun, sun_len) != 0 || listen(unix_fd, 4) != 0) {
        perror("bind/listen unix");
        return 1;
    }

    /* 3. Setup eventfd */
    int efd = eventfd(0, EFD_CLOEXEC);
    if (efd < 0) {
        perror("eventfd");
        return 1;
    }

    struct server_args args = {
        .tcp_listen = tcp_fd,
        .unix_listen = unix_fd,
        .efd = efd,
        .failed = 0,
    };
    pthread_t th;
    if (pthread_create(&th, NULL, epoll_server_thread, &args) != 0) {
        perror("pthread_create");
        return 1;
    }

    /* Give server thread a brief moment to enter epoll_wait */
    usleep(5000);

    /* Client 1: TCP */
    int c1 = socket(AF_INET, SOCK_STREAM, 0);
    if (c1 < 0 || connect(c1, (struct sockaddr *)&sin, sizeof(sin)) != 0) {
        perror("connect tcp");
        return 1;
    }
    send(c1, "ping-tcp", 8, 0);
    char r1[32] = {0};
    if (recv(c1, r1, sizeof(r1) - 1, 0) != 8 || memcmp(r1, "pong-tcp", 8) != 0) {
        fprintf(stderr, "tcp echo mismatch: %s\n", r1);
        return 1;
    }
    close(c1);

    /* Client 2: abstract AF_UNIX */
    int c2 = socket(AF_UNIX, SOCK_STREAM, 0);
    if (c2 < 0 || connect(c2, (struct sockaddr *)&sun, sun_len) != 0) {
        perror("connect unix");
        return 1;
    }
    send(c2, "ping-unix", 9, 0);
    char r2[32] = {0};
    if (recv(c2, r2, sizeof(r2) - 1, 0) != 9 || memcmp(r2, "pong-unix", 9) != 0) {
        fprintf(stderr, "unix echo mismatch: %s\n", r2);
        return 1;
    }
    close(c2);

    /* Client 3: wake eventfd to stop server */
    uint64_t inc = 1;
    if (write(efd, &inc, sizeof(inc)) != sizeof(inc)) {
        perror("write eventfd");
        return 1;
    }

    pthread_join(th, NULL);
    close(tcp_fd);
    close(unix_fd);
    close(efd);

    if (args.failed) {
        fprintf(stderr, "server reported failure\n");
        return 1;
    }

    printf("tcp_port=%u unix=abstract:%s eventfd=ok\n", (unsigned)tcp_port, abs_name);
    printf("ALL NET & EPOLL CHECKS PASSED\n");
    return 0;
}
