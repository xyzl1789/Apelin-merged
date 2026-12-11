#include "binder_client.h"
#include "display_bridge.h"
#include "elf_loader.h"
#include "fast_trampoline.h"
#include "trap.h"
#include "vfs.h"
#include <limits.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
extern char **environ;
extern int proc_pidpath(int pid, void *buffer, uint32_t buffersize);
extern void enter_guest_arm64(uint64_t entry_pc, uint64_t guest_sp);
static char g_self_exec_path[PATH_MAX] = {0};
static char g_cli_sysroot[PATH_MAX] = {0};
static char g_cli_binder_sock[PATH_MAX] = {0};
const char *luros_get_self_exec_path(void) { return g_self_exec_path[0] ? g_self_exec_path : NULL; }
const char *luros_get_sysroot(void) { return g_cli_sysroot[0] ? g_cli_sysroot : NULL; }
const char *luros_get_binder_sock(void) { return g_cli_binder_sock[0] ? g_cli_binder_sock : NULL; }
static void print_usage(const char *argv0) { fprintf(stderr,"Usage: %s [--trace] [--stats] [--trap-tls|--native-tls] [--sysroot <dir>] [--binder-sock <path>] [--display-shm <path>] [--input-sock <path>] <elf-path> [args...]\n",argv0); }
int main(int argc,char **argv){bool trace=false,stats=false,trap_tls=true;const char *sysroot=NULL;const char *binder_sock=getenv("LUROS_BINDER_SOCK");const char *display_shm=getenv("LUROS_DISPLAY_SHM");const char *input_sock=getenv("LUROS_INPUT_SOCK");int arg_idx=1;if(proc_pidpath(getpid(),g_self_exec_path,sizeof(g_self_exec_path))<=0)if(realpath(argv[0],g_self_exec_path)==NULL)snprintf(g_self_exec_path,sizeof(g_self_exec_path),"%s",argv[0]);while(arg_idx<argc&&strncmp(argv[arg_idx],"--",2)==0){const char*flag=argv[arg_idx];if(strcmp(flag,"--trace")==0)trace=true;else if(strcmp(flag,"--stats")==0)stats=true;else if(strcmp(flag,"--trap-tls")==0)trap_tls=true;else if(strcmp(flag,"--native-tls")==0)trap_tls=false;else if(strcmp(flag,"--sysroot")==0){if(arg_idx+1>=argc){print_usage(argv[0]);return 2;}sysroot=argv[++arg_idx];}else if(strcmp(flag,"--binder-sock")==0){if(arg_idx+1>=argc){print_usage(argv[0]);return 2;}binder_sock=argv[++arg_idx];}else if(strcmp(flag,"--display-shm")==0){if(arg_idx+1>=argc){print_usage(argv[0]);return 2;}display_shm=argv[++arg_idx];}else if(strcmp(flag,"--input-sock")==0){if(arg_idx+1>=argc){print_usage(argv[0]);return 2;}input_sock=argv[++arg_idx];}else if(strcmp(flag,"--")==0){arg_idx++;break;}else{print_usage(argv[0]);return 2;}arg_idx++;}if(arg_idx>=argc){print_usage(argv[0]);return 2;}if(sysroot&&sysroot[0]){if(realpath(sysroot,g_cli_sysroot)==NULL)snprintf(g_cli_sysroot,sizeof(g_cli_sysroot),"%s",sysroot);}if(binder_sock&&binder_sock[0]){snprintf(g_cli_binder_sock,sizeof(g_cli_binder_sock),"%s",binder_sock);binder_set_socket_path(g_cli_binder_sock);}else binder_set_socket_path(NULL);display_bridge_init(display_shm,input_sock);signal(SIGPIPE,SIG_IGN);fast_trampoline_init();const char*elf_path=argv[arg_idx];int guest_argc=argc-arg_idx;char**guest_argv=&argv[arg_idx];LoadedELF elf;if(!elf_load_executable(elf_path,sysroot,guest_argc,guest_argv,environ,trap_tls,&elf))return 1;vfs_init(sysroot,&elf,guest_argc,guest_argv);if(!trap_install_handlers(&elf,trace,stats,trap_tls))return 1;enter_guest_arm64(elf.entry_pc,elf.guest_sp);return 1;}
