#include <errno.h>
#include <fcntl.h>
#include <linux/ashmem.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/sysinfo.h>
#include <unistd.h>

static volatile sig_atomic_t g_usr1_count = 0;
static sigjmp_buf g_segv_jmp;
static volatile uintptr_t g_segv_addr = 0xdeadbeefULL;

static void usr1_handler(int sig, siginfo_t *info, void *uap) {
    (void)info;
    (void)uap;
    if (sig == SIGUSR1) {
        g_usr1_count++;
    }
}

static void segv_handler(int sig, siginfo_t *info, void *uap) {
    (void)sig;
    (void)uap;
    g_segv_addr = info ? (uintptr_t)info->si_addr : 0x1234;
    siglongjmp(g_segv_jmp, 1);
}

int main(void) {
    /* 1. SIGUSR1 delivery & rt_sigreturn */
    struct sigaction sa_u;
    memset(&sa_u, 0, sizeof(sa_u));
    sa_u.sa_sigaction = usr1_handler;
    sa_u.sa_flags = SA_SIGINFO;
    if (sigaction(SIGUSR1, &sa_u, NULL) != 0) {
        perror("sigaction SIGUSR1");
        return 1;
    }
    if (kill(getpid(), SIGUSR1) != 0 || g_usr1_count != 1) {
        fprintf(stderr, "SIGUSR1 delivery failed (count=%d)\n", (int)g_usr1_count);
        return 1;
    }

    /* 2. SIGSEGV implicit null deref recovery (ART NPE pattern) */
    struct sigaction sa_s;
    memset(&sa_s, 0, sizeof(sa_s));
    sa_s.sa_sigaction = segv_handler;
    sa_s.sa_flags = SA_SIGINFO;
    if (sigaction(SIGSEGV, &sa_s, NULL) != 0) {
        perror("sigaction SIGSEGV");
        return 1;
    }
    volatile int *null_ptr = NULL;
    int recovered = 0;
    if (sigsetjmp(g_segv_jmp, 1) == 0) {
        (void)*null_ptr;
        fprintf(stderr, "null deref did not trap!\n");
        return 1;
    } else {
        recovered = 1;
    }
    if (!recovered || g_segv_addr != 0) {
        fprintf(stderr, "SIGSEGV recovery mismatch recovered=%d addr=0x%llx\n",
                recovered, (unsigned long long)g_segv_addr);
        return 1;
    }

    /* 3. /dev/ashmem */
    int afd = open("/dev/ashmem", O_RDWR | O_CLOEXEC);
    if (afd < 0) {
        perror("open /dev/ashmem");
        return 1;
    }
    char aname[ASHMEM_NAME_LEN] = "luros_ashmem_region";
    char got_name[ASHMEM_NAME_LEN] = {0};
    if (ioctl(afd, ASHMEM_SET_NAME, aname) != 0 ||
        ioctl(afd, ASHMEM_GET_NAME, got_name) != 0 ||
        strcmp(got_name, aname) != 0) {
        fprintf(stderr, "ashmem name mismatch: '%s'\n", got_name);
        return 1;
    }
    if (ioctl(afd, ASHMEM_SET_SIZE, (size_t)4096) != 0 ||
        ioctl(afd, ASHMEM_GET_SIZE) != 4096) {
        fprintf(stderr, "ashmem size mismatch\n");
        return 1;
    }
    char *amap = (char *)mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, afd, 0);
    if (amap == MAP_FAILED) {
        perror("mmap ashmem");
        return 1;
    }
    snprintf(amap, 4096, "ASHMEM_OK");
    if (strcmp(amap, "ASHMEM_OK") != 0) return 1;
    munmap(amap, 4096);
    close(afd);

    /* 4. statfs / sysinfo / renameat / symlinkat */
    struct statfs sfs;
    if (statfs(".", &sfs) != 0 || sfs.f_bsize <= 0) {
        perror("statfs");
        return 1;
    }
    struct sysinfo si;
    if (sysinfo(&si) != 0 || si.totalram == 0) {
        perror("sysinfo");
        return 1;
    }

    const char *p1 = "./build/sig_tmp1.txt";
    const char *p2 = "./build/sig_tmp2.txt";
    const char *sym = "./build/sig_sym.txt";
    int fd = open(p1, O_CREAT | O_RDWR | O_TRUNC, 0644);
    if (fd < 0) { perror("open p1"); return 1; }
    write(fd, "ok", 2);
    close(fd);
    if (rename(p1, p2) != 0) { perror("rename"); return 1; }
    if (symlink("sig_tmp2.txt", sym) != 0) { perror("symlink"); return 1; }
    unlink(sym);
    unlink(p2);

    printf("usr1=%d segv_addr=0x%llx totalram=%lluMB ashmem='%s'\n",
           (int)g_usr1_count, (unsigned long long)g_segv_addr,
           (unsigned long long)(si.totalram / (1024 * 1024)), got_name);
    printf("ALL SIGNALS & ASHMEM CHECKS PASSED\n");
    return 0;
}
