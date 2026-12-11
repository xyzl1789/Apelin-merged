HOST_CLANG := $(shell which clang)
LDID       := $(shell which ldid)
IOS_SDK    ?= $(SDKROOT)
NDK_BIN    ?= $(HOME)/Documents/wiki.qaq.apelin/Android/sdk/ndk/27.3.13750724/toolchains/llvm/prebuilt/darwin-x86_64/bin
NDK_CLANG  := $(NDK_BIN)/aarch64-linux-android29-clang
NDK_CLANG35 := $(NDK_BIN)/aarch64-linux-android35-clang
NDK_CXX    := $(NDK_BIN)/aarch64-linux-android29-clang++

HOST_CFLAGS := -arch arm64 -isysroot "$(IOS_SDK)" -miphoneos-version-min=16.0 -O2 -Wall -Wextra
BUILD_DIR   := build

RUNNER_SRCS  := src/main.c src/elf_loader.c src/fast_trampoline.c src/trap.c src/syscalls.c src/vfs.c src/net_epoll.c src/binder_client.c src/display_bridge.c src/x18_emu.c src/entry.S
RUNNER_HDRS  := src/elf_loader.h src/trap.h src/syscalls.h src/vfs.h src/net_epoll.h src/binder_client.h src/binder_proto.h src/display_bridge.h src/display_proto.h src/fast_trampoline.h src/x18_emu.h
RUNNER_BIN   := $(BUILD_DIR)/luros-linux-exec
BINDERD_BIN  := $(BUILD_DIR)/luros-binderd
PROBE_BIN    := $(BUILD_DIR)/probe

TEST_RAW_BIN        := $(BUILD_DIR)/01_raw_asm.elf
TEST_BIONIC_4K_BIN  := $(BUILD_DIR)/02_bionic_hello_4k.elf
TEST_BIONIC_16K_BIN := $(BUILD_DIR)/02_bionic_hello_16k.elf
TEST_BENCH_NATIVE   := $(BUILD_DIR)/03_native_bench.macho
TEST_BENCH_ANDROID  := $(BUILD_DIR)/03_native_bench.elf
TEST_THREADS_BIN    := $(BUILD_DIR)/04_bionic_threads.elf
TEST_VFS_BIN        := $(BUILD_DIR)/05_vfs_proc_test.elf
TEST_NET_BIN        := $(BUILD_DIR)/06_net_epoll_test.elf
TEST_CHILD_HELPER   := $(BUILD_DIR)/test_sysroot/bin/child_helper
TEST_FORK_SCM_BIN   := $(BUILD_DIR)/07_fork_exec_scm_test.elf
TEST_BINDER_BIN     := $(BUILD_DIR)/08_binder_ipc_test.elf
TEST_SIG_ASHMEM_BIN := $(BUILD_DIR)/09_signals_ashmem_props_test.elf
TEST_ADBD_BIN       := $(BUILD_DIR)/10_mini_adbd_test.elf
TEST_SCS_BIN        := $(BUILD_DIR)/11_android15_scs_bench.elf
TEST_GUI_BIN        := $(BUILD_DIR)/12_android15_gui_demo.elf

.PHONY: all probe runner binderd tests check clean

all: probe runner binderd tests

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

probe: $(PROBE_BIN)

$(PROBE_BIN): probe.c entitlements.plist | $(BUILD_DIR)
	"$(HOST_CLANG)" $(HOST_CFLAGS) probe.c -o $(PROBE_BIN)
	"$(LDID)" -Sentitlements.plist $(PROBE_BIN)

runner: $(RUNNER_BIN)

$(RUNNER_BIN): $(RUNNER_SRCS) $(RUNNER_HDRS) entitlements.plist | $(BUILD_DIR)
	"$(HOST_CLANG)" $(HOST_CFLAGS) -Isrc $(RUNNER_SRCS) -o $(RUNNER_BIN)
	"$(LDID)" -Sentitlements.plist $(RUNNER_BIN)

binderd: $(BINDERD_BIN)

$(BINDERD_BIN): src/binderd.c src/binder_proto.h entitlements.plist | $(BUILD_DIR)
	"$(HOST_CLANG)" $(HOST_CFLAGS) -Isrc src/binderd.c -o $(BINDERD_BIN)
	"$(LDID)" -Sentitlements.plist $(BINDERD_BIN)

tests: $(TEST_RAW_BIN) $(TEST_BIONIC_4K_BIN) $(TEST_BIONIC_16K_BIN) $(TEST_BENCH_NATIVE) $(TEST_BENCH_ANDROID) \
       $(TEST_THREADS_BIN) $(TEST_VFS_BIN) $(TEST_NET_BIN) $(TEST_CHILD_HELPER) \
       $(TEST_FORK_SCM_BIN) $(TEST_BINDER_BIN) $(TEST_SIG_ASHMEM_BIN) $(TEST_ADBD_BIN) \
       $(TEST_SCS_BIN) $(TEST_GUI_BIN)

$(TEST_RAW_BIN): tests/01_raw_asm.S | $(BUILD_DIR)
	"$(NDK_CLANG)" -nostdlib -pie -Wl,--no-dynamic-linker -Wl,-e,_start tests/01_raw_asm.S -o $(TEST_RAW_BIN)

$(TEST_BIONIC_4K_BIN): tests/02_bionic_hello.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie tests/02_bionic_hello.c -o $(TEST_BIONIC_4K_BIN)

$(TEST_BIONIC_16K_BIN): tests/02_bionic_hello.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie -Wl,-z,max-page-size=16384 tests/02_bionic_hello.c -o $(TEST_BIONIC_16K_BIN)

$(TEST_BENCH_NATIVE): tests/03_native_bench.c entitlements.plist | $(BUILD_DIR)
	"$(HOST_CLANG)" $(HOST_CFLAGS) tests/03_native_bench.c -o $(TEST_BENCH_NATIVE)
	"$(LDID)" -Sentitlements.plist $(TEST_BENCH_NATIVE)

$(TEST_BENCH_ANDROID): tests/03_native_bench.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie tests/03_native_bench.c -o $(TEST_BENCH_ANDROID)

$(TEST_THREADS_BIN): tests/04_bionic_threads.cpp | $(BUILD_DIR)
	"$(NDK_CXX)" -std=c++17 -O2 -static-pie tests/04_bionic_threads.cpp -o $(TEST_THREADS_BIN)

$(TEST_VFS_BIN): tests/05_vfs_proc_test.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie tests/05_vfs_proc_test.c -o $(TEST_VFS_BIN)

$(TEST_NET_BIN): tests/06_net_epoll_test.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie tests/06_net_epoll_test.c -o $(TEST_NET_BIN)

$(TEST_CHILD_HELPER): tests/07_child_helper.c | $(BUILD_DIR)
	mkdir -p $(BUILD_DIR)/test_sysroot/bin
	"$(NDK_CLANG)" -O2 -static-pie tests/07_child_helper.c -o $(TEST_CHILD_HELPER)

$(TEST_FORK_SCM_BIN): tests/07_fork_exec_scm_test.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie tests/07_fork_exec_scm_test.c -o $(TEST_FORK_SCM_BIN)

$(TEST_BINDER_BIN): tests/08_binder_ipc_test.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie tests/08_binder_ipc_test.c -o $(TEST_BINDER_BIN)

$(TEST_SIG_ASHMEM_BIN): tests/09_signals_ashmem_props_test.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie tests/09_signals_ashmem_props_test.c -o $(TEST_SIG_ASHMEM_BIN)

$(TEST_ADBD_BIN): tests/10_mini_adbd_test.c | $(BUILD_DIR)
	"$(NDK_CLANG)" -O2 -static-pie tests/10_mini_adbd_test.c -o $(TEST_ADBD_BIN)

$(TEST_SCS_BIN): tests/11_android15_scs_bench.c | $(BUILD_DIR)
	"$(NDK_CLANG35)" -O2 -static-pie -fsanitize=shadow-call-stack -Wl,-z,max-page-size=16384 tests/11_android15_scs_bench.c -o $(TEST_SCS_BIN)

$(TEST_GUI_BIN): tests/12_android15_gui_demo.c | $(BUILD_DIR)
	"$(NDK_CLANG35)" -O2 -static-pie -fsanitize=shadow-call-stack -Wl,-z,max-page-size=16384 tests/12_android15_gui_demo.c -lm -o $(TEST_GUI_BIN)

check: all
	sh ./run.sh

clean:
	rm -rf build
