// 只运行无窗口的角色帧和资源读取；不启动桌宠、主应用或系统服务。
#import "LPAssets.h"
#import "LPCharacter.h"
#import "LPSettings.h"
#import <ImageIO/ImageIO.h>
#import <fcntl.h>
#import <math.h>
#import <sys/stat.h>
#import <unistd.h>

static unsigned checks;
static void Require(BOOL value, const char *message) {
    checks++;
    if (!value) { fprintf(stderr, "桌宠绘制基础回归失败：%s\n", message); exit(1); }
}
static void Save(NSString *path, NSData *data) {
    Require([data writeToFile:path atomically:NO], "只写入测试工作目录");
}
static NSData *Sheet(void) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, 32, 16, 8, 32 * 4, space, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    Require(context != NULL, "测试图像创建");
    CGContextSetRGBFillColor(context, 1, 0, 0, 1);
    CGContextFillRect(context, CGRectMake(0, 0, 32, 16));
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    NSMutableData *bytes = [NSMutableData new];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)bytes, CFSTR("public.png"), 1, NULL);
    Require(destination != NULL, "测试 PNG 容器创建");
    CGImageDestinationAddImage(destination, image, NULL);
    Require(CGImageDestinationFinalize(destination), "测试 PNG 编码");
    CFRelease(destination); CGImageRelease(image);
    return bytes;
}
static void Manifest(NSString *pack, NSDictionary *entry) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"states": @{@"idle": entry}} options:0 error:nil];
    Save([pack stringByAppendingPathComponent:@"manifest.json"], data);
    LPClearExternalAvatarCache();
}
static BOOL External(NSString *root, NSDictionary *entry) {
    NSString *pack = [root stringByAppendingPathComponent:@"test"];
    Manifest(pack, entry);
    BOOL linear = NO; double fps = 0;
    NSArray *frames = LPCharacterFramesForAvatar(@"test", LPMoodIdle, LPEdgeFree, root, &linear, &fps);
    Require(frames.count > 0, "外部角色无效时必须安全回退到内置角色");
    return CGImageGetWidth((__bridge CGImageRef)frames[0]) == 16;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        Require(argc == 3, "必须指定项目临时测试目录与工程文件");
        NSString *projectPath = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:argv[2] length:strlen(argv[2])];
        NSData *projectBytes = [NSData dataWithContentsOfFile:projectPath];
        NSError *projectError = nil;
        NSDictionary *project = [NSPropertyListSerialization propertyListWithData:projectBytes options:NSPropertyListImmutable format:NULL error:&projectError];
        Require([project isKindOfClass:NSDictionary.class] && !projectError, "Foundation 实际解析 OpenStep 工程");
        Require([project[@"objectVersion"] integerValue] == 77, "工程格式版本不变");
        NSDictionary *objects = project[@"objects"];
        NSString *header = @"Apelin/PetHUD/ApelinPetHUD-Bridging-Header.h";
        for (NSString *config in @[@"AA0000000000000000000061", @"AA0000000000000000000062"]) {
            Require([objects[config][@"buildSettings"][@"SWIFT_OBJC_BRIDGING_HEADER"] isEqualToString:header], "应用两种配置均包含 HUD 桥");
        }
        for (NSString *config in @[@"AA0000000000000000000071", @"AA0000000000000000000072"]) {
            Require(objects[config][@"buildSettings"][@"SWIFT_OBJC_BRIDGING_HEADER"] == nil, "daemon 不导入 UIKit 桥接头");
        }
        NSArray *excluded = objects[@"AA0000000000000000000018"][@"membershipExceptions"];
        Require([excluded containsObject:@"PetHUD/ApelinPetHUD-Bridging-Header.h"], "桥接头不是应用资源");
        Require([excluded containsObject:@"Plugins/Native/LICENSE"], "插件许可证由统一收集器打包");
        Require([excluded containsObject:@"PetHUD/LICENSE"], "许可由统一收集器打包");
        NSString *work = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:argv[1] length:strlen(argv[1])];
        NSString *root = [work stringByAppendingPathComponent:@"Pets"];
        NSString *pack = [root stringByAppendingPathComponent:@"test"];
        Require([[NSFileManager defaultManager] createDirectoryAtPath:pack withIntermediateDirectories:YES attributes:nil error:nil], "创建项目测试角色包");
        NSData *data = [@"safe" dataUsingEncoding:NSUTF8StringEncoding];
        Save([pack stringByAppendingPathComponent:@"probe.bin"], data);
        Require([LPReadPackAsset(root, @"test", @"probe.bin", 10) isEqualToData:data], "固定普通文件可读取");
        Require(LPReadPackAsset(root, @"test", @"probe.bin", 2) == nil, "过量文件读取拒绝");
        Require(LPReadPackAsset(root, @"test", @"probe.bin", 0) == nil, "零上限拒绝");
        for (NSString *invalid in @[@"", @".", @"..", @"../test", @"test/file", @"test\\file", @"x\ny"]) {
            Require(!LPIsSafeAssetComponent(invalid), "非法角色和文件组件拒绝");
            Require(LPReadPackAsset(root, invalid, @"probe.bin", 10) == nil, "非法组件不能读取");
        }
        unichar zeroCharacters[] = {'a', 0, 'b'};
        Require(!LPIsSafeAssetComponent([NSString stringWithCharacters:zeroCharacters length:3]), "内嵌 NUL 拒绝");
        NSString *alias = [pack stringByAppendingPathComponent:@"alias.bin"];
        Require(symlink("probe.bin", alias.fileSystemRepresentation) == 0, "创建测试文件链接");
        Require(LPReadPackAsset(root, @"test", @"alias.bin", 10) == nil, "不跟随资源链接");
        NSString *packLink = [root stringByAppendingPathComponent:@"linked"];
        Require(symlink("test", packLink.fileSystemRepresentation) == 0, "创建测试目录链接");
        Require(LPReadPackAsset(root, @"linked", @"probe.bin", 10) == nil, "不跟随角色包链接");
        NSString *rootLink = [work stringByAppendingPathComponent:@"LinkedPets"];
        Require(symlink("Pets", rootLink.fileSystemRepresentation) == 0, "创建测试根目录链接");
        Require(LPReadPackAsset(rootLink, @"test", @"probe.bin", 10) == nil, "不跟随角色根链接");
        NSString *fifo = [pack stringByAppendingPathComponent:@"pipe"];
        Require(mkfifo(fifo.fileSystemRepresentation, 0600) == 0, "创建测试特殊文件");
        Require(LPReadPackAsset(root, @"test", @"pipe", 10) == nil, "特殊文件不阻塞或读取");
        Require(LPReadPackAsset(root, @"test", @"missing", 10) == nil, "缺失资源安全拒绝");

        NSArray *ids = @[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"];
        for (NSString *name in ids) {
            for (NSInteger mood = 0; mood < LPMoodCount; mood++) {
                for (NSInteger edge = LPEdgeFree; edge <= LPEdgeRight; edge++) {
                    BOOL linear = YES; double fps = 100;
                    NSArray *frames = LPCharacterFramesForAvatar(name, mood, edge, root, &linear, &fps);
                    Require(frames.count > 0 && frames.count <= 120, "四个内置角色的状态和靠边帧存在");
                    CGImageRef image = (__bridge CGImageRef)frames[0];
                    Require(CGImageGetWidth(image) == 32 && CGImageGetHeight(image) == 32 && !linear && fps == 0, "内置角色不能被外部包覆盖");
                }
            }
        }
        Save([pack stringByAppendingPathComponent:@"sheet.png"], Sheet());
        NSDictionary *good = @{@"sheet": @"sheet.png", @"frameWidth": @16, @"frameHeight": @16, @"frames": @2, @"fps": @9};
        Require(External(root, good), "有效外部角色可从固定字节解码并切片");
        for (NSDictionary *changes in @[@{@"frames": @121}, @{@"frames": @3}, @{@"frames": @(-1)},
             @{@"frameWidth": @0}, @{@"frameHeight": @513}, @{@"frameWidth": @16.5},
             @{@"frameWidth": @YES}, @{@"frameWidth": @"16"}, @{@"fps": @1000},
             @{@"fps": @0}, @{@"fps": @YES}, @{@"sheet": @"../sheet.png"}, @{@"sheet": @"alias.bin"}]) {
            NSMutableDictionary *entry = good.mutableCopy;
            [entry addEntriesFromDictionary:changes];
            Require(!External(root, entry), "畸形参数或越界资源只回退不接受");
        }
        Save([pack stringByAppendingPathComponent:@"manifest.json"], [NSMutableData dataWithLength:64 * 1024 + 1]);
        Require(LPReadPackAsset(root, @"test", @"manifest.json", 64 * 1024) == nil, "清单 64 KiB 硬上限");
        LPSettings clean = LPSanitizeSettings((LPSettings){.size=NAN,.x=INFINITY,.y=-10,.fps=100,.action=100,.edge=100,.bubbleMode=100});
        Require(clean.size == 80 && clean.x == 0.82 && clean.y == 0 && clean.fps == 16 && clean.action == LPMoodCount - 1 && clean.edge == 2 && clean.bubbleMode == 3, "设置有限值和区间清理");
        printf("桌宠无窗口绘制与资源读取：%u 项断言通过；未启动真实 HUD。\n", checks);
    }
    return 0;
}
