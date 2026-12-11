#include "vfs.h"
#include "trap.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define MAX_VMAS 4096

typedef struct {
    uint64_t start;
    uint64_t end;
    int prot;
    char name[128];
} VmaEntry;

static VmaEntry g_vmas[MAX_VMAS];
static int g_vma_count = 0;
static pthread_mutex_t g_vma_lock = PTHREAD_MUTEX_INITIALIZER;

static char g_sysroot[PATH_MAX] = {0};
static LoadedELF g_vfs_elf;
static int g_guest_argc = 0;
static char **g_guest_argv = NULL;

void vfs_set_sysroot(const char *sysroot) {
    if (!sysroot || sysroot[0] == '\0') {
        g_sysroot[0] = '\0';
        return;
    }
    char resolved[PATH_MAX];
    if (realpath(sysroot, resolved) != NULL) {
        snprintf(g_sysroot, sizeof(g_sysroot), "%s", resolved);
    } else {
        snprintf(g_sysroot, sizeof(g_sysroot), "%s", sysroot);
    }
    size_t len = strlen(g_sysroot);
    while (len > 1 && g_sysroot[len - 1] == '/') {
        g_sysroot[--len] = '\0';
    }
}

void vfs_init(const char *sysroot, const LoadedELF *elf, int guest_argc, char **guest_argv) {
    vfs_set_sysroot(sysroot);
    if (elf) g_vfs_elf = *elf;
    g_guest_argc = guest_argc;
    g_guest_argv = guest_argv;
}

void vfs_record_vma(uint64_t start, uint64_t end, int prot, const char *name) {
    if (start >= end) return;
    pthread_mutex_lock(&g_vma_lock);
    if (g_vma_count < MAX_VMAS) {
        VmaEntry *e = &g_vmas[g_vma_count++];
        e->start = start;
        e->end = end;
        e->prot = prot;
        if (name && name[0]) {
            snprintf(e->name, sizeof(e->name), "%s", name);
        } else {
            e->name[0] = '\0';
        }
    }
    pthread_mutex_unlock(&g_vma_lock);
}

void vfs_remove_vma(uint64_t start, uint64_t end) {
    if (start >= end) return;
    pthread_mutex_lock(&g_vma_lock);
    for (int i = 0; i < g_vma_count; ) {
        VmaEntry *e = &g_vmas[i];
        if (end <= e->start || start >= e->end) {
            i++;
            continue;
        }
        if (start <= e->start && end >= e->end) {
            g_vmas[i] = g_vmas[--g_vma_count];
            continue;
        }
        if (start > e->start && end < e->end) {
            uint64_t orig_end = e->end;
            e->end = start;
            if (g_vma_count < MAX_VMAS) {
                VmaEntry right = *e;
                right.start = end;
                right.end = orig_end;
                g_vmas[g_vma_count++] = right;
            }
            i++;
            continue;
        }
        if (start <= e->start) {
            e->start = end;
        } else {
            e->end = start;
        }
        i++;
    }
    pthread_mutex_unlock(&g_vma_lock);
}

void vfs_protect_vma(uint64_t start, uint64_t end, int prot) {
    if (start >= end) return;
    pthread_mutex_lock(&g_vma_lock);
    for (int i = 0; i < g_vma_count; i++) {
        VmaEntry *e = &g_vmas[i];
        if (end <= e->start || start >= e->end) continue;
        if (start <= e->start && end >= e->end) {
            e->prot = prot;
        }
    }
    pthread_mutex_unlock(&g_vma_lock);
}

static void normalize_abs_path(const char *in, char *out, size_t out_sz) {
    const char *segs[128];
    size_t lens[128];
    int depth = 0;

    const char *p = in;
    while (*p) {
        while (*p == '/') p++;
        if (*p == '\0') break;
        const char *start = p;
        while (*p && *p != '/') p++;
        size_t len = (size_t)(p - start);
        if (len == 1 && start[0] == '.') {
            continue;
        }
        if (len == 2 && start[0] == '.' && start[1] == '.') {
            if (depth > 0) depth--;
            continue;
        }
        if (depth < 128) {
            segs[depth] = start;
            lens[depth] = len;
            depth++;
        }
    }

    size_t pos = 0;
    if (depth == 0) {
        if (out_sz >= 2) {
            out[0] = '/';
            out[1] = '\0';
        }
        return;
    }
    for (int i = 0; i < depth; i++) {
        if (pos + 1 + lens[i] + 1 > out_sz) break;
        out[pos++] = '/';
        memcpy(out + pos, segs[i], lens[i]);
        pos += lens[i];
    }
    out[pos] = '\0';
}

VfsKind vfs_resolve_path(int linux_dirfd, const char *guest_path, char *host_out, size_t host_out_sz) {
    (void)linux_dirfd;
    if (!guest_path || guest_path[0] == '\0') {
        if (host_out_sz > 0) host_out[0] = '\0';
        return VFS_HOST_PATH;
    }

    if (guest_path[0] != '/') {
        snprintf(host_out, host_out_sz, "%s", guest_path);
        return VFS_HOST_PATH;
    }

    char norm[PATH_MAX];
    normalize_abs_path(guest_path, norm, sizeof(norm));

    /* Check /proc/self/... or /proc/<pid>/... */
    if (strncmp(norm, "/proc/", 6) == 0) {
        const char *sub = norm + 6;
        const char *slash = strchr(sub, '/');
        if (slash) {
            char pid_buf[32];
            snprintf(pid_buf, sizeof(pid_buf), "%d", (int)getpid());
            size_t tok_len = (size_t)(slash - sub);
            bool match_self = (tok_len == 4 && memcmp(sub, "self", 4) == 0);
            bool match_pid = (tok_len == strlen(pid_buf) && memcmp(sub, pid_buf, tok_len) == 0);
            if (match_self || match_pid) {
                const char *tail = slash + 1;
                if (strcmp(tail, "maps") == 0) return VFS_PROC_MAPS;
                if (strcmp(tail, "auxv") == 0) return VFS_PROC_AUXV;
                if (strcmp(tail, "cmdline") == 0) return VFS_PROC_CMDLINE;
                if (strcmp(tail, "exe") == 0) return VFS_PROC_EXE;
                if (strcmp(tail, "status") == 0) return VFS_PROC_STATUS;
                if (strcmp(tail, "stat") == 0) return VFS_PROC_STAT;
            }
        }
    }

    /* Host /dev passthrough */
    if (strcmp(norm, "/dev/null") == 0 ||
        strcmp(norm, "/dev/zero") == 0 ||
        strcmp(norm, "/dev/urandom") == 0 ||
        strcmp(norm, "/dev/random") == 0) {
        snprintf(host_out, host_out_sz, "%s",
                 strcmp(norm, "/dev/random") == 0 ? "/dev/urandom" : norm);
        return VFS_HOST_PATH;
    }

    if (g_sysroot[0] != '\0') {
        size_t sroot_len = strlen(g_sysroot);
        if (strcmp(norm, "/") == 0) {
            snprintf(host_out, host_out_sz, "%s", g_sysroot);
        } else if (strncmp(norm, g_sysroot, sroot_len) == 0 &&
                   (norm[sroot_len] == '/' || norm[sroot_len] == '\0')) {
            snprintf(host_out, host_out_sz, "%s", norm);
        } else {
            snprintf(host_out, host_out_sz, "%s%s", g_sysroot, norm);
        }
    } else {
        snprintf(host_out, host_out_sz, "%s", norm);
    }
    return VFS_HOST_PATH;
}

static int compare_vmas(const void *a, const void *b) {
    const VmaEntry *va = (const VmaEntry *)a;
    const VmaEntry *vb = (const VmaEntry *)b;
    if (va->start < vb->start) return -1;
    if (va->start > vb->start) return 1;
    return 0;
}

static int create_unlinked_memfd(const void *data, size_t len, int darwin_flags) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !tmp[0]) tmp = "/tmp";
    char tmpl[PATH_MAX];
    snprintf(tmpl, sizeof(tmpl), "%s/luros-proc-XXXXXX", tmp);
    int fd = mkstemp(tmpl);
    if (fd < 0) {
        snprintf(tmpl, sizeof(tmpl), "./luros-proc-XXXXXX");
        fd = mkstemp(tmpl);
        if (fd < 0) return -1;
    }
    unlink(tmpl);

    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, (const uint8_t *)data + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        off += (size_t)n;
    }
    lseek(fd, 0, SEEK_SET);
    if (darwin_flags & O_CLOEXEC) {
        fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
    return fd;
}

int vfs_open_synthetic(VfsKind kind, int darwin_flags) {
    if (kind == VFS_PROC_EXE) {
        if (!g_vfs_elf.exec_path) {
            errno = ENOENT;
            return -1;
        }
        return open(g_vfs_elf.exec_path, O_RDONLY | (darwin_flags & O_CLOEXEC));
    }

    if (kind == VFS_PROC_AUXV) {
        if (!g_vfs_elf.auxv_addr || g_vfs_elf.auxv_size == 0) {
            return create_unlinked_memfd("", 0, darwin_flags);
        }
        return create_unlinked_memfd((const void *)(uintptr_t)g_vfs_elf.auxv_addr,
                                     g_vfs_elf.auxv_size, darwin_flags);
    }

    if (kind == VFS_PROC_CMDLINE) {
        char buf[8192];
        size_t pos = 0;
        for (int i = 0; i < g_guest_argc && g_guest_argv && g_guest_argv[i]; i++) {
            size_t l = strlen(g_guest_argv[i]) + 1;
            if (pos + l > sizeof(buf)) break;
            memcpy(buf + pos, g_guest_argv[i], l);
            pos += l;
        }
        return create_unlinked_memfd(buf, pos, darwin_flags);
    }

    if (kind == VFS_PROC_STATUS) {
        char buf[1024];
        const char *prog = (g_guest_argc > 0 && g_guest_argv && g_guest_argv[0]) ? g_guest_argv[0] : "luros-guest";
        const char *base = strrchr(prog, '/');
        base = base ? base + 1 : prog;
        int pid = (int)getpid();
        int n = snprintf(
            buf, sizeof(buf),
            "Name:\t%.15s\nState:\tR (running)\nTgid:\t%d\nPid:\t%d\nPPid:\t%d\nUid:\t%u\t%u\t%u\t%u\nGid:\t%u\t%u\t%u\t%u\n",
            base, pid, pid, (int)getppid(),
            (unsigned)getuid(), (unsigned)geteuid(), (unsigned)getuid(), (unsigned)geteuid(),
            (unsigned)getgid(), (unsigned)getegid(), (unsigned)getgid(), (unsigned)getegid()
        );
        return create_unlinked_memfd(buf, n > 0 ? (size_t)n : 0, darwin_flags);
    }

    if (kind == VFS_PROC_STAT) {
        char buf[256];
        int pid = (int)getpid();
        int n = snprintf(buf, sizeof(buf), "%d (guest) R %d %d %d 0 -1 0 0 0 0 0 0 0 0 20 0 1 0 0 0 0 0\n",
                         pid, (int)getppid(), pid, pid);
        return create_unlinked_memfd(buf, n > 0 ? (size_t)n : 0, darwin_flags);
    }

    if (kind == VFS_PROC_MAPS) {
        pthread_mutex_lock(&g_vma_lock);
        int count = g_vma_count;
        VmaEntry *snap = NULL;
        if (count > 0) {
            snap = (VmaEntry *)malloc((size_t)count * sizeof(VmaEntry));
            if (snap) {
                memcpy(snap, g_vmas, (size_t)count * sizeof(VmaEntry));
            } else {
                count = 0;
            }
        }
        pthread_mutex_unlock(&g_vma_lock);

        if (count > 1) qsort(snap, (size_t)count, sizeof(VmaEntry), compare_vmas);

        size_t cap = 128 * 1024;
        char *buf = (char *)malloc(cap);
        if (!buf) {
            free(snap);
            errno = ENOMEM;
            return -1;
        }
        size_t pos = 0;
        for (int i = 0; i < count; i++) {
            const VmaEntry *e = &snap[i];
            char r = (e->prot & PROT_READ) ? 'r' : '-';
            char w = (e->prot & PROT_WRITE) ? 'w' : '-';
            char x = (e->prot & PROT_EXEC) ? 'x' : '-';
            int n = snprintf(
                buf + pos, cap - pos,
                "%012llx-%012llx %c%c%cp 00000000 00:00 0 %s%s\n",
                (unsigned long long)e->start,
                (unsigned long long)e->end,
                r, w, x,
                e->name[0] ? "         " : "",
                e->name[0] ? e->name : ""
            );
            if (n <= 0 || pos + (size_t)n >= cap) break;
            pos += (size_t)n;
        }
        free(snap);
        int fd = create_unlinked_memfd(buf, pos, darwin_flags);
        int saved = errno;
        free(buf);
        errno = saved;
        return fd;
    }

    errno = ENOENT;
    return -1;
}
