#import <Foundation/Foundation.h>

// Foundation实际解析工程与最小签名输入；不启动主应用或任何插件。
static unsigned checks;
static void Require(BOOL value, const char *message) {
    checks++;
    if (!value) { fprintf(stderr, "插件工程回归失败：%s\n", message); exit(1); }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        Require(argc == 2, "只接收工程文件路径");
        NSString *path = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:argv[1] length:strlen(argv[1])];
        NSData *bytes = [NSData dataWithContentsOfFile:path];
        NSError *error = nil;
        NSDictionary *project = bytes ? [NSPropertyListSerialization propertyListWithData:bytes options:NSPropertyListImmutable format:NULL error:&error] : nil;
        Require([project isKindOfClass:NSDictionary.class] && !error, "工程必须由Foundation成功解析");
        Require([project[@"objectVersion"] integerValue] == 77, "工程格式版本保持不变");
        NSDictionary *objects = project[@"objects"];
        NSDictionary *app = objects[@"AA0000000000000000000030"];
        NSDictionary *host = objects[@"B30000000000000000000010"];
        Require([host[@"isa"] isEqual:@"PBXNativeTarget"] && [host[@"productType"] isEqual:@"com.apple.product-type.tool"], "旧宿主必须是独立工具目标");
        Require(host[@"fileSystemSynchronizedGroups"] == nil, "旧宿主只编译明确列出的源码");
        Require([app[@"dependencies"] containsObject:@"B30000000000000000000014"], "主应用必须依赖旧宿主编译");
        Require([objects[@"B30000000000000000000014"][@"target"] isEqual:@"B30000000000000000000010"], "依赖引用必须指向真实旧目标");
        Require([objects[@"B30000000000000000000001"][@"remoteGlobalIDString"] isEqual:@"B30000000000000000000010"], "依赖代理不能指错目标");
        Require([app[@"buildPhases"] containsObject:@"B30000000000000000000011"], "主应用必须复制独立宿主");
        NSDictionary *copy = objects[@"B30000000000000000000011"];
        Require([copy[@"dstPath"] isEqual:@""] && [copy[@"dstSubfolderSpec"] integerValue] == 1, "独立宿主复制到应用可执行目录");
        Require([copy[@"files"] isEqual:@[@"B20000000000000000000009"]], "复制阶段只能保留一个旧宿主");
        Require([objects[@"B20000000000000000000009"][@"fileRef"] isEqual:host[@"productReference"]], "被复制的产物必须属于旧宿主目标");
        Require([objects[host[@"productReference"]][@"path"] isEqual:@"ApelinPluginHost"], "旧监督器的固定程序名保持不变");
        Require([objects[project[@"rootObject"]][@"targets"] containsObject:@"B30000000000000000000010"], "目标必须登记到工程");
        NSMutableSet *sources = [NSMutableSet new];
        NSArray *files = objects[@"B30000000000000000000012"][@"files"];
        Require(files.count == 8, "封闭目标必须恰好八个源码");
        for (NSString *identifier in files) {
            NSString *source = objects[objects[identifier][@"fileRef"]][@"path"];
            Require([source isKindOfClass:NSString.class], "每个源码引用都可解析");
            if (source) [sources addObject:source];
        }
        NSSet *expected = [NSSet setWithArray:@[
            @"PluginHost/APPluginHostToolMain.m", @"Apelin/Plugins/Host/APPluginChannel.m",
            @"Apelin/Plugins/Host/APPluginHostMain.m", @"Apelin/Plugins/Host/APPluginIsolation.m",
            @"Apelin/Plugins/Runtime/APPluginRuntime.m", @"Apelin/Plugins/Runtime/APPluginValidation.m",
            @"Apelin/Plugins/Storage/APPluginArchive.m", @"Shared/ProcessIdentity/ProcessIdentity.c",
        ]];
        Require([sources isEqualToSet:expected], "旧宿主不混入新宿主、磁盘授权存储或界面代码");
        NSDictionary *configList = objects[host[@"buildConfigurationList"]];
        Require([configList[@"buildConfigurations"] isEqual:@[@"B30000000000000000000021", @"B30000000000000000000022"]], "旧宿主保留Debug与Release");
        for (NSString *identifier in configList[@"buildConfigurations"]) {
            NSDictionary *settings = objects[identifier][@"buildSettings"];
            Require([settings[@"CLANG_ENABLE_OBJC_ARC"] isEqual:@"YES"] && [settings[@"CLANG_ENABLE_MODULES"] isEqual:@"YES"], "旧宿主保留ARC和模块导入");
            Require([settings[@"CODE_SIGN_ENTITLEMENTS"] isEqual:@"Packaging/ApelinPluginHost.entitlements"], "独立宿主不借用主应用签名");
            Require([settings[@"OTHER_LDFLAGS"] containsObject:@"JavaScriptCore"], "仅旧独立宿主加载自己的JS运行时");
        }
        NSString *root = path.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        NSDictionary *permissions = [NSDictionary dictionaryWithContentsOfFile:[root stringByAppendingPathComponent:@"Packaging/ApelinPluginHost.entitlements"]];
        Require([permissions isEqual:@{@"platform-application": @YES}], "旧宿主权限文件严格只有平台标记");
        NSArray *excluded = objects[@"AA0000000000000000000018"][@"membershipExceptions"];
        Require([app[@"fileSystemSynchronizedGroups"] containsObject:@"AA0000000000000000000012"], "主应用保留Apelin目录同步源组");
        Require([objects[@"AA0000000000000000000012"][@"path"] isEqual:@"Apelin"], "同步源组绑定实际源码根");
        for (NSString *helper in @[
            @"Plugins/Runtime/PluginExecutorConnection.swift", @"Plugins/Runtime/PluginRPCFraming.swift",
            @"Interface/Plugins/APPluginTableFooter.m",
            @"Interface/Plugins/PluginUISlotManager.swift", @"Interface/Plugins/PluginGlobalUIEngine.swift",
            @"Interface/Plugins/PluginWebPanelController.swift", @"Interface/Plugins/PluginChatUIForwarding.swift",
            @"Interface/Plugins/LurosPluginUISlotManager.swift", @"Interface/Plugins/LurosPluginGlobalUIEngine.swift",
            @"Interface/Plugins/LurosPluginWebPanelController.swift", @"Interface/Settings/Plugins/PluginsController.swift",
            @"Interface/Settings/Plugins/PluginConfigurationController.swift", @"Interface/Settings/Plugins/PluginConfigurationEditor.swift",
            @"Interface/Settings/Plugins/PluginCreatorController.swift", @"Interface/Settings/Plugins/PluginDetailController.swift",
            @"Interface/Settings/Plugins/PluginLogsController.swift", @"Interface/Settings/Plugins/PluginManagementPresentation.swift",
            @"Interface/Settings/Plugins/PluginManagerController.swift", @"Interface/Settings/Plugins/PluginNativePermissionController.swift",
            @"Interface/Settings/Plugins/PluginReviewController.swift", @"Interface/Settings/Plugins/PluginReviewedTextController.swift",
            @"Interface/Settings/Plugins/PluginSourcesController.swift", @"Interface/Settings/Plugins/PluginStoreController.swift",
        ]) {
            Require(![excluded containsObject:helper], "生产连接助手不能被排除出编译");
            Require([[NSFileManager defaultManager] fileExistsAtPath:[[root stringByAppendingPathComponent:@"Apelin"] stringByAppendingPathComponent:helper]], "助手源码必须实际存在");
        }
        for (NSString *header in @[@"Application/Apelin-Bridging-Header.h", @"Plugins/Native/PluginNativeExceptionGuard.h", @"Plugins/Host/APPluginHost.h", @"Interface/Plugins/APPluginTableFooter.h"]) {
            Require([excluded containsObject:header], "桥接头和插件原生头不能复制为资源");
        }
        for (NSString *identifier in @[@"AA0000000000000000000061", @"AA0000000000000000000062"]) {
            Require([objects[identifier][@"buildSettings"][@"SWIFT_OBJC_BRIDGING_HEADER"] isEqual:@"Apelin/Application/Apelin-Bridging-Header.h"], "两配置必须包含新旧插件声明的应用桥");
        }
        printf("插件工程实际解析：%u项断言通过；不是Xcode编译或最终包签名验收。\n", checks);
    }
    return 0;
}
