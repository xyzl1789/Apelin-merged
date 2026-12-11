#include "syscalls.h"
#include "binder_client.h"
#include "binder_proto.h"
#include "display_bridge.h"
#include "net_epoll.h"
#include "trap.h"
#include "vfs.h"
#include "x18_emu.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <limits.h>
#include <mach/mach.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static inline uintptr_t untag_ptr(uint64_t p) {
    return luros_untag_ptr(p);
}

static inline void *untag_void(uint64_t p) {
    return (void *)untag_ptr(p);
}

static inline const char *untag_cstr(uint64_t p) {
    return (const char *)untag_ptr(p);
}

static ssize_t do_untagged_iov(int fd, uint64_t iov_ptr, int iovcnt, bool is_write) {
    if (iovcnt <= 0 || iovcnt > 1024) {
        errno = EINVAL;
        return -1;
    }
    const struct iovec *src = (const struct iovec *)untag_ptr(iov_ptr);
    struct iovec stack_iov[32];
    struct iovec *dst = (iovcnt <= 32) ? stack_iov : (struct iovec *)malloc((size_t)iovcnt * sizeof(struct iovec));
    if (!dst) {
        errno = ENOMEM;
        return -1;
    }
    for (int i = 0; i < iovcnt; i++) {
        dst[i].iov_base = untag_void((uint64_t)(uintptr_t)src[i].iov_base);
        dst[i].iov_len = src[i].iov_len;
    }
    ssize_t r = is_write ? writev(fd, dst, iovcnt) : readv(fd, dst, iovcnt);
    int saved_err = errno;
    if (dst != stack_iov) free(dst);
    errno = saved_err;
    return r;
}

/* Linux AArch64 errno values */
#define L_EPERM        1
#define L_ENOENT       2
#define L_ESRCH        3
#define L_EINTR        4
#define L_EIO          5
#define L_ENXIO        6
#define L_E2BIG        7
#define L_ENOEXEC      8
#define L_EBADF        9
#define L_ECHILD       10
#define L_EAGAIN       11
#define L_ENOMEM       12
#define L_EACCES       13
#define L_EFAULT       14
#define L_EBUSY        16
#define L_EEXIST       17
#define L_EXDEV        18
#define L_ENODEV       19
#define L_ENOTDIR      20
#define L_EISDIR       21
#define L_EINVAL       22
#define L_ENFILE       23
#define L_EMFILE       24
#define L_ENOTTY       25
#define L_EFBIG        27
#define L_ENOSPC       28
#define L_ESPIPE       29
#define L_EROFS        30
#define L_EMLINK       31
#define L_EPIPE        32
#define L_EDOM         33
#define L_ERANGE       34
#define L_EDEADLK      35
#define L_ENAMETOOLONG 36
#define L_ENOLCK       37
#define L_ENOSYS       38
#define L_ENOTEMPTY    39
#define L_ELOOP        40
#define L_ENODATA      61
#define L_EOVERFLOW    75
#define L_EOPNOTSUPP   95
#define L_EAFNOSUPPORT 97
#define L_EADDRINUSE   98
#define L_EADDRNOTAVAIL 99
#define L_ECONNRESET   104
#define L_ENOBUFS      105
#define L_EISCONN      106
#define L_ENOTCONN     107
#define L_ETIMEDOUT    110
#define L_ECONNREFUSED 111
#define L_EINPROGRESS  115

int64_t darwin_errno_to_linux(int err) {
    switch (err) {
    case EPERM:        return -L_EPERM;
    case ENOENT:       return -L_ENOENT;
    case ESRCH:        return -L_ESRCH;
    case EINTR:        return -L_EINTR;
    case EIO:          return -L_EIO;
    case ENXIO:        return -L_ENXIO;
    case E2BIG:        return -L_E2BIG;
    case ENOEXEC:      return -L_ENOEXEC;
    case EBADF:        return -L_EBADF;
    case ECHILD:       return -L_ECHILD;
    case EAGAIN:       return -L_EAGAIN;
    case ENOMEM:       return -L_ENOMEM;
    case EACCES:       return -L_EACCES;
    case EFAULT:       return -L_EFAULT;
    case EBUSY:        return -L_EBUSY;
    case EEXIST:       return -L_EEXIST;
    case EXDEV:        return -L_EXDEV;
    case ENODEV:       return -L_ENODEV;
    case ENOTDIR:      return -L_ENOTDIR;
    case EISDIR:       return -L_EISDIR;
    case EINVAL:       return -L_EINVAL;
    case ENFILE:       return -L_ENFILE;
    case EMFILE:       return -L_EMFILE;
    case ENOTTY:       return -L_ENOTTY;
    case EFBIG:        return -L_EFBIG;
    case ENOSPC:       return -L_ENOSPC;
    case ESPIPE:       return -L_ESPIPE;
    case EROFS:        return -L_EROFS;
    case EMLINK:       return -L_EMLINK;
    case EPIPE:        return -L_EPIPE;
    case EDOM:         return -L_EDOM;
    case ERANGE:       return -L_ERANGE;
    case EDEADLK:      return -L_EDEADLK;
    case ENAMETOOLONG: return -L_ENAMETOOLONG;
    case ENOLCK:       return -L_ENOLCK;
    case ENOSYS:       return -L_ENOSYS;
    case ENOTEMPTY:    return -L_ENOTEMPTY;
    case ELOOP:        return -L_ELOOP;
    case EOVERFLOW:    return -L_EOVERFLOW;
    case ENOTSUP:      return -L_EOPNOTSUPP;
    case EOPNOTSUPP:   return -L_EOPNOTSUPP;
    case EAFNOSUPPORT: return -L_EAFNOSUPPORT;
    case EADDRINUSE:   return -L_EADDRINUSE;
    case EADDRNOTAVAIL:return -L_EADDRNOTAVAIL;
    case ECONNRESET:   return -L_ECONNRESET;
    case ENOBUFS:      return -L_ENOBUFS;
    case EISCONN:      return -L_EISCONN;
    case ENOTCONN:     return -L_ENOTCONN;
    case ETIMEDOUT:    return -L_ETIMEDOUT;
    case ECONNREFUSED: return -L_ECONNREFUSED;
    case EINPROGRESS:  return -L_EINPROGRESS;
    default:           return -err;
    }
}

/* Linux AArch64 asm-generic/stat.h (128 bytes) */
struct linux_aarch64_stat {
    uint64_t st_dev;
    uint64_t st_ino;
    uint32_t st_mode;
    uint32_t st_nlink;
    uint32_t st_uid;
    uint32_t st_gid;
    uint64_t st_rdev;
    uint64_t __pad1;
    int64_t  st_size;
    int32_t  st_blksize;
    int32_t  __pad2;
    int64_t  st_blocks;
    int64_t  st_atime_sec;
    uint64_t st_atime_nsec;
    int64_t  st_mtime_sec;
    uint64_t st_mtime_nsec;
    int64_t  st_ctime_sec;
    uint64_t st_ctime_nsec;
    uint32_t l_unused[2];
};

_Static_assert(sizeof(struct linux_aarch64_stat) == 128, "linux_aarch64_stat must be 128 bytes");

static void darwin_stat_to_linux_aarch64(const struct stat *in, struct linux_aarch64_stat *out) {
    memset(out, 0, sizeof(*out));
    out->st_dev = (uint64_t)in->st_dev;
    out->st_ino = (uint64_t)in->st_ino;
    out->st_mode = (uint32_t)in->st_mode;
    out->st_nlink = (uint32_t)in->st_nlink;
    out->st_uid = (uint32_t)in->st_uid;
    out->st_gid = (uint32_t)in->st_gid;
    out->st_rdev = (uint64_t)in->st_rdev;
    out->st_size = (int64_t)in->st_size;
    out->st_blksize = (int32_t)in->st_blksize;
    out->st_blocks = (int64_t)in->st_blocks;
    out->st_atime_sec = (int64_t)in->st_atimespec.tv_sec;
    out->st_atime_nsec = (uint64_t)in->st_atimespec.tv_nsec;
    out->st_mtime_sec = (int64_t)in->st_mtimespec.tv_sec;
    out->st_mtime_nsec = (uint64_t)in->st_mtimespec.tv_nsec;
    out->st_ctime_sec = (int64_t)in->st_ctimespec.tv_sec;
    out->st_ctime_nsec = (uint64_t)in->st_ctimespec.tv_nsec;
}

/* Linux AArch64 fcntl / open flags */
#define L_AT_FDCWD            (-100)
#define L_AT_SYMLINK_NOFOLLOW 0x100
#define L_AT_REMOVEDIR        0x200

#define L_O_ACCMODE   00000003
#define L_O_CREAT     00000100
#define L_O_EXCL      00000200
#define L_O_NOCTTY    00000400
#define L_O_TRUNC     00001000
#define L_O_APPEND    00002000
#define L_O_NONBLOCK  00004000
#define L_O_DIRECTORY 00040000
#define L_O_NOFOLLOW  00100000
#define L_O_CLOEXEC   02000000

static int linux_dirfd_to_darwin(int dirfd) {
    if (dirfd == L_AT_FDCWD) return AT_FDCWD;
    return dirfd;
}

static int linux_open_flags_to_darwin(int lflags) {
    int dflags = lflags & L_O_ACCMODE;
    if (lflags & L_O_CREAT)     dflags |= O_CREAT;
    if (lflags & L_O_EXCL)      dflags |= O_EXCL;
    if (lflags & L_O_NOCTTY)    dflags |= O_NOCTTY;
    if (lflags & L_O_TRUNC)     dflags |= O_TRUNC;
    if (lflags & L_O_APPEND)    dflags |= O_APPEND;
    if (lflags & L_O_NONBLOCK)  dflags |= O_NONBLOCK;
    if (lflags & L_O_DIRECTORY) dflags |= O_DIRECTORY;
    if (lflags & L_O_NOFOLLOW)  dflags |= O_NOFOLLOW;
    if (lflags & L_O_CLOEXEC)   dflags |= O_CLOEXEC;
    return dflags;
}

static int darwin_open_flags_to_linux(int dflags) {
    int lflags = dflags & O_ACCMODE;
    if (dflags & O_APPEND)   lflags |= L_O_APPEND;
    if (dflags & O_NONBLOCK) lflags |= L_O_NONBLOCK;
    if (dflags & O_CLOEXEC)  lflags |= L_O_CLOEXEC;
    return lflags;
}

/* Linux mmap flags */
#define L_MAP_SHARED    0x01
#define L_MAP_PRIVATE   0x02
#define L_MAP_FIXED     0x10
#define L_MAP_ANONYMOUS 0x20

/* Linux utsname */
struct linux_utsname {
    char sysname[65];
    char nodename[65];
    char release[65];
    char version[65];
    char machine[65];
    char domainname[65];
};

struct linux_timespec {
    int64_t tv_sec;
    int64_t tv_nsec;
};

struct linux_timeval {
    int64_t tv_sec;
    int64_t tv_usec;
};

struct linux_rlimit64 {
    uint64_t rlim_cur;
    uint64_t rlim_max;
};

struct linux_dirent64 {
    uint64_t d_ino;
    int64_t  d_off;
    uint16_t d_reclen;
    uint8_t  d_type;
    char     d_name[];
};

/* Directory FD cache for getdents64 */
#define MAX_DIR_HANDLES 64
typedef struct {
    bool active;
    int fd;
    DIR *dir;
    int64_t off;
} DirHandleEntry;

static DirHandleEntry g_dir_handles[MAX_DIR_HANDLES];
static pthread_mutex_t g_dir_lock = PTHREAD_MUTEX_INITIALIZER;

static void dir_handle_close_fd(int fd) {
    pthread_mutex_lock(&g_dir_lock);
    for (int i = 0; i < MAX_DIR_HANDLES; i++) {
        if (g_dir_handles[i].active && g_dir_handles[i].fd == fd) {
            if (g_dir_handles[i].dir) closedir(g_dir_handles[i].dir);
            g_dir_handles[i].active = false;
            g_dir_handles[i].dir = NULL;
        }
    }
    pthread_mutex_unlock(&g_dir_lock);
}

static void dir_handle_rewind_fd(int fd) {
    pthread_mutex_lock(&g_dir_lock);
    for (int i = 0; i < MAX_DIR_HANDLES; i++) {
        if (g_dir_handles[i].active && g_dir_handles[i].fd == fd && g_dir_handles[i].dir) {
            rewinddir(g_dir_handles[i].dir);
            g_dir_handles[i].off = 0;
        }
    }
    pthread_mutex_unlock(&g_dir_lock);
}

static int64_t sys_getdents64(int fd, uint64_t dirp_ptr, size_t count) {
    if (!dirp_ptr || count < sizeof(struct linux_dirent64)) return -L_EINVAL;
    uint8_t *out = (uint8_t *)untag_void(dirp_ptr);

    pthread_mutex_lock(&g_dir_lock);
    DirHandleEntry *entry = NULL;
    DirHandleEntry *free_slot = NULL;
    for (int i = 0; i < MAX_DIR_HANDLES; i++) {
        if (g_dir_handles[i].active && g_dir_handles[i].fd == fd) {
            entry = &g_dir_handles[i];
            break;
        }
        if (!g_dir_handles[i].active && !free_slot) {
            free_slot = &g_dir_handles[i];
        }
    }
    if (!entry) {
        if (!free_slot) {
            pthread_mutex_unlock(&g_dir_lock);
            return -L_EMFILE;
        }
        int dup_fd = dup(fd);
        if (dup_fd < 0) {
            int err = errno;
            pthread_mutex_unlock(&g_dir_lock);
            return darwin_errno_to_linux(err);
        }
        lseek(dup_fd, 0, SEEK_SET);
        DIR *d = fdopendir(dup_fd);
        if (!d) {
            int err = errno;
            close(dup_fd);
            pthread_mutex_unlock(&g_dir_lock);
            return darwin_errno_to_linux(err);
        }
        free_slot->active = true;
        free_slot->fd = fd;
        free_slot->dir = d;
        free_slot->off = 0;
        entry = free_slot;
    }

    size_t written = 0;
    while (written < count) {
        long pos_before = telldir(entry->dir);
        errno = 0;
        struct dirent *de = readdir(entry->dir);
        if (!de) {
            if (errno != 0 && written == 0) {
                int err = errno;
                pthread_mutex_unlock(&g_dir_lock);
                return darwin_errno_to_linux(err);
            }
            break;
        }
        size_t name_len = strlen(de->d_name);
        size_t reclen = (offsetof(struct linux_dirent64, d_name) + name_len + 1 + 7) & ~(size_t)7;
        if (written + reclen > count) {
            seekdir(entry->dir, pos_before);
            if (written == 0) {
                pthread_mutex_unlock(&g_dir_lock);
                return -L_EINVAL;
            }
            break;
        }
        struct linux_dirent64 *ld = (struct linux_dirent64 *)(out + written);
        memset(ld, 0, reclen);
        ld->d_ino = (uint64_t)de->d_ino;
        entry->off += 1;
        ld->d_off = entry->off;
        ld->d_reclen = (uint16_t)reclen;
        ld->d_type = (uint8_t)de->d_type;
        memcpy(ld->d_name, de->d_name, name_len + 1);
        written += reclen;
    }
    pthread_mutex_unlock(&g_dir_lock);
    return (int64_t)written;
}

/* Emulated brk arena */
#define BRK_ARENA_SIZE (64 * 1024 * 1024)
static uint64_t g_brk_base = 0;
static uint64_t g_brk_cur = 0;
static uint64_t g_brk_end = 0;
static pthread_mutex_t g_brk_lock = PTHREAD_MUTEX_INITIALIZER;

/* Shared memfd / ashmem helpers */
static int create_memfd_file(bool cloexec) {
    const char *tmp = getenv("TMPDIR");
    if (!tmp || !tmp[0]) tmp = "/tmp";
    char tmpl[PATH_MAX];
    snprintf(tmpl, sizeof(tmpl), "%s/luros-memfd-XXXXXX", tmp);
    int fd = mkstemp(tmpl);
    if (fd < 0) {
        snprintf(tmpl, sizeof(tmpl), "./luros-memfd-XXXXXX");
        fd = mkstemp(tmpl);
        if (fd < 0) return -1;
    }
    unlink(tmpl);
    if (cloexec) {
        fcntl(fd, F_SETFD, FD_CLOEXEC);
    }
    return fd;
}

#define MAX_ASHMEM_FDS 64
#define L_ASHMEM_SET_NAME       L_IOW(0x77, 1, 256)
#define L_ASHMEM_GET_NAME       L_IOR(0x77, 2, 256)
#define L_ASHMEM_SET_SIZE       L_IOW(0x77, 3, 8)
#define L_ASHMEM_GET_SIZE       L_IO(0x77, 4)
#define L_ASHMEM_SET_PROT_MASK  L_IOW(0x77, 5, 8)
#define L_ASHMEM_GET_PROT_MASK  L_IO(0x77, 6)
#define L_ASHMEM_PIN            L_IOW(0x77, 7, 8)
#define L_ASHMEM_UNPIN          L_IOW(0x77, 8, 8)
#define L_ASHMEM_GET_PIN_STATUS L_IO(0x77, 9)
#define L_ASHMEM_PURGE_CACHES   L_IO(0x77, 10)

typedef struct {
    bool active;
    int fd;
    size_t size;
    uint64_t prot_mask;
    char name[256];
} AshmemEntry;

static AshmemEntry g_ashmem[MAX_ASHMEM_FDS];
static pthread_mutex_t g_ashmem_lock = PTHREAD_MUTEX_INITIALIZER;

static int ashmem_open_fd(int dflags) {
    int fd = create_memfd_file((dflags & O_CLOEXEC) != 0);
    if (fd < 0) return -1;
    pthread_mutex_lock(&g_ashmem_lock);
    AshmemEntry *slot = NULL;
    for (int i = 0; i < MAX_ASHMEM_FDS; i++) {
        if (!g_ashmem[i].active) {
            slot = &g_ashmem[i];
            break;
        }
    }
    if (!slot) {
        pthread_mutex_unlock(&g_ashmem_lock);
        close(fd);
        errno = EMFILE;
        return -1;
    }
    memset(slot, 0, sizeof(*slot));
    slot->active = true;
    slot->fd = fd;
    slot->prot_mask = PROT_READ | PROT_WRITE | PROT_EXEC;
    snprintf(slot->name, sizeof(slot->name), "dev/ashmem");
    pthread_mutex_unlock(&g_ashmem_lock);
    return fd;
}

static bool ashmem_is_fd(int fd) {
    pthread_mutex_lock(&g_ashmem_lock);
    bool hit = false;
    for (int i = 0; i < MAX_ASHMEM_FDS; i++) {
        if (g_ashmem[i].active && g_ashmem[i].fd == fd) {
            hit = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_ashmem_lock);
    return hit;
}

static void ashmem_close_fd(int fd) {
    pthread_mutex_lock(&g_ashmem_lock);
    for (int i = 0; i < MAX_ASHMEM_FDS; i++) {
        if (g_ashmem[i].active && g_ashmem[i].fd == fd) {
            g_ashmem[i].active = false;
        }
    }
    pthread_mutex_unlock(&g_ashmem_lock);
}

static int64_t ashmem_ioctl(int fd, uint64_t req, uint64_t arg) {
    uint32_t req32 = (uint32_t)req;
    pthread_mutex_lock(&g_ashmem_lock);
    AshmemEntry *e = NULL;
    for (int i = 0; i < MAX_ASHMEM_FDS; i++) {
        if (g_ashmem[i].active && g_ashmem[i].fd == fd) {
            e = &g_ashmem[i];
            break;
        }
    }
    if (!e) {
        pthread_mutex_unlock(&g_ashmem_lock);
        return -L_EBADF;
    }
    int64_t ret = 0;
    if (req32 == L_ASHMEM_SET_NAME) {
        if (arg) snprintf(e->name, sizeof(e->name), "%s", untag_cstr(arg));
    } else if (req32 == L_ASHMEM_GET_NAME) {
        if (arg) memcpy(untag_void(arg), e->name, sizeof(e->name));
    } else if (req32 == L_ASHMEM_SET_SIZE) {
        size_t sz = (size_t)arg;
        if (ftruncate(fd, (off_t)sz) < 0) ret = darwin_errno_to_linux(errno);
        else e->size = sz;
    } else if (req32 == L_ASHMEM_GET_SIZE) {
        ret = (int64_t)e->size;
    } else if (req32 == L_ASHMEM_SET_PROT_MASK) {
        e->prot_mask = arg;
    } else if (req32 == L_ASHMEM_GET_PROT_MASK) {
        ret = (int64_t)e->prot_mask;
    } else if (req32 == L_ASHMEM_PIN || req32 == L_ASHMEM_GET_PIN_STATUS) {
        ret = 1; /* ASHMEM_IS_PINNED */
    } else if (req32 == L_ASHMEM_UNPIN || req32 == L_ASHMEM_PURGE_CACHES) {
        ret = 0;
    } else {
        ret = -L_ENOTTY;
    }
    pthread_mutex_unlock(&g_ashmem_lock);
    return ret;
}

struct linux_statfs {
    int64_t  f_type;
    int64_t  f_bsize;
    uint64_t f_blocks;
    uint64_t f_bfree;
    uint64_t f_bavail;
    uint64_t f_files;
    uint64_t f_ffree;
    int32_t  f_fsid[2];
    int64_t  f_namelen;
    int64_t  f_frsize;
    int64_t  f_flags;
    int64_t  f_spare[4];
};
_Static_assert(sizeof(struct linux_statfs) == 120, "linux_statfs 120B");

static void darwin_statfs_to_linux(const struct statfs *in, struct linux_statfs *out) {
    memset(out, 0, sizeof(*out));
    out->f_type = 0xEF53; /* EXT4_SUPER_MAGIC */
    out->f_bsize = (int64_t)in->f_bsize;
    out->f_blocks = (uint64_t)in->f_blocks;
    out->f_bfree = (uint64_t)in->f_bfree;
    out->f_bavail = (uint64_t)in->f_bavail;
    out->f_files = (uint64_t)in->f_files;
    out->f_ffree = (uint64_t)in->f_ffree;
    out->f_fsid[0] = in->f_fsid.val[0];
    out->f_fsid[1] = in->f_fsid.val[1];
    out->f_namelen = 255;
    out->f_frsize = (int64_t)in->f_bsize;
    out->f_flags = (int64_t)in->f_flags;
}

struct linux_sysinfo {
    int64_t  uptime;
    uint64_t loads[3];
    uint64_t totalram;
    uint64_t freeram;
    uint64_t sharedram;
    uint64_t bufferram;
    uint64_t totalswap;
    uint64_t freeswap;
    uint16_t procs;
    uint16_t pad;
    uint32_t _pad_align;
    uint64_t totalhigh;
    uint64_t freehigh;
    uint32_t mem_unit;
    uint32_t _pad_end;
};
_Static_assert(sizeof(struct linux_sysinfo) == 112, "linux_sysinfo 112B");

/* State */
static LoadedELF g_elf;
static bool g_trace = false;
static bool g_trap_tls = true;

static void trace_log(const char *name, uint64_t nr, int64_t ret, uint64_t a0, uint64_t a1, uint64_t a2);

static int64_t sys_execve_guest(uint64_t path_ptr, uint64_t argv_ptr, uint64_t envp_ptr) {
    const char *self_exec = luros_get_self_exec_path();
    if (!self_exec) return -L_ENOENT;

    const char *raw_path = untag_cstr(path_ptr);
    if (!raw_path) return -L_EFAULT;

    char host_prog[PATH_MAX];
    vfs_resolve_path(-100, raw_path, host_prog, sizeof(host_prog));
    if (access(host_prog, X_OK) != 0 && access(host_prog, R_OK) != 0) {
        return darwin_errno_to_linux(errno);
    }

    const uint64_t *gargv = argv_ptr ? (const uint64_t *)untag_void(argv_ptr) : NULL;
    int gargc = 0;
    if (gargv) {
        while (gargc < 512 && gargv[gargc] != 0) gargc++;
    }

    const uint64_t *genvp = envp_ptr ? (const uint64_t *)untag_void(envp_ptr) : NULL;
    int genvc = 0;
    if (genvp) {
        while (genvc < 512 && genvp[genvc] != 0) genvc++;
    }

    const char *sysroot = luros_get_sysroot();
    const char *bsock = luros_get_binder_sock();

    char **host_argv = (char **)calloc((size_t)(gargc + 8), sizeof(char *));
    char **host_envp = (char **)calloc((size_t)(genvc + 1), sizeof(char *));
    if (!host_argv || !host_envp) {
        free(host_argv);
        free(host_envp);
        return -L_ENOMEM;
    }

    int idx = 0;
    host_argv[idx++] = (char *)self_exec;
    if (g_trace) {
        host_argv[idx++] = "--trace";
    }
    if (sysroot && sysroot[0]) {
        host_argv[idx++] = "--sysroot";
        host_argv[idx++] = (char *)sysroot;
    }
    if (bsock && bsock[0]) {
        host_argv[idx++] = "--binder-sock";
        host_argv[idx++] = (char *)bsock;
    }
    host_argv[idx++] = host_prog;
    for (int i = 1; i < gargc; i++) {
        host_argv[idx++] = (char *)untag_cstr(gargv[i]);
    }
    host_argv[idx] = NULL;

    for (int i = 0; i < genvc; i++) {
        host_envp[i] = (char *)untag_cstr(genvp[i]);
    }
    host_envp[genvc] = NULL;

    if (g_trace) {
        trace_log("execve", 221, 0, path_ptr, argv_ptr, envp_ptr);
    }

    /* execve runs inside sigtrap_handler where SIGTRAP is masked by signal delivery;
     * POSIX preserves the signal mask across execve(), so clear it before replacing image. */
    sigset_t empty_mask;
    sigemptyset(&empty_mask);
    sigprocmask(SIG_SETMASK, &empty_mask, NULL);

    execve(self_exec, host_argv, host_envp);
    int err = errno;
    free(host_argv);
    free(host_envp);
    return darwin_errno_to_linux(err);
}

/* Minimal futex bucket table */
#define FUTEX_BUCKETS 64
typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t  cv;
} FutexBucket;

static FutexBucket g_futex[FUTEX_BUCKETS];
static pthread_once_t g_futex_once = PTHREAD_ONCE_INIT;

static void futex_init_buckets(void) {
    for (int i = 0; i < FUTEX_BUCKETS; i++) {
        pthread_mutex_init(&g_futex[i].mu, NULL);
        pthread_cond_init(&g_futex[i].cv, NULL);
    }
}

static FutexBucket *futex_bucket_for(uint64_t uaddr) {
    pthread_once(&g_futex_once, futex_init_buckets);
    return &g_futex[(uaddr >> 2) % FUTEX_BUCKETS];
}

void linux_futex_wake_addr(uint64_t uaddr, uint32_t count) {
    uaddr = (uint64_t)untag_ptr(uaddr);
    FutexBucket *b = futex_bucket_for(uaddr);
    pthread_mutex_lock(&b->mu);
    if (count <= 1) {
        pthread_cond_signal(&b->cv);
    } else {
        pthread_cond_broadcast(&b->cv);
    }
    pthread_mutex_unlock(&b->mu);
}

static void trace_log(const char *name, uint64_t nr, int64_t ret, uint64_t a0, uint64_t a1, uint64_t a2) {
    if (!g_trace) return;
    char buf[256];
    int n = snprintf(
        buf, sizeof(buf),
        "[trace tid=%d] %s(#%llu, 0x%llx, 0x%llx, 0x%llx) = %lld\n",
        (int)trap_get_guest_tid(),
        name, (unsigned long long)nr,
        (unsigned long long)a0, (unsigned long long)a1, (unsigned long long)a2,
        (long long)ret
    );
    if (n > 0) {
        size_t len = (size_t)n < sizeof(buf) ? (size_t)n : sizeof(buf) - 1;
        (void)write(STDERR_FILENO, buf, len);
    }
}

static int map_linux_clock(uint64_t clk_id, clockid_t *out) {
    switch (clk_id) {
    case 0:
    case 5:
        *out = CLOCK_REALTIME;
        return 0;
    case 1:
    case 6:
        *out = CLOCK_MONOTONIC;
        return 0;
    case 2:
        *out = CLOCK_PROCESS_CPUTIME_ID;
        return 0;
    case 3:
        *out = CLOCK_THREAD_CPUTIME_ID;
        return 0;
    case 4:
        *out = CLOCK_MONOTONIC_RAW;
        return 0;
    case 7:
        *out = CLOCK_UPTIME_RAW;
        return 0;
    default:
        return -1;
    }
}

static int64_t sys_brk(uint64_t addr) {
    pthread_mutex_lock(&g_brk_lock);
    if (g_brk_base == 0) {
        void *arena = mmap(NULL, BRK_ARENA_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (arena == MAP_FAILED) {
            int64_t cur = (int64_t)g_brk_cur;
            pthread_mutex_unlock(&g_brk_lock);
            return cur;
        }
        g_brk_base = (uint64_t)(uintptr_t)arena;
        g_brk_cur = g_brk_base;
        g_brk_end = g_brk_base + BRK_ARENA_SIZE;
        vfs_record_vma(g_brk_base, g_brk_end, PROT_READ | PROT_WRITE, "[heap]");
    }
    if (addr >= g_brk_base && addr <= g_brk_end) {
        g_brk_cur = addr;
    }
    int64_t cur = (int64_t)g_brk_cur;
    pthread_mutex_unlock(&g_brk_lock);
    return cur;
}

/* 4 KiB-on-16 KiB sub-page permission tracker for linker64 / ART .so loading */
#define SUBPAGE_HASH_CAP 16384u

typedef struct {
    uintptr_t page_base; /* 0 = empty, ~0ULL = tombstone */
    uint8_t   sub_prot[4];
    uint8_t   mapped_mask; /* bits 0..3 for live 4 KiB sub-pages */
} SubpageSlot;

static SubpageSlot g_subpages[SUBPAGE_HASH_CAP];
static pthread_mutex_t g_subpage_lock = PTHREAD_MUTEX_INITIALIZER;

static inline uint32_t subpage_hash(uintptr_t page_base) {
    uint64_t x = (uint64_t)(page_base >> 14);
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    return (uint32_t)(x & (SUBPAGE_HASH_CAP - 1u));
}

static SubpageSlot *subpage_find_locked(uintptr_t page_base) {
    uint32_t idx = subpage_hash(page_base);
    for (uint32_t step = 0; step < SUBPAGE_HASH_CAP; step++) {
        uint32_t slot = (idx + step) & (SUBPAGE_HASH_CAP - 1u);
        uintptr_t k = g_subpages[slot].page_base;
        if (k == 0) return NULL;
        if (k == page_base) return &g_subpages[slot];
    }
    return NULL;
}

static SubpageSlot *subpage_get_or_insert_locked(
    uintptr_t page_base,
    uint8_t default_prot,
    uint8_t default_mask,
    bool *created
) {
    uint32_t idx = subpage_hash(page_base);
    SubpageSlot *first_tomb = NULL;
    for (uint32_t step = 0; step < SUBPAGE_HASH_CAP; step++) {
        uint32_t slot = (idx + step) & (SUBPAGE_HASH_CAP - 1u);
        uintptr_t k = g_subpages[slot].page_base;
        if (k == page_base) {
            if (created) *created = false;
            return &g_subpages[slot];
        }
        if (k == ~(uintptr_t)0 && !first_tomb) {
            first_tomb = &g_subpages[slot];
        }
        if (k == 0) {
            SubpageSlot *dst = first_tomb ? first_tomb : &g_subpages[slot];
            dst->page_base = page_base;
            dst->mapped_mask = default_mask;
            for (int i = 0; i < 4; i++) dst->sub_prot[i] = default_prot;
            if (created) *created = true;
            return dst;
        }
    }
    if (first_tomb) {
        first_tomb->page_base = page_base;
        first_tomb->mapped_mask = default_mask;
        for (int i = 0; i < 4; i++) first_tomb->sub_prot[i] = default_prot;
        if (created) *created = true;
        return first_tomb;
    }
    return NULL;
}

static int apply_host_page_prot_val(uintptr_t page_base, size_t psz, uint8_t u) {
    if ((u & PROT_EXEC) && (u & PROT_WRITE)) {
        trap_register_wx_page((void *)page_base, psz);
        return mprotect((void *)page_base, psz, PROT_READ | PROT_WRITE);
    }
    trap_unregister_wx_page((void *)page_base, psz);
    if (u & PROT_EXEC) {
        int r = mprotect((void *)page_base, psz, PROT_READ | PROT_EXEC);
        if (r == 0) sys_icache_invalidate((void *)page_base, psz);
        return r;
    }
    if (u & PROT_WRITE) {
        return mprotect((void *)page_base, psz, PROT_READ | PROT_WRITE);
    }
    if (u & PROT_READ) {
        return mprotect((void *)page_base, psz, PROT_READ);
    }
    return mprotect((void *)page_base, psz, PROT_NONE);
}

static int subpage_apply_locked(SubpageSlot *s, size_t psz) {
    uint8_t u = 0;
    for (int i = 0; i < 4; i++) {
        if (s->mapped_mask & (1u << i)) {
            u |= s->sub_prot[i];
        }
    }
    if (trap_overlaps_pinned_rw(s->page_base, psz)) {
        u |= (PROT_READ | PROT_WRITE);
    }
    return apply_host_page_prot_val(s->page_base, psz, u);
}

static void rewrite_elf_fd_exec_range(int fd, off_t file_offset, uintptr_t map_addr, size_t map_len, bool trap_tls) {
    Elf64_Ehdr eh;
    if (pread(fd, &eh, sizeof(eh), 0) != (ssize_t)sizeof(eh) ||
        eh.e_ident[0] != 0x7F || eh.e_ident[1] != 'E' || eh.e_ident[2] != 'L' || eh.e_ident[3] != 'F' ||
        eh.e_shoff == 0 || eh.e_shnum == 0 || eh.e_shnum > 256 || eh.e_shentsize < sizeof(Elf64_Shdr)) {
        rewrite_code_range((uint32_t *)map_addr, map_len / 4, trap_tls, NULL);
        return;
    }
    bool any_exec_sec = false;
    uint64_t map_fstart = (uint64_t)file_offset;
    uint64_t map_fend = map_fstart + (uint64_t)map_len;
    for (uint16_t i = 0; i < eh.e_shnum; i++) {
        Elf64_Shdr sh;
        off_t sh_pos = (off_t)(eh.e_shoff + (uint64_t)i * eh.e_shentsize);
        if (pread(fd, &sh, sizeof(sh), sh_pos) != (ssize_t)sizeof(sh)) continue;
        if (!(sh.sh_flags & SHF_EXECINSTR) || sh.sh_size < 4) continue;
        any_exec_sec = true;
        uint64_t s = sh.sh_offset > map_fstart ? sh.sh_offset : map_fstart;
        uint64_t e = (sh.sh_offset + sh.sh_size) < map_fend ? (sh.sh_offset + sh.sh_size) : map_fend;
        if (e > s + 3) {
            uint64_t rel = (s - map_fstart) & ~3ULL;
            size_t cnt = (size_t)((e - (map_fstart + rel)) / 4);
            rewrite_code_range((uint32_t *)(map_addr + rel), cnt, trap_tls, NULL);
        }
    }
    if (!any_exec_sec) {
        rewrite_code_range((uint32_t *)map_addr, map_len / 4, trap_tls, NULL);
    }
}

static int64_t sys_mmap(uint64_t addr, uint64_t len, uint64_t prot, uint64_t lflags, int64_t fd, uint64_t offset) {
    if (len == 0) return -L_EINVAL;
    if (!(lflags & L_MAP_ANONYMOUS) && fd >= 0 && binder_is_fd((int)fd)) {
        return binder_mmap((int)fd, (size_t)len);
    }
    size_t psz = (size_t)getpagesize();
    size_t aligned_len = (size_t)((len + psz - 1) & ~(uint64_t)(psz - 1));

    int dflags = 0;
    if (lflags & L_MAP_SHARED) dflags |= MAP_SHARED;
    if (lflags & L_MAP_PRIVATE) dflags |= MAP_PRIVATE;
    if (lflags & L_MAP_FIXED) dflags |= MAP_FIXED;
    if (lflags & L_MAP_ANONYMOUS) {
        dflags |= MAP_ANON;
        fd = -1;
        offset = 0;
    }

    bool wants_exec = (prot & PROT_EXEC) != 0;
    uint8_t req_prot = (uint8_t)(prot & (PROT_READ | PROT_WRITE | PROT_EXEC));
    uintptr_t req_addr = untag_ptr(addr);
    size_t len_4k = (size_t)((len + 4095ULL) & ~4095ULL);

    bool is_display_map = !(lflags & L_MAP_ANONYMOUS) && fd >= 0 && display_bridge_is_display_fd((int)fd);
    bool need_subpage = !is_display_map && ((lflags & L_MAP_FIXED) != 0) &&
                        (((req_addr & (psz - 1)) != 0) ||
                         ((len & (psz - 1)) != 0) ||
                         (!(lflags & L_MAP_ANONYMOUS) && ((offset & (psz - 1)) != 0)) ||
                         wants_exec);

    if (need_subpage && len_4k <= (64ULL * 1024 * 1024)) {
        uintptr_t page_start = req_addr & ~(psz - 1);
        uintptr_t page_end = (req_addr + len_4k + psz - 1) & ~(psz - 1);
        size_t span = (size_t)(page_end - page_start);

        if (mprotect((void *)page_start, span, PROT_READ | PROT_WRITE) != 0) {
            void *fresh = mmap((void *)page_start, span, PROT_READ | PROT_WRITE,
                               MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
            if (fresh == MAP_FAILED) {
                return darwin_errno_to_linux(errno);
            }
        }

        if (!(lflags & L_MAP_ANONYMOUS) && fd >= 0) {
            size_t total = 0;
            while (total < (size_t)len) {
                ssize_t n = pread((int)fd, (uint8_t *)req_addr + total,
                                  (size_t)len - total, (off_t)offset + (off_t)total);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    return darwin_errno_to_linux(errno);
                }
                if (n == 0) break;
                total += (size_t)n;
            }
            if (total < len_4k) {
                memset((uint8_t *)req_addr + total, 0, len_4k - total);
            }
        } else {
            memset((void *)req_addr, 0, len_4k);
        }

        if (wants_exec) {
            x18_emu_clear_range(req_addr, req_addr + len_4k);
            if (!(lflags & L_MAP_ANONYMOUS) && fd >= 0) {
                rewrite_elf_fd_exec_range((int)fd, (off_t)offset, req_addr, (size_t)len, g_trap_tls);
            } else {
                rewrite_code_range((uint32_t *)req_addr, len_4k / 4, g_trap_tls, NULL);
            }
        }

        pthread_mutex_lock(&g_subpage_lock);
        for (uintptr_t p = page_start; p < page_end; p += psz) {
            bool created = false;
            SubpageSlot *s = subpage_get_or_insert_locked(p, 0, 0x0Fu, &created);
            if (s) {
                for (int q = 0; q < 4; q++) {
                    uintptr_t q_start = p + (size_t)q * 4096u;
                    uintptr_t q_end = q_start + 4096u;
                    if (q_end > req_addr && q_start < req_addr + len_4k) {
                        s->mapped_mask |= (uint8_t)(1u << q);
                        s->sub_prot[q] = req_prot;
                    }
                }
                if (subpage_apply_locked(s, psz) < 0 && g_trace) {
                    fprintf(stderr, "[subpage] apply failed at 0x%llx errno=%d\n",
                            (unsigned long long)p, errno);
                }
            }
        }
        pthread_mutex_unlock(&g_subpage_lock);

        vfs_record_vma((uint64_t)req_addr, (uint64_t)(req_addr + len_4k),
                       (int)req_prot, (dflags & MAP_ANON) ? "" : "[mapped]");
        return (int64_t)req_addr;
    }

    int map_prot = (int)req_prot;
    if (wants_exec && (dflags & MAP_ANON)) {
        map_prot = PROT_READ | PROT_WRITE;
    }

    if (!is_display_map && !(dflags & MAP_ANON) && fd >= 0 && (wants_exec || (offset & (psz - 1)) != 0)) {
        int anon_flags = MAP_PRIVATE | MAP_ANON | ((lflags & L_MAP_FIXED) ? MAP_FIXED : 0);
        void *res = mmap(untag_void(addr), aligned_len, PROT_READ | PROT_WRITE, anon_flags, -1, 0);
        if (res == MAP_FAILED) {
            return darwin_errno_to_linux(errno);
        }
        size_t total = 0;
        while (total < (size_t)len) {
            ssize_t n = pread((int)fd, (uint8_t *)res + total, (size_t)len - total, (off_t)offset + (off_t)total);
            if (n < 0) {
                if (errno == EINTR) continue;
                int err = errno;
                munmap(res, aligned_len);
                return darwin_errno_to_linux(err);
            }
            if (n == 0) break;
            total += (size_t)n;
        }
        if (total < aligned_len) {
            memset((uint8_t *)res + total, 0, aligned_len - total);
        }
        if (wants_exec) {
            x18_emu_clear_range((uintptr_t)res, (uintptr_t)res + aligned_len);
            rewrite_elf_fd_exec_range((int)fd, (off_t)offset, (uintptr_t)res, (size_t)len, g_trap_tls);
        }
        apply_host_page_prot_val((uintptr_t)res, aligned_len, req_prot);
        vfs_record_vma((uint64_t)(uintptr_t)res, (uint64_t)(uintptr_t)res + aligned_len,
                       (int)req_prot, "[mapped]");
        return (int64_t)(uintptr_t)res;
    }

    void *res = mmap(untag_void(addr), aligned_len, map_prot, dflags, (int)fd, (off_t)offset);
    if (res == MAP_FAILED) {
        return darwin_errno_to_linux(errno);
    }

    vfs_record_vma((uint64_t)(uintptr_t)res, (uint64_t)(uintptr_t)res + aligned_len,
                   (int)req_prot, (dflags & MAP_ANON) ? "" : "[mapped]");

    if (wants_exec) {
        if (dflags & MAP_ANON) {
            trap_register_wx_page(res, aligned_len);
        } else {
            if (mprotect(res, aligned_len, PROT_READ | PROT_WRITE) == 0) {
                rewrite_code_range((uint32_t *)res, aligned_len / 4, g_trap_tls, NULL);
                mprotect(res, aligned_len, map_prot);
                sys_icache_invalidate(res, aligned_len);
            }
        }
    }
    if ((lflags & L_MAP_FIXED) && aligned_len <= (16ULL * 1024 * 1024)) {
        uintptr_t pbase = (uintptr_t)res;
        pthread_mutex_lock(&g_subpage_lock);
        for (uintptr_t p = pbase; p < pbase + aligned_len; p += psz) {
            SubpageSlot *s = subpage_find_locked(p);
            if (s) {
                s->mapped_mask = 0x0Fu;
                for (int q = 0; q < 4; q++) s->sub_prot[q] = req_prot;
            }
        }
        pthread_mutex_unlock(&g_subpage_lock);
    }
    if (!wants_exec && len_4k <= (1024ULL * 1024) && (len & (psz - 1)) != 0) {
        /* Track small non-16K-aligned allocations so trailing sub-pages stay unmapped on 4K guard mprotect */
        uintptr_t pbase = (uintptr_t)res;
        uintptr_t pend = pbase + aligned_len;
        pthread_mutex_lock(&g_subpage_lock);
        for (uintptr_t p = pbase; p < pend; p += psz) {
            bool created = false;
            SubpageSlot *s = subpage_get_or_insert_locked(p, 0, 0, &created);
            if (s) {
                for (int q = 0; q < 4; q++) {
                    uintptr_t q_start = p + (size_t)q * 4096u;
                    uintptr_t q_end = q_start + 4096u;
                    if (q_end > pbase && q_start < pbase + len_4k) {
                        s->mapped_mask |= (uint8_t)(1u << q);
                        s->sub_prot[q] = req_prot;
                    } else {
                        s->mapped_mask &= (uint8_t)~(1u << q);
                        s->sub_prot[q] = 0;
                    }
                }
            }
        }
        pthread_mutex_unlock(&g_subpage_lock);
    }
    return (int64_t)(uintptr_t)res;
}

static int64_t sys_futex(uint64_t uaddr, uint64_t op, uint32_t val, uint64_t timeout_ptr, uint64_t uaddr2, uint32_t val3) {
    uaddr = (uint64_t)untag_ptr(uaddr);
    timeout_ptr = timeout_ptr ? (uint64_t)untag_ptr(timeout_ptr) : 0;
    uint32_t cmd = (uint32_t)(op & 0x7Fu);
    bool is_realtime = (op & 256u) != 0; /* FUTEX_CLOCK_REALTIME */
    FutexBucket *b = futex_bucket_for(uaddr);

    if (cmd == 0 /* FUTEX_WAIT */ || cmd == 9 /* FUTEX_WAIT_BITSET */) {
        pthread_mutex_lock(&b->mu);
        uint32_t cur = __atomic_load_n((uint32_t *)(uintptr_t)uaddr, __ATOMIC_SEQ_CST);
        if (cur != val) {
            pthread_mutex_unlock(&b->mu);
            return -L_EAGAIN;
        }
        int rc = 0;
        if (timeout_ptr != 0) {
            const struct linux_timespec *ts = (const struct linux_timespec *)(uintptr_t)timeout_ptr;
            struct timespec abs_ts;
            if (cmd == 9) {
                if (is_realtime) {
                    abs_ts.tv_sec = (time_t)ts->tv_sec;
                    abs_ts.tv_nsec = (long)ts->tv_nsec;
                } else {
                    struct timespec now_mono, now_rt;
                    clock_gettime(CLOCK_MONOTONIC, &now_mono);
                    clock_gettime(CLOCK_REALTIME, &now_rt);
                    int64_t dsec = ts->tv_sec - (int64_t)now_mono.tv_sec;
                    int64_t dnsec = ts->tv_nsec - (int64_t)now_mono.tv_nsec;
                    if (dnsec < 0) {
                        dsec -= 1;
                        dnsec += 1000000000L;
                    }
                    abs_ts.tv_sec = now_rt.tv_sec + (time_t)dsec;
                    abs_ts.tv_nsec = now_rt.tv_nsec + (long)dnsec;
                    if (abs_ts.tv_nsec >= 1000000000L) {
                        abs_ts.tv_sec += 1;
                        abs_ts.tv_nsec -= 1000000000L;
                    }
                }
            } else {
                clock_gettime(CLOCK_REALTIME, &abs_ts);
                abs_ts.tv_sec += (time_t)ts->tv_sec;
                abs_ts.tv_nsec += (long)ts->tv_nsec;
                if (abs_ts.tv_nsec >= 1000000000L) {
                    abs_ts.tv_sec += 1;
                    abs_ts.tv_nsec -= 1000000000L;
                }
            }
            rc = pthread_cond_timedwait(&b->cv, &b->mu, &abs_ts);
        } else {
            rc = pthread_cond_wait(&b->cv, &b->mu);
        }
        pthread_mutex_unlock(&b->mu);
        return rc == ETIMEDOUT ? -L_ETIMEDOUT : 0;
    }

    if (cmd == 1 /* FUTEX_WAKE */ || cmd == 10 /* FUTEX_WAKE_BITSET */) {
        pthread_mutex_lock(&b->mu);
        if (val <= 1) {
            pthread_cond_signal(&b->cv);
        } else {
            pthread_cond_broadcast(&b->cv);
        }
        pthread_mutex_unlock(&b->mu);
        return (int64_t)val;
    }

    if (cmd == 3 /* FUTEX_REQUEUE */ || cmd == 4 /* FUTEX_CMP_REQUEUE */) {
        if (cmd == 4) {
            uint32_t cur = __atomic_load_n((uint32_t *)(uintptr_t)uaddr, __ATOMIC_SEQ_CST);
            if (cur != val3) return -L_EAGAIN;
        }
        pthread_mutex_lock(&b->mu);
        pthread_cond_broadcast(&b->cv);
        pthread_mutex_unlock(&b->mu);
        if (uaddr2) {
            linux_futex_wake_addr(uaddr2, INT32_MAX);
        }
        return (int64_t)val;
    }

    return -L_ENOSYS;
}

void linux_syscalls_init(const LoadedELF *elf, bool trace, bool trap_tls) {
    g_elf = *elf;
    g_trace = trace;
    g_trap_tls = trap_tls;
    g_brk_base = 0;
    g_brk_cur = 0;
    g_brk_end = 0;
}

int64_t linux_syscall_handle(
    ucontext_t *uc,
    _STRUCT_ARM_THREAD_STATE64 *ss,
    bool *exited,
    bool *thread_exit,
    int *exit_code,
    bool *signal_dispatched
) {
    uint64_t nr = ss->__x[8];
    uint64_t a0 = ss->__x[0];
    uint64_t a1 = ss->__x[1];
    uint64_t a2 = ss->__x[2];
    uint64_t a3 = ss->__x[3];
    uint64_t a4 = ss->__x[4];
    uint64_t a5 = ss->__x[5];

    *exited = false;
    *thread_exit = false;
    *exit_code = 0;
    *signal_dispatched = false;
    int64_t ret = -L_ENOSYS;
    const char *name = "unknown";

    if (g_trace && (nr == 215 || nr == 222 || nr == 226 || nr == 221 || nr == 129 || nr == 131)) {
        char pbuf[160];
        int pn = snprintf(pbuf, sizeof(pbuf),
                          "[pre tid=%d] nr=%llu (0x%llx, 0x%llx, 0x%llx, 0x%llx)\n",
                          (int)trap_get_guest_tid(), (unsigned long long)nr,
                          (unsigned long long)a0, (unsigned long long)a1,
                          (unsigned long long)a2, (unsigned long long)a3);
        if (pn > 0) (void)write(STDERR_FILENO, pbuf, (size_t)pn);
    }

    switch (nr) {
    case 8:  /* getxattr */
    case 9:  /* lgetxattr */
    case 10: /* fgetxattr */
        name = "getxattr";
        ret = -L_ENODATA;
        break;
    case 17: { /* getcwd */
        name = "getcwd";
        char *buf = (char *)untag_void(a0);
        size_t sz = (size_t)a1;
        if (!getcwd(buf, sz)) {
            ret = darwin_errno_to_linux(errno);
        } else {
            ret = (int64_t)(strlen(buf) + 1);
        }
        break;
    }
    case 19: /* eventfd2 */
        name = "eventfd2";
        ret = net_sys_eventfd2(a0, a1);
        break;
    case 20: /* epoll_create1 */
        name = "epoll_create1";
        ret = net_sys_epoll_create1(a0);
        break;
    case 21: /* epoll_ctl */
        name = "epoll_ctl";
        ret = net_sys_epoll_ctl((int)a0, (int)a1, (int)a2, a3);
        break;
    case 22: /* epoll_pwait */
        name = "epoll_pwait";
        ret = net_sys_epoll_pwait((int)a0, a1, (int)a2, (int)a3);
        break;
    case 23: { /* dup */
        name = "dup";
        int fd = dup((int)a0);
        ret = fd < 0 ? darwin_errno_to_linux(errno) : fd;
        break;
    }
    case 24: { /* dup3 */
        name = "dup3";
        if ((int)a0 == (int)a1) {
            ret = -L_EINVAL;
            break;
        }
        int fd = dup2((int)a0, (int)a1);
        if (fd < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            if (a2 & L_O_CLOEXEC) fcntl(fd, F_SETFD, FD_CLOEXEC);
            ret = fd;
        }
        break;
    }
    case 25: { /* fcntl */
        name = "fcntl";
        int fd = (int)a0;
        int cmd = (int)a1;
        switch (cmd) {
        case 0:
            ret = fcntl(fd, F_DUPFD, (int)a2);
            if (ret < 0) ret = darwin_errno_to_linux(errno);
            break;
        case 1030:
            ret = fcntl(fd, F_DUPFD_CLOEXEC, (int)a2);
            if (ret < 0) ret = darwin_errno_to_linux(errno);
            break;
        case 1:
            ret = fcntl(fd, F_GETFD);
            if (ret < 0) ret = darwin_errno_to_linux(errno);
            break;
        case 2:
            ret = fcntl(fd, F_SETFD, (int)a2);
            if (ret < 0) ret = darwin_errno_to_linux(errno);
            break;
        case 3: {
            int fl = fcntl(fd, F_GETFL);
            ret = fl < 0 ? darwin_errno_to_linux(errno) : darwin_open_flags_to_linux(fl);
            break;
        }
        case 4: {
            int r = fcntl(fd, F_SETFL, linux_open_flags_to_darwin((int)a2));
            ret = r < 0 ? darwin_errno_to_linux(errno) : r;
            break;
        }
        default:
            ret = -L_EINVAL;
            break;
        }
        break;
    }
    case 26: { /* inotify_init1 */
        name = "inotify_init1";
        int kq = kqueue();
        if (kq < 0) ret = darwin_errno_to_linux(errno);
        else {
            if (a0 & L_O_CLOEXEC) fcntl(kq, F_SETFD, FD_CLOEXEC);
            ret = kq;
        }
        break;
    }
    case 29: { /* ioctl */
        name = "ioctl";
        int fd = (int)a0;
        uint64_t req = a1;
        if (binder_is_fd(fd)) {
            ret = binder_ioctl(fd, req, a2);
            break;
        }
        if (ashmem_is_fd(fd)) {
            ret = ashmem_ioctl(fd, req, a2);
            break;
        }
        if (display_bridge_is_display_fd(fd)) {
            ret = display_bridge_ioctl(fd, req, a2);
            break;
        }
        if (req == 0x5401 /* TCGETS */) {
            if (isatty(fd)) {
                if (a2) memset(untag_void(a2), 0, 36);
                ret = 0;
            } else {
                ret = -L_ENOTTY;
            }
        } else if (req == 0x5413 /* TIOCGWINSZ */) {
            struct winsize ws;
            if (ioctl(fd, TIOCGWINSZ, &ws) == 0 && a2) {
                memcpy(untag_void(a2), &ws, sizeof(ws));
                ret = 0;
            } else {
                ret = darwin_errno_to_linux(errno);
            }
        } else if (req == 0x5421 /* FIONBIO */) {
            int nb = a2 ? *(int *)untag_void(a2) : 0;
            int fl = fcntl(fd, F_GETFL);
            if (fl < 0) {
                ret = darwin_errno_to_linux(errno);
            } else {
                int r = fcntl(fd, F_SETFL, nb ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK));
                ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
            }
        } else {
            ret = -L_ENOTTY;
        }
        break;
    }
    case 32: { /* flock */
        name = "flock";
        int r = flock((int)a0, (int)a1);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 34: { /* mkdirat */
        name = "mkdirat";
        char host[PATH_MAX];
        vfs_resolve_path((int)a0, untag_cstr(a1), host, sizeof(host));
        int r = mkdirat(linux_dirfd_to_darwin((int)a0), host, (mode_t)a2);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 35: { /* unlinkat */
        name = "unlinkat";
        char host[PATH_MAX];
        vfs_resolve_path((int)a0, untag_cstr(a1), host, sizeof(host));
        int df = (a2 & L_AT_REMOVEDIR) ? AT_REMOVEDIR : 0;
        int r = unlinkat(linux_dirfd_to_darwin((int)a0), host, df);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 36: { /* symlinkat */
        name = "symlinkat";
        char host_link[PATH_MAX];
        vfs_resolve_path((int)a1, untag_cstr(a2), host_link, sizeof(host_link));
        int r = symlinkat(untag_cstr(a0), linux_dirfd_to_darwin((int)a1), host_link);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 38: { /* renameat */
        name = "renameat";
        char h_old[PATH_MAX], h_new[PATH_MAX];
        vfs_resolve_path((int)a0, untag_cstr(a1), h_old, sizeof(h_old));
        vfs_resolve_path((int)a2, untag_cstr(a3), h_new, sizeof(h_new));
        int r = renameat(linux_dirfd_to_darwin((int)a0), h_old,
                         linux_dirfd_to_darwin((int)a2), h_new);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 43: { /* statfs */
        name = "statfs";
        char host[PATH_MAX];
        vfs_resolve_path(L_AT_FDCWD, untag_cstr(a0), host, sizeof(host));
        struct statfs ds;
        if (statfs(host, &ds) < 0) ret = darwin_errno_to_linux(errno);
        else {
            darwin_statfs_to_linux(&ds, (struct linux_statfs *)untag_void(a1));
            ret = 0;
        }
        break;
    }
    case 44: { /* fstatfs */
        name = "fstatfs";
        struct statfs ds;
        if (fstatfs((int)a0, &ds) < 0) ret = darwin_errno_to_linux(errno);
        else {
            darwin_statfs_to_linux(&ds, (struct linux_statfs *)untag_void(a1));
            ret = 0;
        }
        break;
    }
    case 46: { /* ftruncate */
        name = "ftruncate";
        int r = ftruncate((int)a0, (off_t)a1);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 48: { /* faccessat */
        name = "faccessat";
        const char *gpath = untag_cstr(a1);
        if (binder_is_device_path(gpath) || display_bridge_is_device_path(gpath) || strcmp(gpath, "/dev/ashmem") == 0) {
            ret = 0;
            break;
        }
        char host[PATH_MAX];
        VfsKind kind = vfs_resolve_path((int)a0, gpath, host, sizeof(host));
        if (kind != VFS_HOST_PATH) {
            ret = 0;
            break;
        }
        int r = faccessat(linux_dirfd_to_darwin((int)a0), host, (int)a2, 0);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 49: { /* chdir */
        name = "chdir";
        char host[PATH_MAX];
        vfs_resolve_path(L_AT_FDCWD, untag_cstr(a0), host, sizeof(host));
        int r = chdir(host);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 50: { /* fchdir */
        name = "fchdir";
        int r = fchdir((int)a0);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 52: { /* fchmod */
        name = "fchmod";
        int r = fchmod((int)a0, (mode_t)a1);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 53: { /* fchmodat */
        name = "fchmodat";
        char host[PATH_MAX];
        vfs_resolve_path((int)a0, untag_cstr(a1), host, sizeof(host));
        int r = fchmodat(linux_dirfd_to_darwin((int)a0), host, (mode_t)a2, 0);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 54: { /* fchownat */
        name = "fchownat";
        char host[PATH_MAX];
        vfs_resolve_path((int)a0, untag_cstr(a1), host, sizeof(host));
        int df = (a4 & L_AT_SYMLINK_NOFOLLOW) ? AT_SYMLINK_NOFOLLOW : 0;
        int r = fchownat(linux_dirfd_to_darwin((int)a0), host, (uid_t)a2, (gid_t)a3, df);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 55: { /* fchown */
        name = "fchown";
        int r = fchown((int)a0, (uid_t)a1, (gid_t)a2);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 56: { /* openat */
        name = "openat";
        const char *gpath = untag_cstr(a1);
        int dflags = linux_open_flags_to_darwin((int)a2);
        if (binder_is_device_path(gpath)) {
            int fd = binder_open(dflags);
            ret = fd < 0 ? darwin_errno_to_linux(errno) : fd;
            break;
        }
        if (strcmp(gpath, "/dev/ashmem") == 0) {
            int fd = ashmem_open_fd(dflags);
            ret = fd < 0 ? darwin_errno_to_linux(errno) : fd;
            break;
        }
        if (display_bridge_is_device_path(gpath)) {
            int fd = display_bridge_open_device(gpath, dflags);
            ret = fd < 0 ? darwin_errno_to_linux(errno) : fd;
            break;
        }
        char host[PATH_MAX];
        VfsKind kind = vfs_resolve_path((int)a0, gpath, host, sizeof(host));
        if (kind != VFS_HOST_PATH) {
            int fd = vfs_open_synthetic(kind, dflags);
            ret = fd < 0 ? darwin_errno_to_linux(errno) : fd;
            break;
        }
        int fd = openat(linux_dirfd_to_darwin((int)a0), host, dflags, (mode_t)a3);
        ret = fd < 0 ? darwin_errno_to_linux(errno) : fd;
        break;
    }
    case 57: { /* close */
        name = "close";
        int fd = (int)a0;
        dir_handle_close_fd(fd);
        ashmem_close_fd(fd);
        display_bridge_close_fd(fd);
        if (binder_close(fd)) {
            ret = 0;
            break;
        }
        if (net_handle_close(fd)) {
            ret = 0;
            break;
        }
        int r = close(fd);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 59: { /* pipe2 */
        name = "pipe2";
        int fds[2];
        if (pipe(fds) < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            if (a1 & L_O_CLOEXEC) {
                fcntl(fds[0], F_SETFD, FD_CLOEXEC);
                fcntl(fds[1], F_SETFD, FD_CLOEXEC);
            }
            if (a1 & L_O_NONBLOCK) {
                fcntl(fds[0], F_SETFL, O_NONBLOCK);
                fcntl(fds[1], F_SETFL, O_NONBLOCK);
            }
            memcpy(untag_void(a0), fds, sizeof(fds));
            ret = 0;
        }
        break;
    }
    case 61: /* getdents64 */
        name = "getdents64";
        ret = sys_getdents64((int)a0, a1, (size_t)a2);
        break;
    case 62: { /* lseek */
        name = "lseek";
        if (a1 == 0 && (int)a2 == SEEK_SET) {
            dir_handle_rewind_fd((int)a0);
        }
        off_t r = lseek((int)a0, (off_t)a1, (int)a2);
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 63: { /* read */
        name = "read";
        int fd = (int)a0;
        void *buf = untag_void(a1);
        if (net_eventfd_is_fd(fd)) {
            ret = net_eventfd_read(fd, buf, (size_t)a2);
            break;
        }
        if (display_bridge_is_input_fd(fd)) {
            ret = display_bridge_read_input(fd, buf, (size_t)a2);
            break;
        }
        ssize_t r = read(fd, buf, (size_t)a2);
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 64: { /* write */
        name = "write";
        int fd = (int)a0;
        const void *buf = untag_void(a1);
        if (net_eventfd_is_fd(fd)) {
            ret = net_eventfd_write(fd, buf, (size_t)a2);
            break;
        }
        ssize_t r = write(fd, buf, (size_t)a2);
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 65: { /* readv */
        name = "readv";
        ssize_t r = do_untagged_iov((int)a0, a1, (int)a2, false);
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 66: { /* writev */
        name = "writev";
        ssize_t r = do_untagged_iov((int)a0, a1, (int)a2, true);
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 67: { /* pread64 */
        name = "pread64";
        ssize_t r = pread((int)a0, untag_void(a1), (size_t)a2, (off_t)a3);
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 68: { /* pwrite64 */
        name = "pwrite64";
        ssize_t r = pwrite((int)a0, untag_void(a1), (size_t)a2, (off_t)a3);
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 73: /* ppoll */
        name = "ppoll";
        ret = net_sys_ppoll(a0, a1, a2);
        break;
    case 78: { /* readlinkat */
        name = "readlinkat";
        const char *gpath = untag_cstr(a1);
        char *buf = (char *)untag_void(a2);
        size_t bufsiz = (size_t)a3;
        const char *fd_tail = NULL;
        if (gpath && strncmp(gpath, "/proc/self/fd/", 14) == 0) {
            fd_tail = gpath + 14;
        } else if (gpath && strncmp(gpath, "/proc/", 6) == 0) {
            const char *sl = strchr(gpath + 6, '/');
            if (sl && strncmp(sl, "/fd/", 4) == 0) {
                fd_tail = sl + 4;
            }
        }
        if (fd_tail && fd_tail[0] >= '0' && fd_tail[0] <= '9') {
            char *endp = NULL;
            long target_fd = strtol(fd_tail, &endp, 10);
            if (endp && *endp == '\0' && target_fd >= 0 && target_fd < 65536) {
                char fpath[PATH_MAX];
                if (fcntl((int)target_fd, F_GETPATH, fpath) == 0) {
                    const char *outp = fpath;
                    const char *sr = luros_get_sysroot();
                    if (sr && sr[0]) {
                        size_t sr_len = strlen(sr);
                        if (strncmp(outp, sr, sr_len) == 0 && outp[sr_len] == '/') {
                            outp += sr_len;
                        }
                    }
                    size_t len = strlen(outp);
                    size_t copy = len < bufsiz ? len : bufsiz;
                    memcpy(buf, outp, copy);
                    ret = (int64_t)copy;
                    break;
                }
            }
        }
        char host[PATH_MAX];
        VfsKind kind = vfs_resolve_path((int)a0, gpath, host, sizeof(host));
        if (kind == VFS_PROC_EXE && g_elf.exec_path) {
            const char *out_path = g_elf.exec_path;
            const char *sr = luros_get_sysroot();
            if (sr && sr[0]) {
                size_t sr_len = strlen(sr);
                if (strncmp(out_path, sr, sr_len) == 0 && out_path[sr_len] == '/') {
                    out_path += sr_len;
                }
            }
            size_t len = strlen(out_path);
            size_t copy = len < bufsiz ? len : bufsiz;
            memcpy(buf, out_path, copy);
            ret = (int64_t)copy;
        } else {
            ssize_t r = readlinkat(linux_dirfd_to_darwin((int)a0), host, buf, bufsiz);
            ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        }
        break;
    }
    case 79: { /* newfstatat */
        name = "newfstatat";
        char host[PATH_MAX];
        VfsKind kind = vfs_resolve_path((int)a0, untag_cstr(a1), host, sizeof(host));
        if (kind != VFS_HOST_PATH) {
            int fd = vfs_open_synthetic(kind, O_RDONLY);
            if (fd < 0) {
                ret = darwin_errno_to_linux(errno);
            } else {
                struct stat st;
                if (fstat(fd, &st) < 0) ret = darwin_errno_to_linux(errno);
                else {
                    darwin_stat_to_linux_aarch64(&st, (struct linux_aarch64_stat *)untag_void(a2));
                    ret = 0;
                }
                close(fd);
            }
            break;
        }
        struct stat st;
        int dflags = (a3 & L_AT_SYMLINK_NOFOLLOW) ? AT_SYMLINK_NOFOLLOW : 0;
        if (fstatat(linux_dirfd_to_darwin((int)a0), host, &st, dflags) < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            darwin_stat_to_linux_aarch64(&st, (struct linux_aarch64_stat *)untag_void(a2));
            ret = 0;
        }
        break;
    }
    case 80: { /* fstat */
        name = "fstat";
        struct stat st;
        if (fstat((int)a0, &st) < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            darwin_stat_to_linux_aarch64(&st, (struct linux_aarch64_stat *)untag_void(a1));
            ret = 0;
        }
        break;
    }
    case 82: /* fsync */
    case 83: { /* fdatasync */
        name = (nr == 82) ? "fsync" : "fdatasync";
        int r = fsync((int)a0);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 85: { /* timerfd_create */
        name = "timerfd_create";
        int kq = kqueue();
        if (kq < 0) ret = darwin_errno_to_linux(errno);
        else {
            if (a1 & L_O_CLOEXEC) fcntl(kq, F_SETFD, FD_CLOEXEC);
            ret = kq;
        }
        break;
    }
    case 86: /* timerfd_settime */
        name = "timerfd_settime";
        ret = 0;
        break;
    case 88: { /* utimensat */
        name = "utimensat";
        char host[PATH_MAX];
        vfs_resolve_path((int)a0, untag_cstr(a1), host, sizeof(host));
        struct timespec dts[2];
        const struct timespec *pts = NULL;
        if (a2) {
            const struct linux_timespec *lts = (const struct linux_timespec *)untag_void(a2);
            dts[0].tv_sec = (time_t)lts[0].tv_sec;
            dts[0].tv_nsec = (long)lts[0].tv_nsec;
            dts[1].tv_sec = (time_t)lts[1].tv_sec;
            dts[1].tv_nsec = (long)lts[1].tv_nsec;
            pts = dts;
        }
        int df = (a3 & L_AT_SYMLINK_NOFOLLOW) ? AT_SYMLINK_NOFOLLOW : 0;
        int r = utimensat(linux_dirfd_to_darwin((int)a0), host, pts, df);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 93: /* exit */
        name = "exit";
        *thread_exit = true;
        *exit_code = (int)(a0 & 0xFF);
        ret = 0;
        break;
    case 94: /* exit_group */
        name = "exit_group";
        *exited = true;
        *exit_code = (int)(a0 & 0xFF);
        ret = 0;
        break;
    case 95: { /* waitid */
        name = "waitid";
        int idtype = (int)a0;
        pid_t wpid = -1;
        if (idtype == 1 /* P_PID */) wpid = (pid_t)a1;
        else if (idtype == 2 /* P_PGID */) wpid = -(pid_t)a1;
        int dopt = 0;
        if (a3 & 1) dopt |= WNOHANG;
        if (a3 & 2) dopt |= WUNTRACED;
        int st = 0;
        pid_t r = wait4(wpid, &st, dopt, NULL);
        if (r < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            if (a2) {
                uint8_t *si = (uint8_t *)untag_void(a2);
                memset(si, 0, 128);
                if (r > 0) {
                    int32_t sig_no = 17; /* L_SIGCHLD */
                    int32_t code = 1;    /* CLD_EXITED */
                    int32_t status_val = 0;
                    if (WIFEXITED(st)) {
                        code = 1;
                        status_val = WEXITSTATUS(st);
                    } else if (WIFSIGNALED(st)) {
                        code = 2; /* CLD_KILLED */
                        status_val = trap_darwin_sig_to_linux(WTERMSIG(st));
                    } else if (WIFSTOPPED(st)) {
                        code = 5; /* CLD_STOPPED */
                        status_val = trap_darwin_sig_to_linux(WSTOPSIG(st));
                    }
                    int32_t pid32 = (int32_t)r;
                    uint32_t uid32 = luros_get_sysroot() ? 2000u : (uint32_t)getuid();
                    memcpy(si + 0, &sig_no, 4);
                    memcpy(si + 8, &code, 4);
                    memcpy(si + 16, &pid32, 4);
                    memcpy(si + 20, &uid32, 4);
                    memcpy(si + 24, &status_val, 4);
                }
            }
            ret = 0;
        }
        break;
    }
    case 96: /* set_tid_address */
        name = "set_tid_address";
        trap_set_clear_tid_addr((uint64_t)untag_ptr(a0));
        ret = (int64_t)trap_get_guest_tid();
        break;
    case 98: /* futex */
        name = "futex";
        ret = sys_futex(a0, a1, (uint32_t)a2, a3, a4, (uint32_t)a5);
        break;
    case 101: { /* nanosleep */
        name = "nanosleep";
        const struct linux_timespec *req = (const struct linux_timespec *)untag_void(a0);
        struct timespec dreq = { .tv_sec = (time_t)req->tv_sec, .tv_nsec = (long)req->tv_nsec };
        struct timespec drem = { 0, 0 };
        int r = nanosleep(&dreq, a1 ? &drem : NULL);
        if (r < 0) {
            if (a1 && errno == EINTR) {
                struct linux_timespec *rem = (struct linux_timespec *)untag_void(a1);
                rem->tv_sec = drem.tv_sec;
                rem->tv_nsec = drem.tv_nsec;
            }
            ret = darwin_errno_to_linux(errno);
        } else {
            ret = 0;
        }
        break;
    }
    case 113: { /* clock_gettime */
        name = "clock_gettime";
        clockid_t dclk = CLOCK_REALTIME;
        if (map_linux_clock(a0, &dclk) < 0) {
            ret = -L_EINVAL;
            break;
        }
        struct timespec ts;
        if (clock_gettime(dclk, &ts) < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            struct linux_timespec *out = (struct linux_timespec *)untag_void(a1);
            out->tv_sec = (int64_t)ts.tv_sec;
            out->tv_nsec = (int64_t)ts.tv_nsec;
            ret = 0;
        }
        break;
    }
    case 114: { /* clock_getres */
        name = "clock_getres";
        clockid_t dclk = CLOCK_REALTIME;
        if (map_linux_clock(a0, &dclk) < 0) {
            ret = -L_EINVAL;
            break;
        }
        struct timespec ts;
        if (clock_getres(dclk, &ts) < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            if (a1) {
                struct linux_timespec *out = (struct linux_timespec *)untag_void(a1);
                out->tv_sec = (int64_t)ts.tv_sec;
                out->tv_nsec = (int64_t)ts.tv_nsec;
            }
            ret = 0;
        }
        break;
    }
    case 120: /* sched_getscheduler */
        name = "sched_getscheduler";
        ret = 0;
        break;
    case 121: /* sched_getparam */
        name = "sched_getparam";
        if (a1) memset(untag_void(a1), 0, sizeof(int));
        ret = 0;
        break;
    case 123: { /* sched_getaffinity */
        name = "sched_getaffinity";
        size_t len = (size_t)a1;
        if (len == 0 || !a2) {
            ret = -L_EINVAL;
            break;
        }
        void *mask_ptr = untag_void(a2);
        memset(mask_ptr, 0, len);
        long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
        if (ncpu < 1) ncpu = 1;
        if (ncpu > 64) ncpu = 64;
        uint8_t *mask = (uint8_t *)mask_ptr;
        for (long i = 0; i < ncpu && (size_t)(i / 8) < len; i++) {
            mask[i / 8] |= (uint8_t)(1u << (i % 8));
        }
        ret = (int64_t)(len < sizeof(uint64_t) ? len : sizeof(uint64_t));
        break;
    }
    case 124: /* sched_yield */
        name = "sched_yield";
        sched_yield();
        ret = 0;
        break;
    case 125: /* sched_get_priority_max */
    case 126: /* sched_get_priority_min */
        name = (nr == 125) ? "sched_get_priority_max" : "sched_get_priority_min";
        ret = 0;
        break;
    case 129: { /* kill */
        name = "kill";
        pid_t target = (pid_t)a0;
        int lsig = (int)a1;
        if ((target == getpid() || target == 0) && lsig > 0) {
            int rc = trap_deliver_self_signal(ss, lsig);
            if (rc == 1) {
                *signal_dispatched = true;
                ret = 0;
                break;
            }
            if (rc == 0) {
                ret = 0;
                break;
            }
        }
        int dsig = trap_linux_sig_to_darwin(lsig);
        int r = kill(target, dsig);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 130: /* tkill */
    case 131: { /* tgkill */
        name = (nr == 130) ? "tkill" : "tgkill";
        int lsig = (nr == 130) ? (int)a1 : (int)a2;
        if (lsig > 0) {
            int rc = trap_deliver_self_signal(ss, lsig);
            if (rc == 1) {
                *signal_dispatched = true;
                ret = 0;
                break;
            }
            if (rc == 0) {
                ret = 0;
                break;
            }
            if (lsig == 6 /* SIGABRT */ || lsig == 9 /* SIGKILL */) {
                _exit(128 + trap_linux_sig_to_darwin(lsig));
            }
        }
        ret = 0;
        break;
    }
    case 132: /* sigaltstack */
        name = "sigaltstack";
        ret = 0;
        break;
    case 133: /* rt_sigsuspend */
        name = "rt_sigsuspend";
        ret = trap_rt_sigsuspend(uc, ss, a0, (size_t)a1, signal_dispatched);
        break;
    case 134: /* rt_sigaction */
        name = "rt_sigaction";
        ret = trap_rt_sigaction((int)a0, a1, a2);
        break;
    case 135: /* rt_sigprocmask */
        name = "rt_sigprocmask";
        ret = trap_rt_sigprocmask(uc, (int)a0, a1, a2, (size_t)a3);
        break;
    case 154: { /* setpgid */
        name = "setpgid";
        int r = setpgid((pid_t)a0, (pid_t)a1);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 155: { /* getpgid */
        name = "getpgid";
        pid_t r = getpgid((pid_t)a0);
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 157: { /* setsid */
        name = "setsid";
        pid_t r = setsid();
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 158: { /* getgroups */
        name = "getgroups";
        if (luros_get_sysroot()) {
            if ((int)a0 == 0) {
                ret = 1;
            } else if ((int)a0 >= 1 && a1) {
                uint32_t *g = (uint32_t *)untag_void(a1);
                g[0] = 2000u;
                ret = 1;
            } else {
                ret = -L_EINVAL;
            }
            break;
        }
        int r = getgroups((int)a0, (gid_t *)untag_void(a1));
        ret = r < 0 ? darwin_errno_to_linux(errno) : (int64_t)r;
        break;
    }
    case 160: { /* uname */
        name = "uname";
        struct linux_utsname *u = (struct linux_utsname *)untag_void(a0);
        memset(u, 0, sizeof(*u));
        snprintf(u->sysname, sizeof(u->sysname), "Linux");
        snprintf(u->nodename, sizeof(u->nodename), "luros-arm64");
        snprintf(u->release, sizeof(u->release), "6.1.0-luros");
        snprintf(u->version, sizeof(u->version), "#1 SMP PREEMPT");
        snprintf(u->machine, sizeof(u->machine), "aarch64");
        ret = 0;
        break;
    }
    case 163: /* getrlimit */
    case 261: { /* prlimit64 */
        name = (nr == 163) ? "getrlimit" : "prlimit64";
        int res_id = (nr == 163) ? (int)a0 : (int)a1;
        uint64_t new_ptr = (nr == 163) ? 0 : a2;
        uint64_t old_ptr = (nr == 163) ? a1 : a3;
        int d_res = -1;
        switch (res_id) {
        case 0: d_res = RLIMIT_CPU; break;
        case 1: d_res = RLIMIT_FSIZE; break;
        case 2: d_res = RLIMIT_DATA; break;
        case 3: d_res = RLIMIT_STACK; break;
        case 4: d_res = RLIMIT_CORE; break;
        case 5: d_res = RLIMIT_RSS; break;
        case 7: d_res = RLIMIT_NOFILE; break;
        case 9: d_res = RLIMIT_AS; break;
        default: break;
        }
        if (d_res < 0) {
            ret = -L_EINVAL;
            break;
        }
        if (old_ptr) {
            struct rlimit rl;
            if (getrlimit(d_res, &rl) < 0) {
                ret = darwin_errno_to_linux(errno);
                break;
            }
            struct linux_rlimit64 *out = (struct linux_rlimit64 *)untag_void(old_ptr);
            out->rlim_cur = (rl.rlim_cur == RLIM_INFINITY) ? UINT64_MAX : (uint64_t)rl.rlim_cur;
            out->rlim_max = (rl.rlim_max == RLIM_INFINITY) ? UINT64_MAX : (uint64_t)rl.rlim_max;
        }
        if (new_ptr) {
            const struct linux_rlimit64 *in = (const struct linux_rlimit64 *)untag_void(new_ptr);
            struct rlimit rl;
            rl.rlim_cur = (in->rlim_cur == UINT64_MAX) ? RLIM_INFINITY : (rlim_t)in->rlim_cur;
            rl.rlim_max = (in->rlim_max == UINT64_MAX) ? RLIM_INFINITY : (rlim_t)in->rlim_max;
            if (setrlimit(d_res, &rl) < 0) {
                ret = darwin_errno_to_linux(errno);
                break;
            }
        }
        ret = 0;
        break;
    }
    case 166: /* umask */
        name = "umask";
        ret = (int64_t)umask((mode_t)a0);
        break;
    case 167: /* prctl */
        name = "prctl";
        ret = 0;
        break;
    case 169: { /* gettimeofday */
        name = "gettimeofday";
        struct timeval tv;
        if (gettimeofday(&tv, NULL) < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            if (a0) {
                struct linux_timeval *ltv = (struct linux_timeval *)untag_void(a0);
                ltv->tv_sec = (int64_t)tv.tv_sec;
                ltv->tv_usec = (int64_t)tv.tv_usec;
            }
            ret = 0;
        }
        break;
    }
    case 172: /* getpid */
        name = "getpid";
        ret = (int64_t)getpid();
        break;
    case 173: /* getppid */
        name = "getppid";
        ret = (int64_t)getppid();
        break;
    case 174: /* getuid */
        name = "getuid";
        ret = luros_get_sysroot() ? 2000 : (int64_t)getuid();
        break;
    case 175: /* geteuid */
        name = "geteuid";
        ret = luros_get_sysroot() ? 2000 : (int64_t)geteuid();
        break;
    case 176: /* getgid */
        name = "getgid";
        ret = luros_get_sysroot() ? 2000 : (int64_t)getgid();
        break;
    case 177: /* getegid */
        name = "getegid";
        ret = luros_get_sysroot() ? 2000 : (int64_t)getegid();
        break;
    case 178: /* gettid */
        name = "gettid";
        ret = (int64_t)trap_get_guest_tid();
        break;
    case 179: { /* sysinfo */
        name = "sysinfo";
        struct linux_sysinfo *si = (struct linux_sysinfo *)untag_void(a0);
        memset(si, 0, sizeof(*si));
        struct timespec up;
        clock_gettime(CLOCK_UPTIME_RAW, &up);
        si->uptime = (int64_t)up.tv_sec;
        uint64_t total_ram = 6ULL * 1024 * 1024 * 1024;
        size_t sz = sizeof(total_ram);
        sysctlbyname("hw.memsize", &total_ram, &sz, NULL, 0);
        si->totalram = total_ram;
        vm_statistics64_data_t vm;
        mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
        if (host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&vm, &cnt) == KERN_SUCCESS) {
            si->freeram = (uint64_t)(vm.free_count + vm.inactive_count) * (uint64_t)getpagesize();
        } else {
            si->freeram = total_ram / 2;
        }
        si->procs = 16;
        si->mem_unit = 1;
        ret = 0;
        break;
    }
    case 198: /* socket */
        name = "socket";
        ret = net_sys_socket(a0, a1, a2);
        break;
    case 199: /* socketpair */
        name = "socketpair";
        ret = net_sys_socketpair(a0, a1, a2, a3);
        break;
    case 200: /* bind */
        name = "bind";
        ret = net_sys_bind((int)a0, a1, a2);
        break;
    case 201: /* listen */
        name = "listen";
        ret = net_sys_listen((int)a0, (int)a1);
        break;
    case 202: /* accept */
        name = "accept";
        ret = net_sys_accept((int)a0, a1, a2, 0);
        break;
    case 203: /* connect */
        name = "connect";
        ret = net_sys_connect((int)a0, a1, a2);
        break;
    case 204: /* getsockname */
        name = "getsockname";
        ret = net_sys_getsockname((int)a0, a1, a2, false);
        break;
    case 205: /* getpeername */
        name = "getpeername";
        ret = net_sys_getsockname((int)a0, a1, a2, true);
        break;
    case 206: /* sendto */
        name = "sendto";
        ret = net_sys_sendto((int)a0, a1, (size_t)a2, a3, a4, a5);
        break;
    case 207: /* recvfrom */
        name = "recvfrom";
        ret = net_sys_recvfrom((int)a0, a1, (size_t)a2, a3, a4, a5);
        break;
    case 208: /* setsockopt */
        name = "setsockopt";
        ret = net_sys_setsockopt((int)a0, (int)a1, (int)a2, a3, a4);
        break;
    case 209: /* getsockopt */
        name = "getsockopt";
        ret = net_sys_getsockopt((int)a0, (int)a1, (int)a2, a3, a4);
        break;
    case 210: /* shutdown */
        name = "shutdown";
        ret = net_sys_shutdown((int)a0, (int)a1);
        break;
    case 211: /* sendmsg */
        name = "sendmsg";
        ret = net_sys_sendmsg((int)a0, a1, a2);
        break;
    case 212: /* recvmsg */
        name = "recvmsg";
        ret = net_sys_recvmsg((int)a0, a1, a2);
        break;
    case 214: /* brk */
        name = "brk";
        ret = sys_brk(a0 ? (uint64_t)untag_ptr(a0) : 0);
        break;
    case 215: { /* munmap */
        name = "munmap";
        uintptr_t req_addr = untag_ptr(a0);
        size_t len = (size_t)a1;
        size_t psz = (size_t)getpagesize();
        if (len == 0) {
            ret = -L_EINVAL;
            break;
        }
        size_t len_4k = (len + 4095ULL) & ~4095ULL;
        bool has_unaligned = ((req_addr & (psz - 1)) != 0) || ((len & (psz - 1)) != 0);

        if (len_4k <= (64ULL * 1024 * 1024)) {
            uintptr_t page_start = req_addr & ~(psz - 1);
            uintptr_t page_end = (req_addr + len_4k + psz - 1) & ~(psz - 1);
            bool any_tracked = false;
            pthread_mutex_lock(&g_subpage_lock);
            for (uintptr_t p = page_start; p < page_end; p += psz) {
                if (subpage_find_locked(p) != NULL) {
                    any_tracked = true;
                    break;
                }
            }
            if (any_tracked || has_unaligned) {
                int r_all = 0;
                int saved_err = 0;
                for (uintptr_t p = page_start; p < page_end; p += psz) {
                    SubpageSlot *s = subpage_find_locked(p);
                    if (s) {
                        for (int q = 0; q < 4; q++) {
                            uintptr_t q_start = p + (size_t)q * 4096u;
                            uintptr_t q_end = q_start + 4096u;
                            if (q_end > req_addr && q_start < req_addr + len_4k) {
                                s->mapped_mask &= (uint8_t)~(1u << q);
                                s->sub_prot[q] = 0;
                            }
                        }
                        if (s->mapped_mask == 0) {
                            s->page_base = ~(uintptr_t)0;
                            trap_unregister_wx_page((void *)p, psz);
                            if (munmap((void *)p, psz) < 0) {
                                r_all = -1;
                                saved_err = errno;
                            }
                        } else {
                            subpage_apply_locked(s, psz);
                        }
                    } else if (p >= req_addr && p + psz <= req_addr + len_4k) {
                        trap_unregister_wx_page((void *)p, psz);
                        if (munmap((void *)p, psz) < 0) {
                            r_all = -1;
                            saved_err = errno;
                        }
                    }
                }
                pthread_mutex_unlock(&g_subpage_lock);
                if (r_all == 0) {
                    x18_emu_clear_range(req_addr, req_addr + len_4k);
                    vfs_remove_vma((uint64_t)req_addr, (uint64_t)(req_addr + len_4k));
                }
                ret = r_all < 0 ? darwin_errno_to_linux(saved_err) : 0;
                break;
            }
            pthread_mutex_unlock(&g_subpage_lock);
        }

        size_t aligned_len = (len + psz - 1) & ~(psz - 1);
        int r = munmap((void *)req_addr, aligned_len);
        if (r == 0) {
            x18_emu_clear_range(req_addr, req_addr + aligned_len);
            vfs_remove_vma((uint64_t)req_addr, (uint64_t)(req_addr + aligned_len));
        }
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 216: /* mremap */
        name = "mremap";
        ret = -L_ENOSYS;
        break;
    case 220: /* clone */
        name = "clone";
        if (a0 & 0x00010000u /* CLONE_THREAD */) {
            ret = trap_spawn_guest_thread(ss, a0, a1, a2, a3, a4);
        } else {
            ret = trap_fork_guest_process(ss, a0, a1, a2, a3, a4);
        }
        break;
    case 221: /* execve */
        name = "execve";
        ret = sys_execve_guest(a0, a1, a2);
        break;
    case 222: /* mmap */
        name = "mmap";
        ret = sys_mmap(a0, a1, a2, a3, (int64_t)a4, a5);
        break;
    case 226: { /* mprotect */
        name = "mprotect";
        uintptr_t req_addr = untag_ptr(a0);
        size_t len = (size_t)a1;
        uint8_t orig_prot = (uint8_t)(a2 & (PROT_READ | PROT_WRITE | PROT_EXEC));
        size_t psz = (size_t)getpagesize();
        size_t len_4k = (len + 4095ULL) & ~4095ULL;
        if (len_4k == 0) {
            ret = 0;
            break;
        }

        uintptr_t page_start = req_addr & ~(psz - 1);
        uintptr_t page_end = (req_addr + len_4k + psz - 1) & ~(psz - 1);
        bool unaligned = ((req_addr & (psz - 1)) != 0) || ((len & (psz - 1)) != 0);

        if (len_4k <= (64ULL * 1024 * 1024)) {
            bool any_tracked = false;
            pthread_mutex_lock(&g_subpage_lock);
            for (uintptr_t p = page_start; p < page_end; p += psz) {
                if (subpage_find_locked(p) != NULL) {
                    any_tracked = true;
                    break;
                }
            }
            if (any_tracked || unaligned) {
                int r_all = 0;
                int saved_err = 0;
                for (uintptr_t p = page_start; p < page_end; p += psz) {
                    bool created = false;
                    SubpageSlot *s = subpage_get_or_insert_locked(p, PROT_READ | PROT_WRITE, 0x0Fu, &created);
                    if (s) {
                        for (int q = 0; q < 4; q++) {
                            uintptr_t q_start = p + (size_t)q * 4096u;
                            uintptr_t q_end = q_start + 4096u;
                            if (q_end > req_addr && q_start < req_addr + len_4k) {
                                s->mapped_mask |= (uint8_t)(1u << q);
                                s->sub_prot[q] = orig_prot;
                            }
                        }
                        if (subpage_apply_locked(s, psz) < 0) {
                            r_all = -1;
                            saved_err = errno;
                        }
                    } else if (mprotect((void *)p, psz, orig_prot) < 0) {
                        r_all = -1;
                        saved_err = errno;
                    }
                }
                pthread_mutex_unlock(&g_subpage_lock);
                if (r_all == 0) {
                    vfs_protect_vma((uint64_t)req_addr, (uint64_t)(req_addr + len_4k), orig_prot);
                }
                ret = r_all < 0 ? darwin_errno_to_linux(saved_err) : 0;
                break;
            }
            pthread_mutex_unlock(&g_subpage_lock);
        }

        if (orig_prot == PROT_READ && trap_overlaps_pinned_rw(req_addr, len_4k)) {
            int r = 0;
            for (uintptr_t p = page_start; p < page_end; p += psz) {
                int pprot = trap_overlaps_pinned_rw(p, psz) ? (PROT_READ | PROT_WRITE) : PROT_READ;
                if (mprotect((void *)p, psz, pprot) < 0) {
                    r = -1;
                    break;
                }
            }
            if (r == 0) {
                vfs_protect_vma((uint64_t)req_addr, (uint64_t)(req_addr + len_4k), orig_prot);
            }
            ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
            break;
        }

        int prot = orig_prot;
        uintptr_t pbase = 0;
        if (trap_is_wx_page(req_addr, &pbase, &psz)) {
            if ((prot & PROT_EXEC) && (prot & PROT_WRITE)) {
                prot = PROT_READ | PROT_WRITE;
            }
        } else if (prot & PROT_EXEC) {
            trap_register_wx_page((void *)page_start, (size_t)(page_end - page_start));
            if (prot & PROT_WRITE) {
                prot = PROT_READ | PROT_WRITE;
            }
        }
        int r = mprotect((void *)page_start, (size_t)(page_end - page_start), prot);
        if (r == 0) {
            vfs_protect_vma((uint64_t)req_addr, (uint64_t)(req_addr + len_4k), orig_prot);
            if (prot & PROT_EXEC) {
                sys_icache_invalidate((void *)page_start, (size_t)(page_end - page_start));
            }
        }
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 227: { /* msync */
        name = "msync";
        uintptr_t req_addr = untag_ptr(a0);
        size_t len = (size_t)a1;
        size_t psz = (size_t)getpagesize();
        uintptr_t pstart = req_addr & ~(psz - 1);
        uintptr_t pend = (req_addr + len + psz - 1) & ~(psz - 1);
        int r = msync((void *)pstart, (size_t)(pend - pstart), MS_ASYNC);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 233: { /* madvise */
        name = "madvise";
        (void)madvise(untag_void(a0), (size_t)a1, MADV_NORMAL);
        ret = 0;
        break;
    }
    case 242: /* accept4 */
        name = "accept4";
        ret = net_sys_accept((int)a0, a1, a2, (int)a3);
        break;
    case 260: { /* wait4 */
        name = "wait4";
        int st = 0;
        int dopt = 0;
        if (a2 & 1) dopt |= WNOHANG;
        if (a2 & 2) dopt |= WUNTRACED;
        pid_t r = wait4((pid_t)a0, a1 ? &st : NULL, dopt, NULL);
        if (r < 0) {
            ret = darwin_errno_to_linux(errno);
        } else {
            if (a1) {
                if (WIFSIGNALED(st)) {
                    int lsig = trap_darwin_sig_to_linux(WTERMSIG(st));
                    st = (st & ~0x7F) | (lsig & 0x7F);
                }
                *(int32_t *)untag_void(a1) = st;
            }
            ret = (int64_t)r;
        }
        break;
    }
    case 276: { /* renameat2 */
        name = "renameat2";
        char h_old[PATH_MAX], h_new[PATH_MAX];
        vfs_resolve_path((int)a0, untag_cstr(a1), h_old, sizeof(h_old));
        vfs_resolve_path((int)a2, untag_cstr(a3), h_new, sizeof(h_new));
        int r = renameat(linux_dirfd_to_darwin((int)a0), h_old,
                         linux_dirfd_to_darwin((int)a2), h_new);
        ret = r < 0 ? darwin_errno_to_linux(errno) : 0;
        break;
    }
    case 278: /* getrandom */
        name = "getrandom";
        arc4random_buf(untag_void(a0), (size_t)a1);
        ret = (int64_t)a1;
        break;
    case 279: { /* memfd_create */
        name = "memfd_create";
        int fd = create_memfd_file((a1 & 1u /* MFD_CLOEXEC */) != 0);
        ret = fd < 0 ? darwin_errno_to_linux(errno) : fd;
        break;
    }
    case 291: /* statx */
        name = "statx";
        ret = -L_ENOSYS;
        break;
    case 293: /* rseq */
        name = "rseq";
        ret = -L_ENOSYS;
        break;
    case 441: /* epoll_pwait2 */
        name = "epoll_pwait2";
        ret = net_sys_epoll_pwait2((int)a0, a1, (int)a2, a3);
        break;
    default:
        ret = -L_ENOSYS;
        break;
    }

    trace_log(name, nr, ret, a0, a1, a2);
    return ret;
}
