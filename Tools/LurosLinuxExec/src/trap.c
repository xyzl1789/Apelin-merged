#include "trap.h"
#include "binder_client.h"
#include "fast_trampoline.h"
#include "syscalls.h"
#include "x18_emu.h"

#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <unistd.h>

_Static_assert(offsetof(GuestThreadRegs, x) == 0, "x offset");
_Static_assert(offsetof(GuestThreadRegs, fp) == 232, "fp offset");
_Static_assert(offsetof(GuestThreadRegs, lr) == 240, "lr offset");
_Static_assert(offsetof(GuestThreadRegs, sp) == 248, "sp offset");
_Static_assert(offsetof(GuestThreadRegs, pc) == 256, "pc offset");

extern void enter_guest_thread_arm64(const GuestThreadRegs *regs);

#define MAX_WX_REGIONS 4096

#define L_CLONE_VM             0x00000100u
#define L_CLONE_VFORK          0x00004000u
#define L_CLONE_THREAD         0x00010000u
#define L_CLONE_SETTLS         0x00080000u
#define L_CLONE_PARENT_SETTID  0x00100000u
#define L_CLONE_CHILD_CLEARTID 0x00200000u
#define L_CLONE_CHILD_SETTID   0x01000000u

/* Linux AArch64 signal definitions */
#define L_SIGHUP    1
#define L_SIGINT    2
#define L_SIGQUIT   3
#define L_SIGILL    4
#define L_SIGTRAP   5
#define L_SIGABRT   6
#define L_SIGBUS    7
#define L_SIGFPE    8
#define L_SIGKILL   9
#define L_SIGUSR1   10
#define L_SIGSEGV   11
#define L_SIGUSR2   12
#define L_SIGPIPE   13
#define L_SIGALRM   14
#define L_SIGTERM   15
#define L_SIGCHLD   17
#define L_SIGCONT   18
#define L_SIGSTOP   19

struct linux_sigaction {
    uint64_t sa_handler_addr;
    uint64_t sa_flags;
    uint64_t sa_restorer;
    uint64_t sa_mask;
};

struct linux_siginfo {
    int32_t  si_signo;
    int32_t  si_errno;
    int32_t  si_code;
    int32_t  _pad0;
    uint64_t si_addr;
    uint8_t  _rest[104];
};
_Static_assert(sizeof(struct linux_siginfo) == 128, "linux_siginfo 128B");

struct linux_sigcontext {
    uint64_t fault_address;
    uint64_t regs[31];
    uint64_t sp;
    uint64_t pc;
    uint64_t pstate;
    uint8_t  __reserved[4096] __attribute__((__aligned__(16)));
};

struct linux_ucontext {
    uint64_t uc_flags;
    uint64_t uc_link;
    struct {
        uint64_t ss_sp;
        int32_t  ss_flags;
        int32_t  _pad;
        uint64_t ss_size;
    } uc_stack;
    struct linux_sigcontext uc_mcontext;
    uint64_t uc_sigmask;
    uint8_t  _sigmask_pad[120];
};
_Static_assert(offsetof(struct linux_ucontext, uc_mcontext) == 48, "linux_ucontext uc_mcontext at 48");

#define GUEST_SIGFRAME_MAGIC 0x4C55525353494731ULL

typedef struct {
    uint64_t magic;
    uint64_t saved_x0;
    uint64_t saved_sigmask;
    struct linux_siginfo info;
    struct linux_ucontext uc;
} GuestSignalFrame;

typedef struct {
    uintptr_t start;
    uintptr_t end;
} WXRegion;

static WXRegion g_wx_regions[MAX_WX_REGIONS];
static volatile int g_wx_count = 0;
static pthread_mutex_t g_wx_lock = PTHREAD_MUTEX_INITIALIZER;

#define MAX_PINNED_RW 2048
static WXRegion g_pinned_rw[MAX_PINNED_RW];
static volatile int g_pinned_rw_count = 0;
static pthread_mutex_t g_pinned_rw_lock = PTHREAD_MUTEX_INITIALIZER;

#define MAX_LINUX_SIGS 65
static struct linux_sigaction g_guest_sigactions[MAX_LINUX_SIGS];
static pthread_mutex_t g_sigact_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_sigreturn_stub_addr = 0;

static _Thread_local pid_t g_guest_tid = 0;
static _Thread_local uint64_t g_clear_tid_addr = 0;
static _Thread_local bool g_is_worker_thread = false;
static _Thread_local sigjmp_buf g_thread_exit_jmp;
static _Thread_local uint64_t g_guest_sigmask = 0;
static _Thread_local volatile sig_atomic_t g_in_syscall = 0;
static _Thread_local volatile uint64_t g_pending_signals = 0;

static volatile int32_t g_next_tid = 0;

static bool g_trace = false;
static bool g_stats = false;
static bool g_trap_tls = true;
static size_t g_host_page_size = 16384;
static LoadedELF g_loaded_elf;

static volatile uint64_t g_stat_syscalls = 0;
static volatile uint64_t g_stat_tls_reads = 0;
static volatile uint64_t g_stat_tls_writes = 0;
static volatile uint64_t g_stat_wx_faults = 0;
static volatile uint64_t g_stat_x18_traps = 0;
static volatile uint64_t g_stat_dyn_fast_tls = 0;
static volatile uint64_t g_stat_dyn_fast_scs = 0;

static inline uintptr_t untag_guest_ptr(uint64_t p) {
    if ((p & (1ULL << 55)) == 0) {
        return (uintptr_t)(p & 0x00FFFFFFFFFFFFFFULL);
    }
    return (uintptr_t)p;
}

void trap_set_guest_tpidr(uint64_t val) {
    fast_tls_set(val);
}

uint64_t trap_get_guest_tpidr(void) {
    return fast_tls_get();
}

pid_t trap_get_guest_tid(void) {
    if (g_guest_tid == 0) {
        g_guest_tid = getpid();
    }
    return g_guest_tid;
}

void trap_set_clear_tid_addr(uint64_t addr) {
    g_clear_tid_addr = addr;
}

void trap_reset_after_fork(void) {
    pid_t pid = getpid();
    g_guest_tid = pid;
    g_next_tid = pid;
    g_is_worker_thread = false;
    g_clear_tid_addr = 0;
    g_stat_syscalls = 0;
    g_stat_tls_reads = 0;
    g_stat_tls_writes = 0;
    g_stat_wx_faults = 0;
    g_stat_x18_traps = 0;
    g_stat_dyn_fast_tls = 0;
    g_stat_dyn_fast_scs = 0;
}

void trap_register_wx_page(void *addr, size_t len) {
    if (addr == MAP_FAILED || len == 0) return;
    uintptr_t start = (uintptr_t)addr;
    uintptr_t end = start + len;
    pthread_mutex_lock(&g_wx_lock);
    int count = g_wx_count;
    for (int i = 0; i < count; i++) {
        if (start >= g_wx_regions[i].start && end <= g_wx_regions[i].end) {
            pthread_mutex_unlock(&g_wx_lock);
            return;
        }
    }
    if (count < MAX_WX_REGIONS) {
        g_wx_regions[count].start = start;
        g_wx_regions[count].end = end;
        __sync_synchronize();
        g_wx_count = count + 1;
    }
    pthread_mutex_unlock(&g_wx_lock);
}

void trap_unregister_wx_page(void *addr, size_t len) {
    if (addr == MAP_FAILED || len == 0) return;
    uintptr_t start = (uintptr_t)addr;
    uintptr_t end = start + len;
    pthread_mutex_lock(&g_wx_lock);
    for (int i = 0; i < g_wx_count; ) {
        if (g_wx_regions[i].start >= start && g_wx_regions[i].end <= end) {
            g_wx_regions[i] = g_wx_regions[--g_wx_count];
            continue;
        }
        i++;
    }
    __sync_synchronize();
    pthread_mutex_unlock(&g_wx_lock);
}

bool trap_is_wx_page(uintptr_t addr, uintptr_t *page_base_out, size_t *page_size_out) {
    int count = g_wx_count;
    for (int i = 0; i < count; i++) {
        if (addr >= g_wx_regions[i].start && addr < g_wx_regions[i].end) {
            if (page_base_out) *page_base_out = addr & ~(g_host_page_size - 1);
            if (page_size_out) *page_size_out = g_host_page_size;
            return true;
        }
    }
    return false;
}

void trap_register_pinned_rw(uintptr_t start, size_t len) {
    if (len == 0) return;
    uintptr_t end = start + len;
    pthread_mutex_lock(&g_pinned_rw_lock);
    if (g_pinned_rw_count < MAX_PINNED_RW) {
        g_pinned_rw[g_pinned_rw_count].start = start;
        g_pinned_rw[g_pinned_rw_count].end = end;
        __sync_synchronize();
        g_pinned_rw_count++;
    }
    pthread_mutex_unlock(&g_pinned_rw_lock);
}

bool trap_overlaps_pinned_rw(uintptr_t start, size_t len) {
    if (len == 0) return false;
    uintptr_t end = start + len;
    pthread_mutex_lock(&g_pinned_rw_lock);
    int count = g_pinned_rw_count;
    bool hit = false;
    for (int i = 0; i < count; i++) {
        if (start < g_pinned_rw[i].end && end > g_pinned_rw[i].start) {
            hit = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_pinned_rw_lock);
    return hit;
}

int trap_linux_sig_to_darwin(int lsig) {
    switch (lsig) {
    case 0:         return 0;
    case L_SIGHUP:  return SIGHUP;
    case L_SIGINT:  return SIGINT;
    case L_SIGQUIT: return SIGQUIT;
    case L_SIGILL:  return SIGILL;
    case L_SIGTRAP: return SIGTRAP;
    case L_SIGABRT: return SIGABRT;
    case L_SIGBUS:  return SIGBUS;
    case L_SIGFPE:  return SIGFPE;
    case L_SIGKILL: return SIGKILL;
    case L_SIGUSR1: return SIGUSR1;
    case L_SIGSEGV: return SIGSEGV;
    case L_SIGUSR2: return SIGUSR2;
    case L_SIGPIPE: return SIGPIPE;
    case L_SIGALRM: return SIGALRM;
    case L_SIGTERM: return SIGTERM;
    case L_SIGCHLD: return SIGCHLD;
    case L_SIGCONT: return SIGCONT;
    case L_SIGSTOP: return SIGSTOP;
    default:        return lsig;
    }
}

int trap_darwin_sig_to_linux(int dsig) {
    switch (dsig) {
    case SIGHUP:  return L_SIGHUP;
    case SIGINT:  return L_SIGINT;
    case SIGQUIT: return L_SIGQUIT;
    case SIGILL:  return L_SIGILL;
    case SIGTRAP: return L_SIGTRAP;
    case SIGABRT: return L_SIGABRT;
    case SIGBUS:  return L_SIGBUS;
    case SIGFPE:  return L_SIGFPE;
    case SIGKILL: return L_SIGKILL;
    case SIGUSR1: return L_SIGUSR1;
    case SIGSEGV: return L_SIGSEGV;
    case SIGUSR2: return L_SIGUSR2;
    case SIGPIPE: return L_SIGPIPE;
    case SIGALRM: return L_SIGALRM;
    case SIGTERM: return L_SIGTERM;
    case SIGCHLD: return L_SIGCHLD;
    default:      return dsig;
    }
}

static bool is_forwardable_linux_sig(int lsig) {
    switch (lsig) {
    case L_SIGHUP:
    case L_SIGINT:
    case L_SIGQUIT:
    case L_SIGUSR1:
    case L_SIGUSR2:
    case L_SIGALRM:
    case L_SIGTERM:
    case L_SIGCHLD:
        return true;
    default:
        return false;
    }
}

static sigset_t linux_mask_to_darwin_sigset(uint64_t lmask) {
    sigset_t ds;
    sigemptyset(&ds);
    for (int lsig = 1; lsig < 32; lsig++) {
        if ((lmask & (1ULL << (lsig - 1))) && is_forwardable_linux_sig(lsig)) {
            int dsig = trap_linux_sig_to_darwin(lsig);
            if (dsig > 0 && dsig < 32) {
                sigaddset(&ds, dsig);
            }
        }
    }
    return ds;
}

static void guest_signal_trampoline(int sig, siginfo_t *info, void *uap);

int64_t trap_rt_sigaction(int linux_sig, uint64_t act_ptr, uint64_t oldact_ptr) {
    if (linux_sig <= 0 || linux_sig >= MAX_LINUX_SIGS) return -22;

    pthread_mutex_lock(&g_sigact_lock);
    if (oldact_ptr) {
        memcpy((void *)untag_guest_ptr(oldact_ptr), &g_guest_sigactions[linux_sig],
               sizeof(struct linux_sigaction));
    }
    if (act_ptr) {
        struct linux_sigaction act;
        memcpy(&act, (const void *)untag_guest_ptr(act_ptr), sizeof(act));
        g_guest_sigactions[linux_sig] = act;

        /* Hook host delivery for forwardable signals */
        if (is_forwardable_linux_sig(linux_sig)) {
            int dsig = trap_linux_sig_to_darwin(linux_sig);
            struct sigaction sa;
            memset(&sa, 0, sizeof(sa));
            if (act.sa_handler_addr == 0) {
                sa.sa_handler = SIG_DFL;
            } else if (act.sa_handler_addr == 1) {
                sa.sa_handler = SIG_IGN;
            } else {
                sa.sa_sigaction = guest_signal_trampoline;
                sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESTART;
            }
            sigemptyset(&sa.sa_mask);
            sigaction(dsig, &sa, NULL);
        }
    }
    pthread_mutex_unlock(&g_sigact_lock);
    return 0;
}

int64_t trap_rt_sigprocmask(ucontext_t *uc, int how, uint64_t set_ptr, uint64_t oldset_ptr, size_t sigsetsize) {
    size_t copy_sz = sigsetsize < sizeof(uint64_t) ? sigsetsize : sizeof(uint64_t);
    if (oldset_ptr && copy_sz > 0) {
        memset((void *)untag_guest_ptr(oldset_ptr), 0, sigsetsize);
        memcpy((void *)untag_guest_ptr(oldset_ptr), &g_guest_sigmask, copy_sz);
    }
    if (set_ptr && copy_sz > 0) {
        uint64_t new_bits = 0;
        memcpy(&new_bits, (const void *)untag_guest_ptr(set_ptr), copy_sz);
        if (how == 0 /* SIG_BLOCK */) {
            g_guest_sigmask |= new_bits;
        } else if (how == 1 /* SIG_UNBLOCK */) {
            g_guest_sigmask &= ~new_bits;
        } else if (how == 2 /* SIG_SETMASK */) {
            g_guest_sigmask = new_bits;
        } else {
            return -22;
        }
        /* Keep uc_sigmask in sync so sigtrap_handler's _sigreturn applies the guest's mask */
        if (uc) {
            uc->uc_sigmask = linux_mask_to_darwin_sigset(g_guest_sigmask);
        }
    }
    return 0;
}

static bool dispatch_guest_signal(int linux_sig, uintptr_t fault_addr, _STRUCT_ARM_THREAD_STATE64 *ss);

int64_t trap_rt_sigsuspend(
    ucontext_t *uc,
    _STRUCT_ARM_THREAD_STATE64 *ss,
    uint64_t mask_ptr,
    size_t sigsetsize,
    bool *signal_dispatched
) {
    uint64_t temp_lmask = 0;
    size_t copy_sz = sigsetsize < sizeof(uint64_t) ? sigsetsize : sizeof(uint64_t);
    if (mask_ptr && copy_sz > 0) {
        memcpy(&temp_lmask, (const void *)untag_guest_ptr(mask_ptr), copy_sz);
    }

    uint64_t ready = g_pending_signals & ~temp_lmask;
    if (ready == 0) {
        sigset_t dmask = linux_mask_to_darwin_sigset(temp_lmask);
        sigsuspend(&dmask);
        ready = g_pending_signals & ~temp_lmask;
    }

    if (ready != 0) {
        uint64_t saved_mask = g_guest_sigmask;
        for (int lsig = 1; lsig < 64; lsig++) {
            uint64_t bit = 1ULL << (lsig - 1);
            if (ready & bit) {
                g_pending_signals &= ~bit;
                /* Set sigsuspend return state (-EINTR) before pushing signal frame */
                ss->__x[0] = (uint64_t)(int64_t)-4;
                ss->__pc = ss->__pc + 4;
                g_guest_sigmask = temp_lmask;
                if (dispatch_guest_signal(lsig, 0, ss)) {
                    GuestSignalFrame *frame = (GuestSignalFrame *)(uintptr_t)ss->__sp;
                    frame->saved_sigmask = saved_mask;
                    g_guest_sigmask = saved_mask;
                    if (uc) uc->uc_sigmask = linux_mask_to_darwin_sigset(g_guest_sigmask);
                    *signal_dispatched = true;
                    return -4;
                }
                g_guest_sigmask = saved_mask;
            }
        }
    }
    return -4; /* -EINTR */
}

static bool dispatch_guest_signal(int linux_sig, uintptr_t fault_addr, _STRUCT_ARM_THREAD_STATE64 *ss) {
    if (linux_sig <= 0 || linux_sig >= MAX_LINUX_SIGS || g_sigreturn_stub_addr == 0) {
        return false;
    }

    pthread_mutex_lock(&g_sigact_lock);
    struct linux_sigaction act = g_guest_sigactions[linux_sig];
    pthread_mutex_unlock(&g_sigact_lock);

    uint64_t handler = (uint64_t)untag_guest_ptr(act.sa_handler_addr);
    if (handler == 0 || handler == 1) {
        return false;
    }

    uintptr_t guest_sp = (uintptr_t)ss->__sp;
    if (guest_sp < 0x10000) {
        return false;
    }

    uintptr_t frame_addr = (guest_sp - sizeof(GuestSignalFrame)) & ~(uintptr_t)15;
    GuestSignalFrame *frame = (GuestSignalFrame *)frame_addr;
    memset(frame, 0, sizeof(*frame));
    frame->magic = GUEST_SIGFRAME_MAGIC;
    frame->saved_x0 = ss->__x[0];
    frame->saved_sigmask = g_guest_sigmask;
    frame->info.si_signo = linux_sig;
    frame->info.si_code = 1; /* SEGV_MAPERR / SI_KERNEL */
    frame->info.si_addr = (uint64_t)fault_addr;

    uint64_t cur_x18 = fast_x18_get();
    frame->uc.uc_mcontext.fault_address = (uint64_t)fault_addr;
    for (int i = 0; i < 29; i++) {
        frame->uc.uc_mcontext.regs[i] = (i == 18) ? cur_x18 : ss->__x[i];
    }
    frame->uc.uc_mcontext.regs[29] = ss->__fp;
    frame->uc.uc_mcontext.regs[30] = ss->__lr;
    frame->uc.uc_mcontext.sp = ss->__sp;
    frame->uc.uc_mcontext.pc = ss->__pc;
    frame->uc.uc_mcontext.pstate = ss->__cpsr;

    ss->__sp = (uint64_t)frame_addr;
    ss->__x[0] = (uint64_t)linux_sig;
    ss->__x[1] = (uint64_t)(uintptr_t)&frame->info;
    ss->__x[2] = (uint64_t)(uintptr_t)&frame->uc;
    ss->__lr = g_sigreturn_stub_addr;
    ss->__pc = handler;
    return true;
}

void trap_sigreturn(_STRUCT_ARM_THREAD_STATE64 *ss) {
    GuestSignalFrame *frame = (GuestSignalFrame *)(uintptr_t)ss->__sp;
    if (!frame || frame->magic != GUEST_SIGFRAME_MAGIC) {
        _exit(128 + SIGSEGV);
    }
    for (int i = 0; i < 29; i++) {
        if (i == 18) fast_x18_set(frame->uc.uc_mcontext.regs[i]);
        else ss->__x[i] = frame->uc.uc_mcontext.regs[i];
    }
    ss->__fp = frame->uc.uc_mcontext.regs[29];
    ss->__lr = frame->uc.uc_mcontext.regs[30];
    ss->__sp = frame->uc.uc_mcontext.sp;
    ss->__pc = frame->uc.uc_mcontext.pc;
    ss->__cpsr = (uint32_t)frame->uc.uc_mcontext.pstate;
    g_guest_sigmask = frame->saved_sigmask;
}

int trap_deliver_self_signal(_STRUCT_ARM_THREAD_STATE64 *ss, int linux_sig) {
    if (linux_sig <= 0 || linux_sig >= MAX_LINUX_SIGS || g_sigreturn_stub_addr == 0) {
        return -1;
    }

    pthread_mutex_lock(&g_sigact_lock);
    struct linux_sigaction act = g_guest_sigactions[linux_sig];
    pthread_mutex_unlock(&g_sigact_lock);

    uint64_t handler = (uint64_t)untag_guest_ptr(act.sa_handler_addr);
    if (handler == 1) {
        return 0; /* SIG_IGN */
    }
    if (handler == 0) {
        return -1; /* SIG_DFL */
    }

    /* Advance past the syscall instruction before saving context into GuestSignalFrame */
    ss->__x[0] = 0;
    ss->__pc = ss->__pc + 4;
    if (dispatch_guest_signal(linux_sig, 0, ss)) {
        return 1;
    }
    return -1;
}

static void guest_signal_trampoline(int sig, siginfo_t *info, void *uap) {
    int lsig = trap_darwin_sig_to_linux(sig);
    if (g_in_syscall) {
        if (lsig > 0 && lsig < 64) {
            g_pending_signals |= (1ULL << (lsig - 1));
        }
        return;
    }
    ucontext_t *uc = (ucontext_t *)uap;
    _STRUCT_ARM_THREAD_STATE64 *ss = &uc->uc_mcontext->__ss;
    uintptr_t fault = info ? (uintptr_t)info->si_addr : 0;
    if (!dispatch_guest_signal(lsig, fault, ss)) {
        if (sig == SIGCHLD) return;
        _exit(128 + sig);
    }
}

static uint64_t read_gpr(const _STRUCT_ARM_THREAD_STATE64 *ss, uint32_t reg) {
    if (reg == 18) return fast_x18_get();
    if (reg < 29) return ss->__x[reg];
    if (reg == 29) return ss->__fp;
    if (reg == 30) return ss->__lr;
    return 0;
}

static void write_gpr(_STRUCT_ARM_THREAD_STATE64 *ss, uint32_t reg, uint64_t val) {
    if (reg == 18) fast_x18_set(val);
    else if (reg < 29) ss->__x[reg] = val;
    else if (reg == 29) ss->__fp = val;
    else if (reg == 30) ss->__lr = val;
}

void trap_record_fast_rewrites(uint64_t fast_tls, uint64_t fast_scs) {
    if (fast_tls) __sync_fetch_and_add(&g_stat_dyn_fast_tls, fast_tls);
    if (fast_scs) __sync_fetch_and_add(&g_stat_dyn_fast_scs, fast_scs);
}

void trap_print_stats(void) {
    char buf[512];
    int n = snprintf(
        buf, sizeof(buf),
        "[stats] rewritten: svc=%llu mrs_tpidr=%llu msr_tpidr=%llu fast_tls=%llu fast_scs=%llu wx_pages=%llu | runtime: syscalls=%llu tls_reads=%llu tls_writes=%llu x18_traps=%llu wx_faults=%llu\n",
        (unsigned long long)g_loaded_elf.stats.svc_count,
        (unsigned long long)g_loaded_elf.stats.mrs_tpidr_count,
        (unsigned long long)g_loaded_elf.stats.msr_tpidr_count,
        (unsigned long long)(g_loaded_elf.stats.fast_tls_count + g_stat_dyn_fast_tls),
        (unsigned long long)(g_loaded_elf.stats.fast_scs_count + g_stat_dyn_fast_scs),
        (unsigned long long)g_loaded_elf.stats.wx_pages,
        (unsigned long long)g_stat_syscalls,
        (unsigned long long)g_stat_tls_reads,
        (unsigned long long)g_stat_tls_writes,
        (unsigned long long)g_stat_x18_traps,
        (unsigned long long)g_stat_wx_faults
    );
    if (n > 0) {
        size_t len = (size_t)n < sizeof(buf) ? (size_t)n : sizeof(buf) - 1;
        (void)write(STDERR_FILENO, buf, len);
    }
}

typedef struct {
    GuestThreadRegs regs;
    uint64_t flags;
    uint64_t ptid_ptr;
    uint64_t newtls;
    uint64_t ctid_ptr;
    pthread_mutex_t mu;
    pthread_cond_t  cv;
    bool ready;
    bool ok;
    pid_t child_tid;
} CloneLaunchCtx;

static void *guest_thread_trampoline(void *raw) {
    CloneLaunchCtx *ctx = (CloneLaunchCtx *)raw;
    GuestThreadRegs local_regs = ctx->regs;
    uint64_t flags = ctx->flags;
    uint64_t ptid_ptr = ctx->ptid_ptr;
    uint64_t newtls = ctx->newtls;
    uint64_t ctid_ptr = ctx->ctid_ptr;

    size_t alt_size = 256 * 1024;
    void *alt_mem = mmap(NULL, alt_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    bool alt_installed = false;
    if (alt_mem != MAP_FAILED) {
        stack_t alt = { .ss_sp = alt_mem, .ss_size = alt_size, .ss_flags = 0 };
        if (sigaltstack(&alt, NULL) == 0) {
            alt_installed = true;
        }
    }

    if (!alt_installed) {
        pthread_mutex_lock(&ctx->mu);
        ctx->ok = false;
        ctx->ready = true;
        pthread_cond_signal(&ctx->cv);
        pthread_mutex_unlock(&ctx->mu);
        if (alt_mem != MAP_FAILED) munmap(alt_mem, alt_size);
        return NULL;
    }

    g_is_worker_thread = true;
    g_guest_tid = __sync_add_and_fetch(&g_next_tid, 1);
    g_clear_tid_addr = 0;
    fast_trampoline_thread_reset();

    sigset_t unblk;
    sigemptyset(&unblk);
    sigaddset(&unblk, SIGTRAP);
    sigaddset(&unblk, SIGBUS);
    sigaddset(&unblk, SIGSEGV);
    sigaddset(&unblk, SIGUSR1);
    sigaddset(&unblk, SIGUSR2);
    sigaddset(&unblk, SIGALRM);
    pthread_sigmask(SIG_UNBLOCK, &unblk, NULL);

    if (flags & L_CLONE_SETTLS) {
        trap_set_guest_tpidr(newtls);
    } else {
        trap_set_guest_tpidr(0);
    }

    if ((flags & L_CLONE_PARENT_SETTID) && ptid_ptr) {
        int32_t *p = (int32_t *)untag_guest_ptr(ptid_ptr);
        *p = (int32_t)g_guest_tid;
    }
    if ((flags & L_CLONE_CHILD_SETTID) && ctid_ptr) {
        int32_t *p = (int32_t *)untag_guest_ptr(ctid_ptr);
        *p = (int32_t)g_guest_tid;
    }
    if ((flags & L_CLONE_CHILD_CLEARTID) && ctid_ptr) {
        g_clear_tid_addr = (uint64_t)untag_guest_ptr(ctid_ptr);
    }

    pthread_mutex_lock(&ctx->mu);
    ctx->child_tid = g_guest_tid;
    ctx->ok = true;
    ctx->ready = true;
    pthread_cond_signal(&ctx->cv);
    pthread_mutex_unlock(&ctx->mu);

    if (sigsetjmp(g_thread_exit_jmp, 1) == 0) {
        enter_guest_thread_arm64(&local_regs);
    }

    stack_t disable = { .ss_sp = NULL, .ss_size = 0, .ss_flags = SS_DISABLE };
    sigaltstack(&disable, NULL);
    munmap(alt_mem, alt_size);
    return NULL;
}

int64_t trap_spawn_guest_thread(
    const _STRUCT_ARM_THREAD_STATE64 *parent_ss,
    uint64_t flags,
    uint64_t child_stack,
    uint64_t ptid_ptr,
    uint64_t newtls,
    uint64_t ctid_ptr
) {
    CloneLaunchCtx *ctx = (CloneLaunchCtx *)calloc(1, sizeof(CloneLaunchCtx));
    if (!ctx) return -12;

    for (int i = 0; i < 29; i++) {
        ctx->regs.x[i] = parent_ss->__x[i];
    }
    ctx->regs.x[0] = 0;
    ctx->regs.fp = parent_ss->__fp;
    ctx->regs.lr = parent_ss->__lr;
    ctx->regs.sp = child_stack ? (uint64_t)untag_guest_ptr(child_stack) : parent_ss->__sp;
    ctx->regs.pc = parent_ss->__pc + 4;
    ctx->flags = flags;
    ctx->ptid_ptr = ptid_ptr;
    ctx->newtls = newtls;
    ctx->ctid_ptr = ctid_ptr;
    pthread_mutex_init(&ctx->mu, NULL);
    pthread_cond_init(&ctx->cv, NULL);

    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    int rc = pthread_create(&th, &attr, guest_thread_trampoline, ctx);
    pthread_attr_destroy(&attr);
    if (rc != 0) {
        pthread_cond_destroy(&ctx->cv);
        pthread_mutex_destroy(&ctx->mu);
        free(ctx);
        return -11;
    }

    pthread_mutex_lock(&ctx->mu);
    while (!ctx->ready) {
        pthread_cond_wait(&ctx->cv, &ctx->mu);
    }
    bool ok = ctx->ok;
    pid_t child_tid = ctx->child_tid;
    pthread_mutex_unlock(&ctx->mu);

    pthread_cond_destroy(&ctx->cv);
    pthread_mutex_destroy(&ctx->mu);
    free(ctx);

    return ok ? (int64_t)child_tid : -12;
}

int64_t trap_fork_guest_process(
    const _STRUCT_ARM_THREAD_STATE64 *parent_ss,
    uint64_t flags,
    uint64_t child_stack,
    uint64_t ptid_ptr,
    uint64_t newtls,
    uint64_t ctid_ptr
) {
    int vfork_pipe[2] = {-1, -1};
    bool is_vfork = (flags & L_CLONE_VFORK) != 0;
    if (is_vfork) {
        if (pipe(vfork_pipe) == 0) {
            fcntl(vfork_pipe[0], F_SETFD, FD_CLOEXEC);
            fcntl(vfork_pipe[1], F_SETFD, FD_CLOEXEC);
        } else {
            is_vfork = false;
        }
    }

    pid_t pid = fork();
    if (pid < 0) {
        int err = errno;
        if (is_vfork) {
            close(vfork_pipe[0]);
            close(vfork_pipe[1]);
        }
        return darwin_errno_to_linux(err);
    }

    if (pid == 0) {
        if (is_vfork) {
            close(vfork_pipe[0]);
        }
        trap_reset_after_fork();
        binder_reset_after_fork();
        if ((flags & L_CLONE_SETTLS) && newtls) {
            trap_set_guest_tpidr(newtls);
        }
        pid_t child_pid = getpid();
        if ((flags & L_CLONE_CHILD_SETTID) && ctid_ptr) {
            *(int32_t *)untag_guest_ptr(ctid_ptr) = (int32_t)child_pid;
        }
        if ((flags & L_CLONE_CHILD_CLEARTID) && ctid_ptr) {
            g_clear_tid_addr = (uint64_t)untag_guest_ptr(ctid_ptr);
        }

        GuestThreadRegs child_regs;
        for (int i = 0; i < 29; i++) {
            child_regs.x[i] = parent_ss->__x[i];
        }
        child_regs.x[0] = 0;
        child_regs.fp = parent_ss->__fp;
        child_regs.lr = parent_ss->__lr;
        child_regs.sp = child_stack ? (uint64_t)untag_guest_ptr(child_stack) : parent_ss->__sp;
        child_regs.pc = parent_ss->__pc + 4;

        sigset_t unblk;
        sigemptyset(&unblk);
        sigaddset(&unblk, SIGTRAP);
        sigaddset(&unblk, SIGBUS);
        sigaddset(&unblk, SIGSEGV);
        sigaddset(&unblk, SIGUSR1);
        sigaddset(&unblk, SIGUSR2);
        sigaddset(&unblk, SIGALRM);
        sigprocmask(SIG_UNBLOCK, &unblk, NULL);

        enter_guest_thread_arm64(&child_regs);
        _exit(127);
    }

    if ((flags & L_CLONE_PARENT_SETTID) && ptid_ptr) {
        *(int32_t *)untag_guest_ptr(ptid_ptr) = (int32_t)pid;
    }
    if (is_vfork) {
        close(vfork_pipe[1]);
        char ch = 0;
        while (read(vfork_pipe[0], &ch, 1) < 0 && errno == EINTR) {}
        close(vfork_pipe[0]);
    }
    return (int64_t)pid;
}

static void sigtrap_handler(int sig, siginfo_t *info, void *uap) {
    (void)sig;
    (void)info;
    ucontext_t *uc = (ucontext_t *)uap;
    _STRUCT_ARM_THREAD_STATE64 *ss = &uc->uc_mcontext->__ss;
    uint64_t pc = (uint64_t)ss->__pc;
    uint32_t insn = *(uint32_t *)(uintptr_t)pc;

    if (insn == 0xD42E0000u) {
        __sync_fetch_and_add(&g_stat_syscalls, 1);
        if (ss->__x[8] == 139 /* rt_sigreturn */) {
            trap_sigreturn(ss);
            return;
        }
        bool exited = false;
        bool thread_exit = false;
        int exit_code = 0;
        bool signal_dispatched = false;
        g_in_syscall = 1;
        int64_t ret = linux_syscall_handle(uc, ss, &exited, &thread_exit, &exit_code, &signal_dispatched);
        g_in_syscall = 0;
        if (thread_exit && g_is_worker_thread) {
            if (g_clear_tid_addr != 0) {
                __atomic_store_n((uint32_t *)(uintptr_t)g_clear_tid_addr, 0, __ATOMIC_SEQ_CST);
                linux_futex_wake_addr(g_clear_tid_addr, 1);
            }
            siglongjmp(g_thread_exit_jmp, 1);
        }
        if (exited || thread_exit) {
            if (g_stats) {
                trap_print_stats();
            }
            _exit(exit_code);
        }
        if (!signal_dispatched) {
            ss->__x[0] = (uint64_t)ret;
            ss->__pc = pc + 4;
            uint64_t deliverable = g_pending_signals & ~g_guest_sigmask;
            if (deliverable != 0) {
                for (int lsig = 1; lsig < 64; lsig++) {
                    uint64_t bit = 1ULL << (lsig - 1);
                    if (deliverable & bit) {
                        g_pending_signals &= ~bit;
                        if (dispatch_guest_signal(lsig, 0, ss)) {
                            break;
                        }
                    }
                }
            }
        }
        return;
    }

    if (g_trap_tls && (insn & 0xFFFFFC1Fu) == 0xD42E2000u) {
        __sync_fetch_and_add(&g_stat_tls_reads, 1);
        uint32_t rt = (insn >> 5) & 0x1Fu;
        write_gpr(ss, rt, fast_tls_get());
        ss->__pc = pc + 4;
        return;
    }

    if (g_trap_tls && (insn & 0xFFFFFC1Fu) == 0xD42E4000u) {
        __sync_fetch_and_add(&g_stat_tls_writes, 1);
        uint32_t rt = (insn >> 5) & 0x1Fu;
        fast_tls_set(read_gpr(ss, rt));
        ss->__pc = pc + 4;
        return;
    }

    if (insn == 0xD42E6000u) {
        __sync_fetch_and_add(&g_stat_x18_traps, 1);
        uint32_t orig_insn = 0;
        if (!x18_emu_lookup((uintptr_t)pc, &orig_insn)) {
            char ebuf[256];
            int en = snprintf(ebuf, sizeof(ebuf),
                              "[luros-linux-exec] x18_emu miss at pc=0x%llx\n",
                              (unsigned long long)pc);
            if (en > 0) (void)write(STDERR_FILENO, ebuf, (size_t)en);
            _exit(128 + SIGTRAP);
        }
        uint64_t x18_val = fast_x18_get();
        bool x18_ok = x18_emu_step(uc, &x18_val, orig_insn);
        fast_x18_set(x18_val);
        if (!x18_ok) {
            char ebuf[256];
            int en = snprintf(ebuf, sizeof(ebuf),
                              "[luros-linux-exec] x18_emu unsupported orig_insn=0x%08x at pc=0x%llx\n",
                              (unsigned)orig_insn, (unsigned long long)pc);
            if (en > 0) (void)write(STDERR_FILENO, ebuf, (size_t)en);
            _exit(128 + SIGILL);
        }
        return;
    }

    char buf[256];
    int n = snprintf(buf, sizeof(buf),
                     "[luros-linux-exec] unexpected SIGTRAP at pc=0x%llx insn=0x%08x\n",
                     (unsigned long long)pc, (unsigned)insn);
    if (n > 0) (void)write(STDERR_FILENO, buf, (size_t)n);
    _exit(128 + SIGTRAP);
}

static void wx_fault_handler(int sig, siginfo_t *info, void *uap) {
    ucontext_t *uc = (ucontext_t *)uap;
    _STRUCT_ARM_THREAD_STATE64 *ss = &uc->uc_mcontext->__ss;
    uintptr_t pc = (uintptr_t)ss->__pc;
    uintptr_t fault = info ? (uintptr_t)info->si_addr : 0;

    uintptr_t page = 0;
    size_t psz = 0;
    if (trap_is_wx_page(fault, &page, &psz)) {
        __sync_fetch_and_add(&g_stat_wx_faults, 1);
        if (pc == fault) {
            if (mprotect((void *)page, psz, PROT_READ | PROT_EXEC) == 0) {
                sys_icache_invalidate((void *)page, psz);
                return;
            }
        } else {
            if (mprotect((void *)page, psz, PROT_READ | PROT_WRITE) == 0) {
                return;
            }
        }
    }

    if (sig == SIGSEGV) {
        if (g_trace) {
            char tbuf[256];
            int tn = snprintf(tbuf, sizeof(tbuf),
                              "[trace-fault] sig=%d tid=%d pc=0x%llx insn=0x%08x fault=0x%llx sp=0x%llx lr=0x%llx\n",
                              sig, (int)trap_get_guest_tid(), (unsigned long long)pc,
                              (pc >= 0x10000) ? *(uint32_t *)pc : 0u,
                              (unsigned long long)fault, (unsigned long long)ss->__sp,
                              (unsigned long long)ss->__lr);
            if (tn > 0) (void)write(STDERR_FILENO, tbuf, (size_t)tn);
        }
        if (dispatch_guest_signal(L_SIGSEGV, fault, ss)) {
            return;
        }
    }

    char buf[512];
    int n = snprintf(
        buf, sizeof(buf),
        "[luros-linux-exec] fatal signal=%d tid=%d pc=0x%llx fault=0x%llx sp=0x%llx lr=0x%llx x0=0x%llx x1=0x%llx x8=%llu\n",
        sig,
        (int)trap_get_guest_tid(),
        (unsigned long long)pc,
        (unsigned long long)fault,
        (unsigned long long)ss->__sp,
        (unsigned long long)ss->__lr,
        (unsigned long long)ss->__x[0],
        (unsigned long long)ss->__x[1],
        (unsigned long long)ss->__x[8]
    );
    if (n > 0) {
        size_t len = (size_t)n < sizeof(buf) ? (size_t)n : sizeof(buf) - 1;
        (void)write(STDERR_FILENO, buf, len);
    }
    _exit(128 + sig);
}

bool trap_install_handlers(const LoadedELF *elf, bool trace, bool stats, bool trap_tls) {
    g_host_page_size = (size_t)getpagesize();
    g_trace = trace;
    g_stats = stats;
    g_trap_tls = trap_tls;
    g_loaded_elf = *elf;
    g_next_tid = getpid();
    g_guest_tid = g_next_tid;

    /* Allocate 2-instruction rt_sigreturn stub: mov x8, #139; brk #0x7000 */
    void *stub = mmap(NULL, g_host_page_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (stub == MAP_FAILED) {
        perror("sigreturn stub mmap");
        return false;
    }
    uint32_t *insns = (uint32_t *)stub;
    insns[0] = 0xD2801168u; /* mov x8, #139 */
    insns[1] = 0xD42E0000u; /* brk #0x7000 */
    if (mprotect(stub, g_host_page_size, PROT_READ | PROT_EXEC) != 0) {
        perror("sigreturn stub mprotect");
        return false;
    }
    sys_icache_invalidate(stub, g_host_page_size);
    g_sigreturn_stub_addr = (uint64_t)(uintptr_t)stub;

    linux_syscalls_init(elf, trace, trap_tls);

    size_t alt_size = 256 * 1024;
    void *alt_mem = mmap(NULL, alt_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (alt_mem == MAP_FAILED) {
        perror("sigaltstack mmap");
        return false;
    }
    stack_t alt = {
        .ss_sp = alt_mem,
        .ss_size = alt_size,
        .ss_flags = 0,
    };
    if (sigaltstack(&alt, NULL) != 0) {
        perror("sigaltstack");
        return false;
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = sigtrap_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK | SA_RESTART;
    sigemptyset(&sa.sa_mask);
    if (sigaction(SIGTRAP, &sa, NULL) != 0) {
        perror("sigaction SIGTRAP");
        return false;
    }

    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = wx_fault_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGBUS, &sa, NULL);
    sigaction(SIGSEGV, &sa, NULL);

    sigset_t unblk;
    sigemptyset(&unblk);
    sigaddset(&unblk, SIGTRAP);
    sigaddset(&unblk, SIGBUS);
    sigaddset(&unblk, SIGSEGV);
    sigaddset(&unblk, SIGUSR1);
    sigaddset(&unblk, SIGUSR2);
    sigaddset(&unblk, SIGALRM);
    sigprocmask(SIG_UNBLOCK, &unblk, NULL);
    return true;
}
