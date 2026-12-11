#include <errno.h>
#include <fcntl.h>
#include <linux/android/binder.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 0x0001U
#endif

enum {
    CODE_ADD_SERVICE = 1,
    CODE_GET_SERVICE = 2,
    CODE_ECHO_SHM = 3,
    CODE_STOP = 4,
};

struct sm_reg_req {
    char name[64];
    struct flat_binder_object obj;
};

static int binder_tx(
    int bfd,
    uint32_t target_handle,
    uint32_t code,
    uint32_t flags,
    const void *data,
    size_t data_size,
    const binder_size_t *offsets,
    size_t offsets_size,
    struct binder_transaction_data *reply_out,
    void *rbuf,
    size_t rbuf_cap
) {
    uint8_t wbuf[128];
    uint32_t cmd = BC_TRANSACTION;
    struct binder_transaction_data tr;
    memset(&tr, 0, sizeof(tr));
    tr.target.handle = target_handle;
    tr.code = code;
    tr.flags = flags;
    tr.data_size = data_size;
    tr.offsets_size = offsets_size;
    tr.data.ptr.buffer = (binder_uintptr_t)(uintptr_t)data;
    tr.data.ptr.offsets = (binder_uintptr_t)(uintptr_t)offsets;

    memcpy(wbuf, &cmd, 4);
    memcpy(wbuf + 4, &tr, sizeof(tr));

    struct binder_write_read bwr;
    memset(&bwr, 0, sizeof(bwr));
    bwr.write_size = 4 + sizeof(tr);
    bwr.write_buffer = (binder_uintptr_t)(uintptr_t)wbuf;
    bwr.read_size = rbuf_cap;
    bwr.read_buffer = (binder_uintptr_t)(uintptr_t)rbuf;

    if (ioctl(bfd, BINDER_WRITE_READ, &bwr) < 0) return -1;

    if (flags & TF_ONE_WAY) return 0;

    /* Read until BR_REPLY */
    while (1) {
        size_t pos = 0;
        while (pos + 4 <= bwr.read_consumed) {
            uint32_t rcmd = 0;
            memcpy(&rcmd, (const uint8_t *)rbuf + pos, 4);
            pos += 4;
            if (rcmd == BR_NOOP || rcmd == BR_TRANSACTION_COMPLETE) continue;
            if (rcmd == BR_DEAD_REPLY || rcmd == BR_FAILED_REPLY) return -1;
            if (rcmd == BR_REPLY) {
                if (pos + sizeof(struct binder_transaction_data) > bwr.read_consumed) return -1;
                if (reply_out) memcpy(reply_out, (const uint8_t *)rbuf + pos, sizeof(*reply_out));
                return 0;
            }
            if (rcmd == BR_TRANSACTION) {
                pos += sizeof(struct binder_transaction_data);
            }
        }
        memset(&bwr, 0, sizeof(bwr));
        bwr.read_size = rbuf_cap;
        bwr.read_buffer = (binder_uintptr_t)(uintptr_t)rbuf;
        if (ioctl(bfd, BINDER_WRITE_READ, &bwr) < 0) return -1;
    }
}

static int run_sm(void) {
    int bfd = open("/dev/binder", O_RDWR | O_CLOEXEC);
    if (bfd < 0) {
        perror("sm open /dev/binder");
        return 1;
    }
    struct binder_version ver = {0};
    if (ioctl(bfd, BINDER_VERSION, &ver) != 0 || ver.protocol_version != BINDER_CURRENT_PROTOCOL_VERSION) {
        fprintf(stderr, "sm bad binder version %d\n", ver.protocol_version);
        return 1;
    }
    if (mmap(NULL, 128 * 1024, PROT_READ, MAP_PRIVATE, bfd, 0) == MAP_FAILED) {
        perror("sm mmap");
        return 1;
    }
    if (ioctl(bfd, BINDER_SET_CONTEXT_MGR, 0) != 0) {
        perror("sm BINDER_SET_CONTEXT_MGR");
        return 1;
    }

    uint32_t enter = BC_ENTER_LOOPER;
    struct binder_write_read bwr;
    memset(&bwr, 0, sizeof(bwr));
    bwr.write_size = 4;
    bwr.write_buffer = (binder_uintptr_t)(uintptr_t)&enter;
    ioctl(bfd, BINDER_WRITE_READ, &bwr);

    char svc_name[64] = {0};
    uint32_t svc_handle = 0;
    int has_svc = 0;

    uint8_t rbuf[512];
    int running = 1;
    while (running) {
        memset(&bwr, 0, sizeof(bwr));
        bwr.read_size = sizeof(rbuf);
        bwr.read_buffer = (binder_uintptr_t)(uintptr_t)rbuf;
        if (ioctl(bfd, BINDER_WRITE_READ, &bwr) < 0) break;

        size_t pos = 0;
        while (pos + 4 <= bwr.read_consumed) {
            uint32_t cmd = 0;
            memcpy(&cmd, rbuf + pos, 4);
            pos += 4;
            if (cmd == BR_NOOP || cmd == BR_TRANSACTION_COMPLETE) continue;
            if (cmd != BR_TRANSACTION) continue;
            struct binder_transaction_data tr;
            memcpy(&tr, rbuf + pos, sizeof(tr));
            pos += sizeof(tr);

            if (tr.code == CODE_ADD_SERVICE && tr.data_size >= sizeof(struct sm_reg_req)) {
                const struct sm_reg_req *req = (const struct sm_reg_req *)(uintptr_t)tr.data.ptr.buffer;
                snprintf(svc_name, sizeof(svc_name), "%s", req->name);
                svc_handle = req->obj.handle;
                has_svc = 1;

                uint32_t ok = 0;
                uint8_t wbuf[128];
                uint32_t rc = BC_REPLY;
                struct binder_transaction_data rep;
                memset(&rep, 0, sizeof(rep));
                rep.data_size = sizeof(ok);
                rep.data.ptr.buffer = (binder_uintptr_t)(uintptr_t)&ok;
                memcpy(wbuf, &rc, 4);
                memcpy(wbuf + 4, &rep, sizeof(rep));
                memset(&bwr, 0, sizeof(bwr));
                bwr.write_size = 4 + sizeof(rep);
                bwr.write_buffer = (binder_uintptr_t)(uintptr_t)wbuf;
                ioctl(bfd, BINDER_WRITE_READ, &bwr);
            } else if (tr.code == CODE_GET_SERVICE && tr.data_size > 0) {
                const char *qname = (const char *)(uintptr_t)tr.data.ptr.buffer;
                struct flat_binder_object reply_obj;
                memset(&reply_obj, 0, sizeof(reply_obj));
                binder_size_t off = 0;
                int found = (has_svc && strcmp(qname, svc_name) == 0);
                if (found) {
                    reply_obj.hdr.type = BINDER_TYPE_HANDLE;
                    reply_obj.handle = svc_handle;
                }
                uint8_t wbuf[128];
                uint32_t rc = BC_REPLY;
                struct binder_transaction_data rep;
                memset(&rep, 0, sizeof(rep));
                rep.data_size = found ? sizeof(reply_obj) : 0;
                rep.offsets_size = found ? sizeof(off) : 0;
                rep.data.ptr.buffer = (binder_uintptr_t)(uintptr_t)&reply_obj;
                rep.data.ptr.offsets = (binder_uintptr_t)(uintptr_t)&off;
                memcpy(wbuf, &rc, 4);
                memcpy(wbuf + 4, &rep, sizeof(rep));
                memset(&bwr, 0, sizeof(bwr));
                bwr.write_size = 4 + sizeof(rep);
                bwr.write_buffer = (binder_uintptr_t)(uintptr_t)wbuf;
                ioctl(bfd, BINDER_WRITE_READ, &bwr);
            } else if (tr.code == CODE_STOP) {
                running = 0;
            }
        }
    }
    close(bfd);
    return 0;
}

static int run_svc(void) {
    int bfd = open("/dev/binder", O_RDWR | O_CLOEXEC);
    if (bfd < 0) {
        perror("svc open /dev/binder");
        return 1;
    }
    if (mmap(NULL, 128 * 1024, PROT_READ, MAP_PRIVATE, bfd, 0) == MAP_FAILED) {
        perror("svc mmap");
        return 1;
    }

    uint64_t my_node_cookie = 0xCAFE1234ULL;
    struct sm_reg_req req;
    memset(&req, 0, sizeof(req));
    snprintf(req.name, sizeof(req.name), "luros.echo");
    req.obj.hdr.type = BINDER_TYPE_BINDER;
    req.obj.flags = FLAT_BINDER_FLAG_ACCEPTS_FDS;
    req.obj.binder = 0x10002000ULL;
    req.obj.cookie = my_node_cookie;
    binder_size_t off = offsetof(struct sm_reg_req, obj);

    uint8_t rbuf[512];
    struct binder_transaction_data rep;
    if (binder_tx(bfd, 0, CODE_ADD_SERVICE, TF_ACCEPT_FDS,
                  &req, sizeof(req), &off, sizeof(off), &rep, rbuf, sizeof(rbuf)) != 0) {
        fprintf(stderr, "svc ADD_SERVICE failed\n");
        return 1;
    }

    int running = 1;
    while (running) {
        struct binder_write_read bwr;
        memset(&bwr, 0, sizeof(bwr));
        bwr.read_size = sizeof(rbuf);
        bwr.read_buffer = (binder_uintptr_t)(uintptr_t)rbuf;
        if (ioctl(bfd, BINDER_WRITE_READ, &bwr) < 0) break;

        size_t pos = 0;
        while (pos + 4 <= bwr.read_consumed) {
            uint32_t cmd = 0;
            memcpy(&cmd, rbuf + pos, 4);
            pos += 4;
            if (cmd == BR_NOOP || cmd == BR_TRANSACTION_COMPLETE) continue;
            if (cmd != BR_TRANSACTION) continue;
            struct binder_transaction_data tr;
            memcpy(&tr, rbuf + pos, sizeof(tr));
            pos += sizeof(tr);

            if (tr.code == CODE_ECHO_SHM && tr.cookie == my_node_cookie &&
                tr.data_size >= sizeof(struct binder_fd_object)) {
                const struct binder_fd_object *fobj =
                    (const struct binder_fd_object *)(uintptr_t)tr.data.ptr.buffer;
                int mfd = (int)fobj->fd;
                char *shm = (char *)mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, mfd, 0);
                uint32_t status = 1;
                if (shm != MAP_FAILED) {
                    if (strcmp(shm, "Hello via Android Binder!") == 0) {
                        snprintf(shm, 4096, "Binder Reply + SharedMem OK!");
                        status = 0;
                    }
                    munmap(shm, 4096);
                }
                close(mfd);

                uint8_t wbuf[128];
                uint32_t rc = BC_REPLY;
                struct binder_transaction_data rtr;
                memset(&rtr, 0, sizeof(rtr));
                rtr.data_size = sizeof(status);
                rtr.data.ptr.buffer = (binder_uintptr_t)(uintptr_t)&status;
                memcpy(wbuf, &rc, 4);
                memcpy(wbuf + 4, &rtr, sizeof(rtr));
                memset(&bwr, 0, sizeof(bwr));
                bwr.write_size = 4 + sizeof(rtr);
                bwr.write_buffer = (binder_uintptr_t)(uintptr_t)wbuf;
                ioctl(bfd, BINDER_WRITE_READ, &bwr);
                running = 0;
            }
        }
    }
    close(bfd);
    return 0;
}

static int run_client(void) {
    int bfd = open("/dev/binder", O_RDWR | O_CLOEXEC);
    if (bfd < 0) {
        perror("client open /dev/binder");
        return 1;
    }
    if (mmap(NULL, 128 * 1024, PROT_READ, MAP_PRIVATE, bfd, 0) == MAP_FAILED) {
        perror("client mmap");
        return 1;
    }

    uint8_t rbuf[512];
    struct binder_transaction_data rep;
    uint32_t echo_handle = 0;
    for (int attempt = 0; attempt < 20; attempt++) {
        const char *q = "luros.echo";
        if (binder_tx(bfd, 0, CODE_GET_SERVICE, TF_ACCEPT_FDS,
                      q, strlen(q) + 1, NULL, 0, &rep, rbuf, sizeof(rbuf)) == 0 &&
            rep.data_size >= sizeof(struct flat_binder_object)) {
            const struct flat_binder_object *obj =
                (const struct flat_binder_object *)(uintptr_t)rep.data.ptr.buffer;
            if (obj->hdr.type == BINDER_TYPE_HANDLE && obj->handle != 0) {
                echo_handle = obj->handle;
                break;
            }
        }
        usleep(10000);
    }
    if (echo_handle == 0) {
        fprintf(stderr, "client failed to resolve luros.echo\n");
        return 1;
    }

    int mfd = (int)syscall(SYS_memfd_create, "binder_shm", MFD_CLOEXEC);
    if (mfd < 0 || ftruncate(mfd, 4096) != 0) {
        perror("client memfd");
        return 1;
    }
    char *shm = (char *)mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, mfd, 0);
    if (shm == MAP_FAILED) {
        perror("client mmap");
        return 1;
    }
    snprintf(shm, 4096, "Hello via Android Binder!");

    struct binder_fd_object fobj;
    memset(&fobj, 0, sizeof(fobj));
    fobj.hdr.type = BINDER_TYPE_FD;
    fobj.fd = (uint32_t)mfd;
    binder_size_t off = 0;

    if (binder_tx(bfd, echo_handle, CODE_ECHO_SHM, TF_ACCEPT_FDS,
                  &fobj, sizeof(fobj), &off, sizeof(off), &rep, rbuf, sizeof(rbuf)) != 0 ||
        rep.data_size < 4 || *(uint32_t *)(uintptr_t)rep.data.ptr.buffer != 0) {
        fprintf(stderr, "client ECHO_SHM failed\n");
        return 1;
    }

    if (strcmp(shm, "Binder Reply + SharedMem OK!") != 0) {
        fprintf(stderr, "client shm mismatch: '%s'\n", shm);
        return 1;
    }
    munmap(shm, 4096);
    close(mfd);

    /* Stop servicemanager cleanly */
    binder_tx(bfd, 0, CODE_STOP, TF_ONE_WAY, NULL, 0, NULL, 0, NULL, rbuf, sizeof(rbuf));
    close(bfd);

    printf("binder_handle=%u reply='%s'\n", echo_handle, "Binder Reply + SharedMem OK!");
    printf("ALL BINDER IPC CHECKS PASSED\n");
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 2) {
        if (strcmp(argv[1], "sm") == 0) return run_sm();
        if (strcmp(argv[1], "svc") == 0) return run_svc();
        if (strcmp(argv[1], "client") == 0) return run_client();
    }

    const char *self = argv[0];
    pid_t p_sm = fork();
    if (p_sm == 0) {
        char *a[] = { (char *)self, (char *)"sm", NULL };
        execve(self, a, NULL);
        _exit(127);
    }
    usleep(30000);

    pid_t p_svc = fork();
    if (p_svc == 0) {
        char *a[] = { (char *)self, (char *)"svc", NULL };
        execve(self, a, NULL);
        _exit(127);
    }
    usleep(30000);

    pid_t p_cli = fork();
    if (p_cli == 0) {
        char *a[] = { (char *)self, (char *)"client", NULL };
        execve(self, a, NULL);
        _exit(127);
    }

    int st_cli = 0, st_svc = 0, st_sm = 0;
    waitpid(p_cli, &st_cli, 0);
    waitpid(p_svc, &st_svc, 0);
    waitpid(p_sm, &st_sm, 0);

    if (!WIFEXITED(st_cli) || WEXITSTATUS(st_cli) != 0) return 1;
    if (!WIFEXITED(st_svc) || WEXITSTATUS(st_svc) != 0) return 1;
    if (!WIFEXITED(st_sm) || WEXITSTATUS(st_sm) != 0) return 1;
    return 0;
}
