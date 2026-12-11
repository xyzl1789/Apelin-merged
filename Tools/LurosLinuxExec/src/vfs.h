#ifndef LUROS_VFS_H
#define LUROS_VFS_H

#include "elf_loader.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
typedef enum { VFS_HOST_PATH = 0, VFS_PROC_MAPS, VFS_PROC_AUXV, VFS_PROC_CMDLINE, VFS_PROC_EXE, VFS_PROC_STATUS, VFS_PROC_STAT } VfsKind;
void vfs_set_sysroot(const char *sysroot);
void vfs_init(const char *sysroot, const LoadedELF *elf, int guest_argc, char **guest_argv);
void vfs_record_vma(uint64_t start, uint64_t end, int prot, const char *name);
void vfs_remove_vma(uint64_t start, uint64_t end);
void vfs_protect_vma(uint64_t start, uint64_t end, int prot);
VfsKind vfs_resolve_path(int linux_dirfd, const char *guest_path, char *host_out, size_t host_out_sz);
int vfs_open_synthetic(VfsKind kind, int darwin_flags);

#endif
