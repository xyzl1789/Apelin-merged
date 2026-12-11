#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#define A_CNXN 0x4e584e43u
#define A_OPEN 0x4e45504fu
#define A_OKAY 0x59414b4fu
#define A_CLSE 0x45534c43u
#define A_WRTE 0x45545257u

#define A_VERSION   0x01000001u
#define MAX_PAYLOAD (256 * 1024)

struct adb_msg {
    uint32_t command;
    uint32_t arg0;
    uint32_t arg1;
    uint32_t data_length;
    uint32_t data_check;
    uint32_t magic;
};

static uint32_t adb_checksum(const uint8_t *buf, size_t len) {
    uint32_t sum = 0;
    for (size_t i = 0; i < len; i++) sum += buf[i];
    return sum;
}

static int read_all(int fd, void *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = recv(fd, (uint8_t *)buf + off, len - off, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static int write_all(int fd, const void *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = send(fd, (const uint8_t *)buf + off, len - off, 0);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static int send_adb_pkt(int fd, uint32_t cmd, uint32_t arg0, uint32_t arg1, const void *data, uint32_t len) {
    struct adb_msg m;
    m.command = cmd;
    m.arg0 = arg0;
    m.arg1 = arg1;
    m.data_length = len;
    m.data_check = (len > 0 && data) ? adb_checksum((const uint8_t *)data, len) : 0;
    m.magic = cmd ^ 0xFFFFFFFFu;
    if (write_all(fd, &m, sizeof(m)) < 0) return -1;
    if (len > 0 && data) {
        if (write_all(fd, data, len) < 0) return -1;
    }
    return 0;
}

static void run_shell_command(const char *cmd, char *out, size_t out_cap, size_t *out_len) {
    *out_len = 0;
    /* Strip trailing NULs or shell prefix */
    const char *arg = cmd;
    if (strncmp(arg, "echo ", 5) == 0) {
        arg += 5;
    }
    int pfd[2];
    if (pipe(pfd) != 0) {
        *out_len = (size_t)snprintf(out, out_cap, "pipe failed\n");
        return;
    }
    pid_t pid = fork();
    if (pid == 0) {
        close(pfd[0]);
        dup2(pfd[1], STDOUT_FILENO);
        dup2(pfd[1], STDERR_FILENO);
        close(pfd[1]);
        char *cargv[] = { (char *)"/bin/child_helper", (char *)"--adb-echo", (char *)arg, NULL };
        execve("/bin/child_helper", cargv, NULL);
        _exit(127);
    }
    close(pfd[1]);
    size_t off = 0;
    while (off + 1 < out_cap) {
        ssize_t n = read(pfd[0], out + off, out_cap - 1 - off);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            break;
        }
        off += (size_t)n;
    }
    close(pfd[0]);
    int st = 0;
    waitpid(pid, &st, 0);
    out[off] = '\0';
    *out_len = off;
}

int main(int argc, char **argv) {
    uint16_t port = (argc >= 2) ? (uint16_t)atoi(argv[1]) : 15555;
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    if (lfd < 0) {
        perror("mini-adbd socket");
        return 1;
    }
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    sin.sin_port = htons(port);
    if (bind(lfd, (struct sockaddr *)&sin, sizeof(sin)) != 0 || listen(lfd, 8) != 0) {
        perror("mini-adbd bind/listen");
        return 1;
    }

    fprintf(stderr, "[mini-adbd] listening on 127.0.0.1:%u\n", (unsigned)port);
    fflush(stderr);

    uint32_t next_local_id = 100;
    while (1) {
        int cfd = accept(lfd, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            break;
        }

        uint8_t *payload = (uint8_t *)malloc(MAX_PAYLOAD + 1);
        if (!payload) {
            close(cfd);
            continue;
        }

        while (1) {
            struct adb_msg m;
            if (read_all(cfd, &m, sizeof(m)) < 0) break;
            if (m.data_length > MAX_PAYLOAD) break;
            if (m.data_length > 0) {
                if (read_all(cfd, payload, m.data_length) < 0) break;
            }
            payload[m.data_length] = '\0';

            if (m.command == A_CNXN) {
                const char *banner = "device::ro.product.name=luros;ro.product.model=LurosARM64;";
                send_adb_pkt(cfd, A_CNXN, A_VERSION, MAX_PAYLOAD, banner, (uint32_t)strlen(banner) + 1);
            } else if (m.command == A_OPEN) {
                uint32_t remote_id = m.arg0;
                uint32_t local_id = next_local_id++;
                send_adb_pkt(cfd, A_OKAY, local_id, remote_id, NULL, 0);

                const char *svc = (const char *)payload;
                const char *colon = strchr(svc, ':');
                const char *cmd_str = colon ? (colon + 1) : svc;

                char out_buf[4096];
                size_t out_len = 0;
                if (strncmp(svc, "shell", 5) == 0) {
                    run_shell_command(cmd_str, out_buf, sizeof(out_buf), &out_len);
                    if (out_len > 0) {
                        send_adb_pkt(cfd, A_WRTE, local_id, remote_id, out_buf, (uint32_t)out_len);
                    }
                }
                send_adb_pkt(cfd, A_CLSE, local_id, remote_id, NULL, 0);
            } else if (m.command == A_CLSE) {
                /* Client acknowledged close */
            }
        }
        free(payload);
        close(cfd);
    }

    close(lfd);
    return 0;
}
