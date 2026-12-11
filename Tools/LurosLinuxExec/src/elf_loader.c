#include "elf_loader.h"
#include "fast_trampoline.h"
#include "trap.h"
#include "vfs.h"
#include "x18_emu.h"

#include <errno.h>
#include <fcntl.h>
#include <libkern/OSCacheControl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define LINUX_AT_NULL     0
#define LINUX_AT_PHDR     3
#define LINUX_AT_PHENT    4
#define LINUX_AT_PHNUM    5
#define LINUX_AT_PAGESZ   6
#define LINUX_AT_BASE     7
#define LINUX_AT_FLAGS    8
#define LINUX_AT_ENTRY    9
#define LINUX_AT_UID      11
#define LINUX_AT_EUID     12
#define LINUX_AT_GID      13
#define LINUX_AT_EGID     14
#define LINUX_AT_PLATFORM 15
#define LINUX_AT_HWCAP    16
#define LINUX_AT_CLKTCK   17
#define LINUX_AT_SECURE   23
#define LINUX_AT_RANDOM   25
#define LINUX_AT_EXECFN   31

static size_t align_down(size_t val, size_t align) {
    return val & ~(align - 1);
}

static size_t align_up(size_t val, size_t align) {
    return (val + align - 1) & ~(align - 1);
}

void rewrite_code_range(uint32_t *start, size_t insn_count, bool trap_tls, RewriteStats *stats) {
    uint64_t fast_tls = 0;
    uint64_t fast_scs = 0;
    fast_trampoline_rewrite_range(start, insn_count, trap_tls, true, &fast_tls, &fast_scs);
    if (stats) {
        stats->fast_tls_count += fast_tls;
        stats->fast_scs_count += fast_scs;
    } else if (fast_tls || fast_scs) {
        trap_record_fast_rewrites(fast_tls, fast_scs);
    }

    for (size_t i = 0; i < insn_count; i++) {
        uint32_t insn = start[i];
        if (insn == 0xD4000001u) {
            /* svc #0 -> brk #0x7000 */
            start[i] = 0xD42E0000u;
            if (stats) stats->svc_count++;
        } else if (trap_tls) {
            if ((insn & 0xFFFFFFE0u) == 0xD53BD040u) {
                /* mrs Xt, tpidr_el0 -> brk #(0x7100 + Rt) */
                uint32_t rt = insn & 0x1Fu;
                start[i] = 0xD42E2000u | (rt << 5);
                if (stats) stats->mrs_tpidr_count++;
            } else if ((insn & 0xFFFFFFE0u) == 0xD51BD040u) {
                /* msr tpidr_el0, Xt -> brk #(0x7200 + Rt) */
                uint32_t rt = insn & 0x1Fu;
                start[i] = 0xD42E4000u | (rt << 5);
                if (stats) stats->msr_tpidr_count++;
            }
        }
        if (start[i] == insn && x18_insn_uses_gpr18(insn)) {
            x18_emu_record((uintptr_t)&start[i], insn);
            start[i] = 0xD42E6000u; /* brk #0x7300 */
        }
    }
}

static bool read_entire_file(const char *path, uint8_t **buf_out, size_t *size_out) {
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "luros-linux-exec: open(%s): %s\n", path, strerror(errno));
        return false;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size <= 0) {
        fprintf(stderr, "luros-linux-exec: invalid file %s\n", path);
        close(fd);
        return false;
    }
    size_t sz = (size_t)st.st_size;
    uint8_t *buf = malloc(sz);
    if (!buf) {
        close(fd);
        return false;
    }
    size_t off = 0;
    while (off < sz) {
        ssize_t n = read(fd, buf + off, sz - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            free(buf);
            close(fd);
            return false;
        }
        if (n == 0) break;
        off += (size_t)n;
    }
    close(fd);
    if (off != sz) {
        free(buf);
        return false;
    }
    *buf_out = buf;
    *size_out = sz;
    return true;
}

typedef struct {
    uint64_t entry_pc;
    uint64_t load_bias;
    uint64_t mapped_base;
    uint64_t mapped_end;
    uint64_t at_phdr;
    uint16_t at_phent;
    uint16_t at_phnum;
    char     interp_path[512];
    bool     has_interp;
} MappedImage;

static bool map_elf_image(
    const char *path,
    bool trap_tls,
    bool is_interp,
    RewriteStats *stats,
    MappedImage *out
) {
    memset(out, 0, sizeof(*out));
    uint8_t *file = NULL;
    size_t file_sz = 0;
    if (!read_entire_file(path, &file, &file_sz)) {
        return false;
    }

    if (file_sz < sizeof(Elf64_Ehdr)) {
        fprintf(stderr, "luros-linux-exec: %s too small for ELF header\n", path);
        free(file);
        return false;
    }
    const Elf64_Ehdr *eh = (const Elf64_Ehdr *)file;
    if (eh->e_ident[0] != 0x7F || eh->e_ident[1] != 'E' ||
        eh->e_ident[2] != 'L' || eh->e_ident[3] != 'F') {
        fprintf(stderr, "luros-linux-exec: %s is not an ELF file\n", path);
        free(file);
        return false;
    }
    if (eh->e_ident[4] != 2 || eh->e_ident[5] != 1) {
        fprintf(stderr, "luros-linux-exec: %s is not ELF64 little-endian\n", path);
        free(file);
        return false;
    }
    if (eh->e_machine != EM_AARCH64 || (eh->e_type != ET_EXEC && eh->e_type != ET_DYN)) {
        fprintf(stderr, "luros-linux-exec: %s unsupported type=%u machine=%u\n",
                path, eh->e_type, eh->e_machine);
        free(file);
        return false;
    }
    if (eh->e_phoff + (uint64_t)eh->e_phnum * eh->e_phentsize > file_sz ||
        eh->e_phentsize < sizeof(Elf64_Phdr)) {
        fprintf(stderr, "luros-linux-exec: %s invalid program headers\n", path);
        free(file);
        return false;
    }

    size_t page_sz = (size_t)getpagesize();
    uint64_t min_vaddr = UINT64_MAX;
    uint64_t max_vaddr = 0;
    uint64_t relro_start = 0;
    uint64_t relro_end = 0;
    const Elf64_Phdr *phdrs = (const Elf64_Phdr *)(file + eh->e_phoff);

    for (uint16_t i = 0; i < eh->e_phnum; i++) {
        const Elf64_Phdr *ph = (const Elf64_Phdr *)((const uint8_t *)phdrs + (size_t)i * eh->e_phentsize);
        if (ph->p_type == PT_LOAD) {
            if (ph->p_offset + ph->p_filesz > file_sz || ph->p_memsz < ph->p_filesz) {
                fprintf(stderr, "luros-linux-exec: %s invalid PT_LOAD[%u]\n", path, i);
                free(file);
                return false;
            }
            uint64_t seg_start = align_down((size_t)ph->p_vaddr, page_sz);
            uint64_t seg_end = align_up((size_t)(ph->p_vaddr + ph->p_memsz), page_sz);
            if (seg_start < min_vaddr) min_vaddr = seg_start;
            if (seg_end > max_vaddr) max_vaddr = seg_end;
        } else if (ph->p_type == PT_GNU_RELRO && ph->p_memsz > 0) {
            relro_start = ph->p_vaddr;
            relro_end = ph->p_vaddr + ph->p_memsz;
        } else if (ph->p_type == PT_INTERP && !is_interp) {
            if (ph->p_offset + ph->p_filesz <= file_sz && ph->p_filesz > 0 &&
                ph->p_filesz < sizeof(out->interp_path)) {
                memcpy(out->interp_path, file + ph->p_offset, ph->p_filesz);
                out->interp_path[ph->p_filesz] = '\0';
                out->has_interp = true;
            }
        }
    }

    if (min_vaddr >= max_vaddr) {
        fprintf(stderr, "luros-linux-exec: %s has no PT_LOAD segments\n", path);
        free(file);
        return false;
    }

    size_t span = (size_t)(max_vaddr - min_vaddr);
    void *hint = (eh->e_type == ET_EXEC && min_vaddr >= page_sz) ? (void *)(uintptr_t)min_vaddr : NULL;
    void *mapped = mmap(hint, span, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapped == MAP_FAILED) {
        fprintf(stderr, "luros-linux-exec: mmap(%s, %zu) failed: %s\n", path, span, strerror(errno));
        free(file);
        return false;
    }
    if (eh->e_type == ET_EXEC && (uintptr_t)mapped != min_vaddr) {
        munmap(mapped, span);
        mapped = mmap((void *)(uintptr_t)min_vaddr, span, PROT_READ | PROT_WRITE,
                      MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
        if (mapped == MAP_FAILED) {
            fprintf(stderr, "luros-linux-exec: mmap(FIXED 0x%llx, %zu) failed: %s\n",
                    (unsigned long long)min_vaddr, span, strerror(errno));
            free(file);
            return false;
        }
    }

    uint64_t load_bias = (uint64_t)(uintptr_t)mapped - min_vaddr;

    for (uint16_t i = 0; i < eh->e_phnum; i++) {
        const Elf64_Phdr *ph = (const Elf64_Phdr *)((const uint8_t *)phdrs + (size_t)i * eh->e_phentsize);
        if (ph->p_type != PT_LOAD) continue;
        void *dst = (void *)(uintptr_t)(load_bias + ph->p_vaddr);
        if (ph->p_filesz > 0) {
            memcpy(dst, file + ph->p_offset, ph->p_filesz);
        }
        if (ph->p_memsz > ph->p_filesz) {
            memset((uint8_t *)dst + ph->p_filesz, 0, ph->p_memsz - ph->p_filesz);
        }
    }

    /* Apply static-PIE R_AARCH64_RELATIVE relocations when no PT_INTERP is present */
    if (eh->e_type == ET_DYN && !out->has_interp && !is_interp) {
        uint64_t dyn_vaddr = 0;
        uint64_t dyn_size = 0;
        for (uint16_t i = 0; i < eh->e_phnum; i++) {
            const Elf64_Phdr *ph = (const Elf64_Phdr *)((const uint8_t *)phdrs + (size_t)i * eh->e_phentsize);
            if (ph->p_type == PT_DYNAMIC) {
                dyn_vaddr = ph->p_vaddr;
                dyn_size = ph->p_memsz;
                break;
            }
        }
        if (dyn_vaddr != 0 && dyn_size >= sizeof(Elf64_Dyn)) {
            const Elf64_Dyn *dyn = (const Elf64_Dyn *)(uintptr_t)(load_bias + dyn_vaddr);
            size_t dyn_count = (size_t)(dyn_size / sizeof(Elf64_Dyn));
            uint64_t rela_vaddr = 0;
            uint64_t rela_sz = 0;
            uint64_t rela_ent = sizeof(Elf64_Rela);
            for (size_t i = 0; i < dyn_count && dyn[i].d_tag != DT_NULL; i++) {
                if (dyn[i].d_tag == DT_RELA) rela_vaddr = dyn[i].d_val;
                else if (dyn[i].d_tag == DT_RELASZ) rela_sz = dyn[i].d_val;
                else if (dyn[i].d_tag == DT_RELAENT) rela_ent = dyn[i].d_val;
            }
            if (rela_vaddr != 0 && rela_sz > 0 && rela_ent >= sizeof(Elf64_Rela)) {
                size_t count = (size_t)(rela_sz / rela_ent);
                const uint8_t *base = (const uint8_t *)(uintptr_t)(load_bias + rela_vaddr);
                for (size_t i = 0; i < count; i++) {
                    const Elf64_Rela *r = (const Elf64_Rela *)(base + i * rela_ent);
                    uint32_t rtype = (uint32_t)(r->r_info & 0xFFFFFFFFu);
                    if (rtype == R_AARCH64_RELATIVE) {
                        uint64_t *slot = (uint64_t *)(uintptr_t)(load_bias + r->r_offset);
                        *slot = (uint64_t)((int64_t)load_bias + r->r_addend);
                    }
                }
            }
        }
    }

    /* Locate AT_PHDR inside mapped memory; for static-PIE (ET_DYN without PT_INTERP),
     * Bionic's libc.a passes load_bias=0 to __bionic_get_tls_segment, so provide a
     * patched phdr copy whose PT_TLS.p_vaddr includes load_bias. */
    uint64_t at_phdr = 0;
    if (eh->e_type == ET_DYN && !out->has_interp && !is_interp) {
        size_t ph_bytes = (size_t)eh->e_phnum * eh->e_phentsize;
        void *ph_page = mmap(NULL, align_up(ph_bytes, page_sz), PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANON, -1, 0);
        if (ph_page != MAP_FAILED) {
            memcpy(ph_page, phdrs, ph_bytes);
            for (uint16_t i = 0; i < eh->e_phnum; i++) {
                Elf64_Phdr *ph = (Elf64_Phdr *)((uint8_t *)ph_page + (size_t)i * eh->e_phentsize);
                if (ph->p_type == PT_PHDR) {
                    ph->p_vaddr = (uint64_t)(uintptr_t)ph_page;
                    ph->p_paddr = ph->p_vaddr;
                } else if (ph->p_memsz > 0 || ph->p_vaddr > 0) {
                    ph->p_vaddr += load_bias;
                    ph->p_paddr += load_bias;
                }
            }
            mprotect(ph_page, align_up(ph_bytes, page_sz), PROT_READ);
            at_phdr = (uint64_t)(uintptr_t)ph_page;
        }
    }
    if (at_phdr == 0) {
        for (uint16_t i = 0; i < eh->e_phnum; i++) {
            const Elf64_Phdr *ph = (const Elf64_Phdr *)((const uint8_t *)phdrs + (size_t)i * eh->e_phentsize);
            if (ph->p_type == PT_LOAD &&
                eh->e_phoff >= ph->p_offset &&
                eh->e_phoff + (uint64_t)eh->e_phnum * eh->e_phentsize <= ph->p_offset + ph->p_filesz) {
                at_phdr = load_bias + ph->p_vaddr + (eh->e_phoff - ph->p_offset);
                break;
            }
        }
    }
    if (at_phdr == 0) {
        size_t ph_bytes = (size_t)eh->e_phnum * eh->e_phentsize;
        void *ph_page = mmap(NULL, align_up(ph_bytes, page_sz), PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANON, -1, 0);
        if (ph_page != MAP_FAILED) {
            memcpy(ph_page, phdrs, ph_bytes);
            mprotect(ph_page, align_up(ph_bytes, page_sz), PROT_READ);
            at_phdr = (uint64_t)(uintptr_t)ph_page;
        }
    }

    /* Instruction rewrite: prefer SHF_EXECINSTR sections, fallback to PF_X segments */
    bool rewrote_sections = false;
    if (eh->e_shoff != 0 && eh->e_shnum > 0 &&
        eh->e_shentsize >= sizeof(Elf64_Shdr) &&
        eh->e_shoff + (uint64_t)eh->e_shnum * eh->e_shentsize <= file_sz) {
        for (uint16_t i = 0; i < eh->e_shnum; i++) {
            const Elf64_Shdr *sh = (const Elf64_Shdr *)(file + eh->e_shoff + (size_t)i * eh->e_shentsize);
            if ((sh->sh_flags & SHF_EXECINSTR) && sh->sh_size >= 4 && sh->sh_addr != 0) {
                uint64_t va = load_bias + sh->sh_addr;
                if (va >= (uint64_t)(uintptr_t)mapped &&
                    va + sh->sh_size <= (uint64_t)(uintptr_t)mapped + span) {
                    rewrite_code_range((uint32_t *)(uintptr_t)va, (size_t)(sh->sh_size / 4), trap_tls, stats);
                    rewrote_sections = true;
                }
            }
        }
    }
    if (!rewrote_sections) {
        for (uint16_t i = 0; i < eh->e_phnum; i++) {
            const Elf64_Phdr *ph = (const Elf64_Phdr *)((const uint8_t *)phdrs + (size_t)i * eh->e_phentsize);
            if (ph->p_type == PT_LOAD && (ph->p_flags & PF_X) && ph->p_filesz >= 4) {
                uint64_t va = load_bias + ph->p_vaddr;
                rewrite_code_range((uint32_t *)(uintptr_t)va, (size_t)(ph->p_filesz / 4), trap_tls, stats);
            }
        }
    }

    /* Record non-RELRO writable segments so 16 KiB RELRO rounding cannot strip .data/.bss write perms */
    for (uint16_t i = 0; i < eh->e_phnum; i++) {
        const Elf64_Phdr *ph = (const Elf64_Phdr *)((const uint8_t *)phdrs + (size_t)i * eh->e_phentsize);
        if (ph->p_type != PT_LOAD || !(ph->p_flags & PF_W) || ph->p_memsz == 0) continue;
        uint64_t s = ph->p_vaddr;
        uint64_t e = ph->p_vaddr + ph->p_memsz;
        if (relro_end > relro_start) {
            if (s < relro_start) {
                uint64_t pre_end = e < relro_start ? e : relro_start;
                trap_register_pinned_rw((uintptr_t)(load_bias + s), (size_t)(pre_end - s));
            }
            if (e > relro_end) {
                uint64_t post_start = s > relro_end ? s : relro_end;
                trap_register_pinned_rw((uintptr_t)(load_bias + post_start), (size_t)(e - post_start));
            }
        } else {
            trap_register_pinned_rw((uintptr_t)(load_bias + s), (size_t)(e - s));
        }
    }

    /* Apply host 16 KiB page protections and register W^X boundary pages */
    for (uint64_t page_va = min_vaddr; page_va < max_vaddr; page_va += page_sz) {
        uint32_t flags = 0;
        for (uint16_t i = 0; i < eh->e_phnum; i++) {
            const Elf64_Phdr *ph = (const Elf64_Phdr *)((const uint8_t *)phdrs + (size_t)i * eh->e_phentsize);
            if (ph->p_type != PT_LOAD || ph->p_memsz == 0) continue;
            uint64_t seg_start = align_down((size_t)ph->p_vaddr, page_sz);
            uint64_t seg_end = align_up((size_t)(ph->p_vaddr + ph->p_memsz), page_sz);
            if (page_va >= seg_start && page_va < seg_end) {
                flags |= ph->p_flags;
            }
        }
        if (flags == 0) continue;

        void *host_page = (void *)(uintptr_t)(load_bias + page_va);
        int vma_prot = 0;
        if (flags & PF_R) vma_prot |= PROT_READ;
        if (flags & PF_W) vma_prot |= PROT_WRITE;
        if (flags & PF_X) vma_prot |= PROT_EXEC;
        vfs_record_vma((uint64_t)(uintptr_t)host_page, (uint64_t)(uintptr_t)host_page + page_sz, vma_prot, path);
        if ((flags & PF_X) && (flags & PF_W)) {
            trap_register_wx_page(host_page, page_sz);
            if (mprotect(host_page, page_sz, PROT_READ | PROT_EXEC) != 0) {
                fprintf(stderr, "luros-linux-exec: mprotect W^X page failed: %s\n", strerror(errno));
                free(file);
                return false;
            }
            sys_icache_invalidate(host_page, page_sz);
            if (stats) stats->wx_pages++;
        } else if (flags & PF_X) {
            if (mprotect(host_page, page_sz, PROT_READ | PROT_EXEC) != 0) {
                fprintf(stderr, "luros-linux-exec: mprotect RX page failed: %s\n", strerror(errno));
                free(file);
                return false;
            }
            sys_icache_invalidate(host_page, page_sz);
        } else if (flags & PF_W) {
            mprotect(host_page, page_sz, PROT_READ | PROT_WRITE);
        } else {
            mprotect(host_page, page_sz, PROT_READ);
        }
    }

    out->entry_pc = load_bias + eh->e_entry;
    out->load_bias = load_bias;
    out->mapped_base = (uint64_t)(uintptr_t)mapped;
    out->mapped_end = (uint64_t)(uintptr_t)mapped + span;
    out->at_phdr = at_phdr;
    out->at_phent = eh->e_phentsize;
    out->at_phnum = eh->e_phnum;

    free(file);
    return true;
}

static uint64_t push_bytes(uintptr_t *sp, const void *data, size_t len) {
    *sp -= len;
    memcpy((void *)*sp, data, len);
    return (uint64_t)*sp;
}

static uint64_t push_str(uintptr_t *sp, const char *s) {
    return push_bytes(sp, s, strlen(s) + 1);
}

bool elf_load_executable(
    const char *path,
    const char *sysroot,
    int guest_argc,
    char **guest_argv,
    char **guest_envp,
    bool trap_tls,
    LoadedELF *out
) {
    memset(out, 0, sizeof(*out));
    out->exec_path = path;
    vfs_set_sysroot(sysroot);

    MappedImage main_img;
    if (!map_elf_image(path, trap_tls, false, &out->stats, &main_img)) {
        return false;
    }

    uint64_t entry_pc = main_img.entry_pc;
    uint64_t at_base = 0;
    uint64_t mapped_end = main_img.mapped_end;

    if (main_img.has_interp) {
        char resolved_interp[1024];
        vfs_resolve_path(-100, main_img.interp_path, resolved_interp, sizeof(resolved_interp));
        MappedImage interp_img;
        if (!map_elf_image(resolved_interp, trap_tls, true, &out->stats, &interp_img)) {
            fprintf(stderr, "luros-linux-exec: failed to load PT_INTERP '%s'\n", resolved_interp);
            return false;
        }
        entry_pc = interp_img.entry_pc;
        at_base = interp_img.mapped_base;
        if (interp_img.mapped_end > mapped_end) {
            mapped_end = interp_img.mapped_end;
        }
    }

    size_t stack_size = 8 * 1024 * 1024;
    void *stack_mem = mmap(NULL, stack_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (stack_mem == MAP_FAILED) {
        fprintf(stderr, "luros-linux-exec: stack mmap failed: %s\n", strerror(errno));
        return false;
    }
    vfs_record_vma((uint64_t)(uintptr_t)stack_mem, (uint64_t)(uintptr_t)stack_mem + stack_size,
                   PROT_READ | PROT_WRITE, "[stack]");

    uintptr_t sp = (uintptr_t)stack_mem + stack_size - 64;

    int envc = 0;
    if (guest_envp) {
        while (guest_envp[envc] != NULL) envc++;
    }

    uint64_t *argv_ptrs = calloc((size_t)(guest_argc + 1), sizeof(uint64_t));
    uint64_t *envp_ptrs = calloc((size_t)(envc + 1), sizeof(uint64_t));
    if (!argv_ptrs || !envp_ptrs) {
        free(argv_ptrs);
        free(envp_ptrs);
        return false;
    }

    uint64_t execfn_ptr = push_str(&sp, path);
    uint64_t platform_ptr = push_str(&sp, "aarch64");
    uint8_t rand_bytes[16];
    arc4random_buf(rand_bytes, sizeof(rand_bytes));
    uint64_t random_ptr = push_bytes(&sp, rand_bytes, sizeof(rand_bytes));

    for (int i = envc - 1; i >= 0; i--) {
        envp_ptrs[i] = push_str(&sp, guest_envp[i]);
    }
    for (int i = guest_argc - 1; i >= 0; i--) {
        argv_ptrs[i] = push_str(&sp, guest_argv[i]);
    }

    sp &= ~(uintptr_t)15;

    typedef struct {
        uint64_t key;
        uint64_t val;
    } AuxEntry;

    AuxEntry aux[] = {
        { LINUX_AT_PHDR,     main_img.at_phdr },
        { LINUX_AT_PHENT,    main_img.at_phent },
        { LINUX_AT_PHNUM,    main_img.at_phnum },
        { LINUX_AT_PAGESZ,   main_img.has_interp ? 4096ULL : (uint64_t)getpagesize() },
        { LINUX_AT_BASE,     at_base },
        { LINUX_AT_FLAGS,    0 },
        { LINUX_AT_ENTRY,    main_img.entry_pc },
        { LINUX_AT_UID,      (uint64_t)getuid() },
        { LINUX_AT_EUID,     (uint64_t)geteuid() },
        { LINUX_AT_GID,      (uint64_t)getgid() },
        { LINUX_AT_EGID,     (uint64_t)getegid() },
        { LINUX_AT_PLATFORM, platform_ptr },
        { LINUX_AT_HWCAP,    0x1FBu },
        { LINUX_AT_CLKTCK,   100 },
        { LINUX_AT_SECURE,   0 },
        { LINUX_AT_RANDOM,   random_ptr },
        { LINUX_AT_EXECFN,   execfn_ptr },
        { LINUX_AT_NULL,     0 },
    };
    size_t aux_count = sizeof(aux) / sizeof(aux[0]);

    size_t frame_words = 1 + (size_t)guest_argc + 1 + (size_t)envc + 1 + aux_count * 2;
    size_t frame_bytes = frame_words * sizeof(uint64_t);
    sp -= frame_bytes;
    sp &= ~(uintptr_t)15;

    uint64_t *frame = (uint64_t *)sp;
    size_t idx = 0;
    frame[idx++] = (uint64_t)guest_argc;
    for (int i = 0; i < guest_argc; i++) frame[idx++] = argv_ptrs[i];
    frame[idx++] = 0;
    for (int i = 0; i < envc; i++) frame[idx++] = envp_ptrs[i];
    frame[idx++] = 0;

    uint64_t auxv_addr = (uint64_t)(uintptr_t)&frame[idx];
    for (size_t i = 0; i < aux_count; i++) {
        frame[idx++] = aux[i].key;
        frame[idx++] = aux[i].val;
    }

    free(argv_ptrs);
    free(envp_ptrs);

    out->entry_pc = entry_pc;
    out->guest_sp = (uint64_t)sp;
    out->at_phdr = main_img.at_phdr;
    out->at_phent = main_img.at_phent;
    out->at_phnum = main_img.at_phnum;
    out->at_entry = main_img.entry_pc;
    out->at_base = at_base;
    out->auxv_addr = auxv_addr;
    out->auxv_size = aux_count * sizeof(AuxEntry);
    out->mapped_end = mapped_end;
    return true;
}
