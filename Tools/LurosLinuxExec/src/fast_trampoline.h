#ifndef LUROS_FAST_TRAMPOLINE_H
#define LUROS_FAST_TRAMPOLINE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
bool fast_trampoline_init(void);
bool fast_trampoline_ready(void);
void fast_trampoline_thread_reset(void);
uint64_t fast_tls_get(void);
void fast_tls_set(uint64_t val);
uint64_t fast_x18_get(void);
void fast_x18_set(uint64_t val);
void fast_trampoline_rewrite_range(uint32_t *start,size_t insn_count,bool rewrite_tls,bool rewrite_scs,uint64_t *out_fast_tls,uint64_t *out_fast_scs);
#endif
