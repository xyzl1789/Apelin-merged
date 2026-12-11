#ifndef LUROS_TRAP_H
#define LUROS_TRAP_H

#include "elf_loader.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <sys/ucontext.h>

typedef struct { uint64_t x[29]; uint64_t fp; uint64_t lr; uint64_t sp; uint64_t pc; } GuestThreadRegs;
const char *luros_get_self_exec_path(void);
const char *luros_get_sysroot(void);
const char *luros_get_binder_sock(void);
void trap_register_wx_page(void *addr, size_t len);
void trap_unregister_wx_page(void *addr, size_t len);
bool trap_is_wx_page(uintptr_t addr, uintptr_t *page_base_out, size_t *page_size_out);
void trap_register_pinned_rw(uintptr_t start, size_t len);
bool trap_overlaps_pinned_rw(uintptr_t start, size_t len);
void trap_set_guest_tpidr(uint64_t val);
uint64_t trap_get_guest_tpidr(void);
pid_t trap_get_guest_tid(void);
void trap_set_clear_tid_addr(uint64_t addr);
int64_t trap_spawn_guest_thread(const _STRUCT_ARM_THREAD_STATE64 *parent_ss, uint64_t flags, uint64_t child_stack, uint64_t ptid_ptr, uint64_t newtls, uint64_t ctid_ptr);
int64_t trap_fork_guest_process(const _STRUCT_ARM_THREAD_STATE64 *parent_ss, uint64_t flags, uint64_t child_stack, uint64_t ptid_ptr, uint64_t newtls, uint64_t ctid_ptr);
void trap_reset_after_fork(void);
int64_t trap_rt_sigaction(int linux_sig, uint64_t act_ptr, uint64_t oldact_ptr);
int64_t trap_rt_sigprocmask(ucontext_t *uc, int how, uint64_t set_ptr, uint64_t oldset_ptr, size_t sigsetsize);
int64_t trap_rt_sigsuspend(ucontext_t *uc, _STRUCT_ARM_THREAD_STATE64 *ss, uint64_t mask_ptr, size_t sigsetsize, bool *signal_dispatched);
int trap_linux_sig_to_darwin(int lsig);
int trap_darwin_sig_to_linux(int dsig);
int trap_deliver_self_signal(_STRUCT_ARM_THREAD_STATE64 *ss, int linux_sig);
void trap_sigreturn(_STRUCT_ARM_THREAD_STATE64 *ss);
bool trap_install_handlers(const LoadedELF *elf, bool trace, bool stats, bool trap_tls);
void trap_record_fast_rewrites(uint64_t fast_tls, uint64_t fast_scs);
void trap_print_stats(void);

#endif
