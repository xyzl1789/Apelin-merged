#pragma once
#import "../../Apelin/Plugins/Management/APPluginManagement.h"

// 只对管理测试对象替换“提交后取快照”的边界；真实存储校验仍调用生产接口。
@interface APPluginStore (ManagementFixture)
- (APPluginRecord *)ap_fixtureSnapshotForIdentifier:(NSString *)identifier error:(NSError **)error;
@end
#define snapshotForIdentifier ap_fixtureSnapshotForIdentifier
