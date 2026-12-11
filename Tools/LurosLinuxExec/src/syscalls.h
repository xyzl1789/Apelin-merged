#ifndef LUROS_SYSCALLS_H
#define LUROS_SYSCALLS_H

#include "elf_loader.h"
#include <stdbool.h>
#include <stdint.h>
#include <sys/ucontext.h>
void linux_syscalls_init(const LoadedELF *elf, bool trace, bool trap_tls);
int64_t darwin_errno_to_linux(int err);
void linux_futex_wake_addr(uint64_t uaddr, uint32_t count);
int64_t linux_syscall_handle(ucontext_t *uc, _STRUCT_ARM_THREAD_STATE64 *ss, bool *exited, bool *thread_exit, int *exit_code, bool *signal_dispatched);

#endif
