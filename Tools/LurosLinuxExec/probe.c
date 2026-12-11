#include <errno.h>
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <sched.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <unistd.h>

static volatile sig_atomic_t g_trap_seen = 0;
static volatile uint64_t g_trap_x8 = 0;
static volatile uint32_t g_trap_insn = 0;

static void trap_handler(int sig, siginfo_t *info, void *uap) {
    (void)sig;
    (void)info;
    ucontext_t *uc = (ucontext_t *)uap;
    uint64_t pc = (uint64_t)uc->uc_mcontext->__ss.__pc;
    uint32_t insn = *(uint32_t *)(uintptr_t)pc;
    if (insn == 0xD42E0000u) {
        g_trap_seen = 1;
        g_trap_insn = insn;
        g_trap_x8 = uc->uc_mcontext->__ss.__x[8];
        uc->uc_mcontext->__ss.__x[0] += 100;
        uc->uc_mcontext->__ss.__pc = pc + 4;
        return;
    }
    _exit(99);
}

static sigjmp_buf g_tpidr_jmp;
static volatile sig_atomic_t g_tpidr_faulted = 0;

static void tpidr_fault_handler(int sig, siginfo_t *info, void *uap) {
    (void)info;
    (void)uap;
    g_tpidr_faulted = sig;
    siglongjmp(g_tpidr_jmp, 1);
}

static inline void write_tpidr_el0(uint64_t val) {
    __asm__ volatile("msr tpidr_el0, %0" : : "r"(val) : "memory");
}

static inline uint64_t read_tpidr_el0(void) {
    uint64_t val = 0;
    __asm__ volatile("mrs %0, tpidr_el0" : "=r"(val));
    return val;
}

static inline uint64_t read_tpidrro_el0(void) {
    uint64_t val = 0;
    __asm__ volatile("mrs %0, tpidrro_el0" : "=r"(val));
    return val;
}

struct thread_tpidrro_arg {
    pthread_key_t key;
    int off;
    uint64_t new_magic;
    uint64_t readback;
};

static void *thread_tpidrro_worker(void *raw) {
    struct thread_tpidrro_arg *arg = (struct thread_tpidrro_arg *)raw;
    pthread_setspecific(arg->key, (void *)(uintptr_t)0xCAFEBABE12345678ULL);
    uint64_t base = read_tpidrro_el0() & ~7ULL;
    volatile uint64_t *slot = (volatile uint64_t *)(uintptr_t)(base + (uint64_t)arg->off);
    *slot = arg->new_magic;
    arg->readback = (uint64_t)(uintptr_t)pthread_getspecific(arg->key);
    pthread_setspecific(arg->key, NULL);
    return NULL;
}

struct thread_tpidr_arg {
    uint64_t magic;
    uint64_t observed;
    int faulted;
};

static void *thread_tpidr_worker(void *raw) {
    struct thread_tpidr_arg *arg = (struct thread_tpidr_arg *)raw;
    if (sigsetjmp(g_tpidr_jmp, 1) == 0) {
        write_tpidr_el0(arg->magic);
        sched_yield();
        usleep(2000);
        arg->observed = read_tpidr_el0();
    } else {
        arg->faulted = g_tpidr_faulted;
    }
    return NULL;
}

int main(void) {
    size_t page_size = (size_t)getpagesize();
    printf("Host page size: %zu\n", page_size);

    void *page_a = mmap(NULL, page_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (page_a == MAP_FAILED) { perror("Test A mmap"); return 1; }
    uint32_t *code_a = (uint32_t *)page_a;
    code_a[0] = 0xD2800F60u;
    code_a[1] = 0xD65F03C0u;
    if (mprotect(page_a, page_size, PROT_READ | PROT_EXEC) != 0) { perror("Test A mprotect"); return 1; }
    sys_icache_invalidate(page_a, page_size);
    typedef uint64_t (*fn_t)(void);
    uint64_t res_a = ((fn_t)page_a)();
    printf("Test A (RW->RX): ret=%llu -> %s\n", (unsigned long long)res_a, res_a == 123 ? "PASS" : "FAIL");
    if (res_a != 123) return 1;

    size_t alt_size = 256 * 1024;
    void *alt_mem = mmap(NULL, alt_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (alt_mem == MAP_FAILED) { perror("Test B altstack mmap"); return 1; }
    stack_t ss = { .ss_sp = alt_mem, .ss_size = alt_size, .ss_flags = 0 };
    if (sigaltstack(&ss, NULL) != 0) { perror("Test B sigaltstack"); return 1; }
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = trap_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGTRAP, &sa, NULL) != 0) { perror("Test B sigaction"); return 1; }

    void *page_b = mmap(NULL, page_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (page_b == MAP_FAILED) { perror("Test B mmap"); return 1; }
    uint32_t *code_b = (uint32_t *)page_b;
    code_b[0] = 0xD2807CE8u;
    code_b[1] = 0xD2800500u;
    code_b[2] = 0xD42E0000u;
    code_b[3] = 0x91000800u;
    code_b[4] = 0xD65F03C0u;
    if (mprotect(page_b, page_size, PROT_READ | PROT_EXEC) != 0) { perror("Test B mprotect"); return 1; }
    sys_icache_invalidate(page_b, page_size);

    uint64_t res_b = ((fn_t)page_b)();
    printf("Test B (brk #0x7000 SIGTRAP): seen=%d insn=0x%08x x8=%llu ret=%llu -> %s\n", (int)g_trap_seen, (unsigned)g_trap_insn, (unsigned long long)g_trap_x8, (unsigned long long)res_b, (g_trap_seen == 1 && g_trap_insn == 0xD42E0000u && g_trap_x8 == 999 && res_b == 142) ? "PASS" : "FAIL");
    if (res_b != 142) return 1;

    struct sigaction sa_fault, old_ill, old_segv;
    memset(&sa_fault, 0, sizeof(sa_fault));
    sa_fault.sa_sigaction = tpidr_fault_handler;
    sa_fault.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa_fault.sa_mask);
    sigaction(SIGILL, &sa_fault, &old_ill);
    sigaction(SIGSEGV, &sa_fault, &old_segv);

    const uint64_t main_magic = 0x1122334455667788ULL;
    const uint64_t worker_magic = 0xAABBCCDDEEFF0011ULL;
    uint64_t main_observed = 0;
    int main_fault = 0;

    if (sigsetjmp(g_tpidr_jmp, 1) == 0) {
        write_tpidr_el0(main_magic);
        sched_yield();
        usleep(2000);

        struct thread_tpidr_arg arg = { .magic = worker_magic, .observed = 0, .faulted = 0 };
        pthread_t th;
        pthread_create(&th, NULL, thread_tpidr_worker, &arg);
        pthread_join(th, NULL);

        main_observed = read_tpidr_el0();
        int ok = (arg.faulted == 0) && (main_observed == main_magic) && (arg.observed == worker_magic);
        printf("Test C (tpidr_el0): main=0x%016llx worker=0x%016llx worker_fault=%d\n", (unsigned long long)main_observed, (unsigned long long)arg.observed, arg.faulted);
        printf("TPIDR_NATIVE=%d\n", ok ? 1 : 0);
    } else {
        main_fault = g_tpidr_faulted;
        printf("Test C (tpidr_el0): faulted with sig=%d\n", main_fault);
        printf("TPIDR_NATIVE=0\n");
    }

    sigaction(SIGILL, &old_ill, NULL);
    sigaction(SIGSEGV, &old_segv, NULL);

    volatile uint8_t *dz_page = (volatile uint8_t *)mmap(NULL, page_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    uint64_t obs_loop = 0, obs_dz = 0, obs_trap = 0;
    const uint64_t x18_magic = 0x1122334455667788ULL;
    __asm__ volatile(
        "mov x18, %3\n"
        "mov x9, #0x400000\n"
        "1:\n"
        "subs x9, x9, #1\n"
        "b.ne 1b\n"
        "mov %0, x18\n"
        "strb wzr, [%4]\n"
        "mov %1, x18\n"
        "mov x0, #40\n"
        "brk #0x7000\n"
        "mov %2, x18\n"
        : "=&r"(obs_loop), "=&r"(obs_dz), "=&r"(obs_trap)
        : "r"(x18_magic), "r"(dz_page)
        : "x0", "x9", "x18", "cc", "memory"
    );
    printf("Test D (x18): after_loop=0x%016llx after_dz=0x%016llx after_trap=0x%016llx\n", (unsigned long long)obs_loop, (unsigned long long)obs_dz, (unsigned long long)obs_trap);
    printf("X18_NATIVE=%d\n", (obs_loop == x18_magic && obs_dz == x18_magic && obs_trap == x18_magic) ? 1 : 0);

    pthread_key_t k1 = 0, k2 = 0;
    int test_e_ok = 0;
    int off1 = -1, off2 = -1;
    if (pthread_key_create(&k1, NULL) == 0 && pthread_key_create(&k2, NULL) == 0) {
        const uint64_t s1 = 0xD15EA5E00000A11FULL;
        const uint64_t s2 = 0xD15EA5E00000B22EULL;
        pthread_setspecific(k1, (void *)(uintptr_t)s1);
        pthread_setspecific(k2, (void *)(uintptr_t)s2);
        uint64_t base = read_tpidrro_el0() & ~7ULL;
        const uint64_t *slots = (const uint64_t *)(uintptr_t)base;
        for (int i = 0; i < 512; i++) {
            if (slots[i] == s1 && off1 < 0) off1 = i * 8;
            if (slots[i] == s2 && off2 < 0) off2 = i * 8;
        }
        if (off1 >= 0 && off2 >= 0 && off1 != off2) {
            const uint64_t m_new = 0xFEEDFACE11223344ULL;
            volatile uint64_t *p1 = (volatile uint64_t *)(uintptr_t)(base + (uint64_t)off1);
            *p1 = m_new;
            uint64_t got_main = (uint64_t)(uintptr_t)pthread_getspecific(k1);
            struct thread_tpidrro_arg targ = { .key = k1, .off = off1, .new_magic = 0x9988776655443322ULL, .readback = 0 };
            pthread_t th_e;
            pthread_create(&th_e, NULL, thread_tpidrro_worker, &targ);
            pthread_join(th_e, NULL);
            if (got_main == m_new && targ.readback == targ.new_magic) test_e_ok = 1;
        }
        pthread_setspecific(k1, NULL);
        pthread_setspecific(k2, NULL);
        pthread_key_delete(k1);
        pthread_key_delete(k2);
    }
    printf("Test E (tpidrro_el0 TSD): off1=%d off2=%d -> %s\n", off1, off2, test_e_ok ? "PASS" : "FAIL");
    if (!test_e_ok) return 1;
    return 0;
}
