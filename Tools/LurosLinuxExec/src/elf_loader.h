#ifndef LUROS_ELF_LOADER_H
#define LUROS_ELF_LOADER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define EI_NIDENT 16

typedef struct { unsigned char e_ident[EI_NIDENT]; uint16_t e_type; uint16_t e_machine; uint32_t e_version; uint64_t e_entry; uint64_t e_phoff; uint64_t e_shoff; uint32_t e_flags; uint16_t e_ehsize; uint16_t e_phentsize; uint16_t e_phnum; uint16_t e_shentsize; uint16_t e_shnum; uint16_t e_shstrndx; } Elf64_Ehdr;
typedef struct { uint32_t p_type; uint32_t p_flags; uint64_t p_offset; uint64_t p_vaddr; uint64_t p_paddr; uint64_t p_filesz; uint64_t p_memsz; uint64_t p_align; } Elf64_Phdr;
typedef struct { uint32_t sh_name; uint32_t sh_type; uint64_t sh_flags; uint64_t sh_addr; uint64_t sh_offset; uint64_t sh_size; uint32_t sh_link; uint32_t sh_info; uint64_t sh_addralign; uint64_t sh_entsize; } Elf64_Shdr;

#define ET_EXEC 2
#define ET_DYN  3
#define EM_AARCH64 183

typedef struct { int64_t d_tag; uint64_t d_val; } Elf64_Dyn;
typedef struct { uint64_t r_offset; uint64_t r_info; int64_t r_addend; } Elf64_Rela;

#define PT_NULL 0
#define PT_LOAD 1
#define PT_DYNAMIC 2
#define PT_INTERP 3
#define PT_NOTE 4
#define PT_PHDR 6
#define PT_TLS 7
#define PT_GNU_RELRO 0x6474e552u
#define DT_NULL 0
#define DT_RELA 7
#define DT_RELASZ 8
#define DT_RELAENT 9
#define R_AARCH64_RELATIVE 1027
#define PF_X 0x1
#define PF_W 0x2
#define PF_R 0x4
#define SHF_EXECINSTR 0x4

typedef struct { uint64_t svc_count; uint64_t mrs_tpidr_count; uint64_t msr_tpidr_count; uint64_t fast_tls_count; uint64_t fast_scs_count; uint64_t wx_pages; } RewriteStats;
typedef struct { uint64_t entry_pc; uint64_t guest_sp; uint64_t at_phdr; uint64_t at_phent; uint64_t at_phnum; uint64_t at_entry; uint64_t at_base; uint64_t auxv_addr; size_t auxv_size; uint64_t mapped_end; const char *exec_path; RewriteStats stats; } LoadedELF;

void rewrite_code_range(uint32_t *start, size_t insn_count, bool trap_tls, RewriteStats *stats);
bool elf_load_executable(const char *path, const char *sysroot, int guest_argc, char **guest_argv, char **guest_envp, bool trap_tls, LoadedELF *out);

#endif
