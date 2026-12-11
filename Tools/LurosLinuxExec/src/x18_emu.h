#ifndef LUROS_X18_EMU_H
#define LUROS_X18_EMU_H
#include <stdbool.h>
#include <stdint.h>
#include <sys/ucontext.h>
void x18_emu_record(uintptr_t pc, uint32_t orig_insn);
bool x18_emu_lookup(uintptr_t pc, uint32_t *orig_out);
void x18_emu_clear_range(uintptr_t start, uintptr_t end);
bool x18_insn_uses_gpr18(uint32_t insn);
bool x18_emu_step(ucontext_t *uc, uint64_t *guest_x18, uint32_t orig_insn);
#endif
