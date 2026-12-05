#pragma once
#import <Foundation/Foundation.h>
#include <sys/types.h>
NS_ASSUME_NONNULL_BEGIN
// 只拉起本应用当前可信可执行文件的 HUD 子角色，没有任意路径或 argv 接口。
FOUNDATION_EXPORT pid_t LPPetStartChild(BOOL interactive, NSString *instance, NSString *mobileHome);
// 仅监督器持有的实际子 PID 可调用；1=已回收，0=仍存活，-1=无法确认。
FOUNDATION_EXPORT int LPPetReapChild(pid_t pid);
NS_ASSUME_NONNULL_END
