// 仅诊断当前测试子进程；不加载用户插件，不修改安装应用或系统服务。
// 故意使用生产宿主的最小签名，不能改用带 no-sandbox 的通用测试签名。
#import <Foundation/Foundation.h>
#import <JavaScriptCore/JavaScriptCore.h>
#import "../../Shared/ProcessIdentity/ProcessIdentity.h"
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/resource.h>
#include <unistd.h>

static void Snapshot(const char *stage, pid_t pid) {
    APProcessSnapshot value;
    errno = 0;
    bool ok = APProcessSnapshotRead(pid, &value);
    printf("身份阶段=%s 成功=%d errno=%d\n", stage, ok, errno);
}
static bool Limit(int resource, rlim_t maximum) {
    struct rlimit before, after;
    errno = 0;
    if (getrlimit(resource, &before)) { printf("资源读取=%d errno=%d\n", resource, errno); return false; }
    struct rlimit next = {MIN(before.rlim_cur, maximum), MIN(before.rlim_max, maximum)};
    if (resource == RLIMIT_CPU) next = (struct rlimit){MIN(before.rlim_max, maximum), before.rlim_max};
    int result = setrlimit(resource, &next);
    int readback = getrlimit(resource, &after);
    printf("资源=%d 设置=%d 回读=%d errno=%d\n", resource, result, readback, errno);
    return !result && !readback;
}
int main(int argc, const char *argv[]) {
    if (argc > 2 || (argc == 2 && strcmp(argv[1], "--named"))) return 64;
    setvbuf(stdout, NULL, _IONBF, 0);
    @autoreleasepool {
        printf("最小权限启动成功 uid=%d\n", getuid());
        APProcessSnapshot own;
        if (!APProcessSnapshotRead(getpid(), &own)) { printf("自身身份失败 errno=%d\n", errno); return 70; }
        Snapshot("隔离前自身", getpid()); Snapshot("隔离前父进程", getppid());
        void *library = dlopen("/usr/lib/libsandbox.1.dylib", RTLD_NOW | RTLD_LOCAL);
        if (!library) { printf("沙箱动态库不可用\n"); return 69; }
        int (*initialize)(const char *, uint64_t, char **) = dlsym(library, "sandbox_init");
        int (*check)(pid_t, const char *, int, ...) = dlsym(library, "sandbox_check");
        void (*releaseError)(char *) = dlsym(library, "sandbox_free_error");
        if (!initialize || !check || !releaseError) { printf("沙箱符号不可用\n"); return 69; }
        if (!Limit(RLIMIT_CORE, 0) || !Limit(RLIMIT_FSIZE, 0) || !Limit(RLIMIT_NOFILE, 64) || !Limit(RLIMIT_CPU, 8)) return 71;
        const char *profile = "(version 1)(deny default)"
            "(allow file-read* (subpath \"/System/Library\") (subpath \"/usr/lib\") (literal \"/dev/urandom\"))"
            "(allow file-read-metadata)(allow sysctl-read)(allow process-info*)(allow signal (target self))";
        const char *symbols[] = {"sandbox_compile_named", "sandbox_compile_string", "sandbox_apply", "kSBXProfilePureComputation"};
        for (unsigned i = 0; i < sizeof(symbols) / sizeof(symbols[0]); i++) printf("系统符号=%s 存在=%d\n", symbols[i], dlsym(library, symbols[i]) != NULL);
        const char *named = dlsym(library, "kSBXProfilePureComputation");
        if (argc == 2 && !named) return 69;
        if (argc == 1) {
            void *(*compile)(const char *, void *, char **) = dlsym(library, "sandbox_compile_string");
            void (*freeProfile)(void *) = dlsym(library, "sandbox_free_profile");
            char *compileError = NULL;
            void *compiled = compile && freeProfile ? compile(profile, NULL, &compileError) : NULL;
            printf("直接编译SPI结果=%d 诊断=%s\n", compiled != NULL, compileError ?: "无");
            if (compileError) releaseError(compileError);
            if (compiled) freeProfile(compiled);
        }
        char *failure = NULL;
        printf("即将申请当前子进程沙箱 模式=%s\n", argc == 2 ? "系统纯计算" : "生产文本");
        int result = initialize(argc == 2 ? named : profile, argc == 2 ? 1 : 0, &failure);
        printf("沙箱申请结果=%d errno=%d 诊断=%s\n", result, errno, failure ?: "无");
        if (failure) releaseError(failure);
        if (result) return 69;
        errno = 0; int fd = open(own.executable, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
        printf("隔离后自身文件读取=%d errno=%d\n", fd >= 0, errno); if (fd >= 0) close(fd);
        printf("隔离后自身文件查询=%d\n", check(getpid(), "file-read-data", 0x10001, own.executable));
        Snapshot("隔离后自身", getpid()); Snapshot("隔离后父进程", getppid());
        printf("即将创建空白JSC并计算常量\n");
        JSGlobalContextRef context = JSGlobalContextCreate(NULL);
        if (!context) return 70;
        JSStringRef script = JSStringCreateWithUTF8CString("1+1"); JSValueRef exception = NULL;
        JSValueRef value = JSEvaluateScript(context, script, NULL, NULL, 0, &exception);
        printf("JSC常量成功=%d\n", value && !exception && JSValueToNumber(context, value, NULL) == 2);
        JSStringRelease(script); JSGlobalContextRelease(context);
        return 0;
    }
}
