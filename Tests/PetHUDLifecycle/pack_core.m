// 仅访问项目临时夹具，不打开真实角色目录、偏好、窗口或系统服务。
#import "LPPetPackInternal.h"
#import <ImageIO/ImageIO.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>

static unsigned checks;
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "角色包核心回归失败：%s\n", message.UTF8String); exit(1); }
}
static void Save(NSString *path, NSData *bytes) {
    Require([bytes writeToFile:path atomically:NO], @"测试夹具写入");
}
static NSURL *URL(NSString *path) { return [NSURL fileURLWithPath:path]; }
static void Rejected(NSString *path, NSString *message) {
    NSError *error = nil;
    Require(LPPreparePetPackAtURL(URL(path), &error) == nil, message);
    Require([error.domain isEqualToString:LPPetPackErrorDomain] && error.localizedDescription.length > 0, @"失败必须保留中文原因");
}
static void CheckFixtureZIPs(NSString *fixtures) {
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:fixtures error:nil];
    Require(names.count >= 100, @"独立负向夹具数量");
    for (NSString *name in [names sortedArrayUsingSelector:@selector(compare:)]) {
        if (![name.pathExtension isEqualToString:@"zip"]) continue;
        @autoreleasepool {
            NSString *path = [fixtures stringByAppendingPathComponent:name];
            if (getenv("APELIN_PET_FIXTURE_TRACE")) fprintf(stderr, "测试夹具：%s\n", name.UTF8String);
            NSError *error = nil;
            LPPreparedPetPack *pack = LPPreparePetPackAtURL(URL(path), &error);
            if ([name hasPrefix:@"good-"]) {
                Require(pack != nil && error == nil, [@"有效夹具必须通过：" stringByAppendingString:name]);
                Require([pack.identifier isEqualToString:@"xyzl.test"] && pack.files.count == 2, @"来源目录名不改变清单标识");
            } else {
                Require(pack == nil && error != nil, [@"恶意夹具必须拒绝：" stringByAppendingString:name]);
            }
        }
    }
}
static NSData *JPEG(NSData *png) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)png, NULL);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    if (source) CFRelease(source);
    Require(image != NULL, @"测试 JPEG 的原图");
    NSMutableData *result = [NSMutableData new];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)result, CFSTR("public.jpeg"), 1, NULL);
    Require(destination != NULL, @"测试 JPEG 编码器");
    CGImageDestinationAddImage(destination, image, NULL);
    Require(CGImageDestinationFinalize(destination), @"测试 JPEG 编码");
    CGImageRelease(image); CFRelease(destination);
    return result.copy;
}
static void CheckDirectory(NSString *work, LPPreparedPetPack *original) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *directory = [work stringByAppendingPathComponent:@"source"];
    Require([fm createDirectoryAtPath:directory withIntermediateDirectories:NO attributes:nil error:nil], @"测试源目录");
    NSString *manifest = [directory stringByAppendingPathComponent:@"manifest.json"];
    NSString *sheet = [directory stringByAppendingPathComponent:@"sheet.png"];
    Save(manifest, original.files[@"manifest.json"]); Save(sheet, original.files[@"sheet.png"]);
    NSArray *before = [[fm contentsOfDirectoryAtPath:work error:nil] sortedArrayUsingSelector:@selector(compare:)];
    NSError *error = [NSError errorWithDomain:@"test" code:1 userInfo:nil];
    LPPreparedPetPack *prepared = LPPreparePetPackAtURL(URL(directory), &error);
    Require(prepared != nil && error == nil, @"单层目录通过且清空旧错误");
    Require([prepared.files isEqualToDictionary:original.files] && prepared.totalBytes == original.totalBytes, @"目录和独立 ZIP 固定字节相同");
    NSData *export = LPCopyPetPackZIP(prepared, &error);
    Require(export != nil && error == nil, @"只在内存导出 ZIP");
    Require([before isEqualToArray:[[fm contentsOfDirectoryAtPath:work error:nil] sortedArrayUsingSelector:@selector(compare:)]], @"准备和导出不产生任何磁盘条目");
    Save(sheet, [@"replaced" dataUsingEncoding:NSUTF8StringEncoding]);
    Save(manifest, [@"{}" dataUsingEncoding:NSUTF8StringEncoding]);
    Require([LPCopyPetPackZIP(prepared, &error) isEqualToData:export], @"源文件替换后仍导出同一次已验证字节");
    Require([LPPreparePetPackZIPData(export, &error).files isEqualToDictionary:original.files], @"导出回读保持源清单与图像原字节");
    Save([work stringByAppendingPathComponent:@"export.zip"], export);
    Save(manifest, original.files[@"manifest.json"]); Save(sheet, original.files[@"sheet.png"]);

    NSString *alias = [work stringByAppendingPathComponent:@"source-alias"];
    Require(symlink("source", alias.fileSystemRepresentation) == 0, @"测试源目录链接");
    Rejected(alias, @"不跟随源目录链接");
    NSString *fileAlias = [work stringByAppendingPathComponent:@"zip-alias"];
    Require(symlink("export.zip", fileAlias.fileSystemRepresentation) == 0, @"测试源归档链接");
    Rejected(fileAlias, @"不跟随源归档链接");
    NSString *extra = [directory stringByAppendingPathComponent:@"extra.txt"];
    Save(extra, [@"x" dataUsingEncoding:NSUTF8StringEncoding]);
    Rejected(directory, @"不接受清单未引用的普通文件");
    Require(unlink(extra.fileSystemRepresentation) == 0, @"回收测试额外文件");
    Require(unlink(sheet.fileSystemRepresentation) == 0 && symlink("../export.zip", sheet.fileSystemRepresentation) == 0, @"测试资源符号链接");
    Rejected(directory, @"不跟随资源符号链接");
    Require(unlink(sheet.fileSystemRepresentation) == 0 && link([work stringByAppendingPathComponent:@"export.zip"].fileSystemRepresentation, sheet.fileSystemRepresentation) == 0, @"测试资源硬链接");
    Rejected(directory, @"不接受多硬链接源文件");
    Require(unlink(sheet.fileSystemRepresentation) == 0 && mkfifo(sheet.fileSystemRepresentation, 0600) == 0, @"测试资源 FIFO");
    Rejected(directory, @"FIFO 不阻塞读取");
    Require(unlink(sheet.fileSystemRepresentation) == 0 && mkdir(sheet.fileSystemRepresentation, 0700) == 0, @"测试嵌套资源目录");
    Rejected(directory, @"不递归读取资源目录");
    Require(rmdir(sheet.fileSystemRepresentation) == 0, @"回收测试嵌套空目录");
    Save(sheet, original.files[@"sheet.png"]);
    NSMutableData *largeManifest = [NSMutableData dataWithLength:LPPackManifestLimit + 1];
    Save(manifest, largeManifest); Rejected(directory, @"目录清单 64 KiB 硬上限");
    Save(manifest, original.files[@"manifest.json"]);
    NSData *largeImage = [NSMutableData dataWithLength:LPPackImageLimit + 1];
    Save(sheet, largeImage); Rejected(directory, @"目录单图 8 MiB 硬上限");
    Save(sheet, original.files[@"sheet.png"]);
    NSString *caseAlias = [directory stringByAppendingPathComponent:@"SHEET.PNG"];
    // 在大小写不敏感文件系统中该路径就是原文件；另用 ZIP 夹具覆盖重名拒绝。
    struct stat first, second;
    BOOL same = stat(sheet.fileSystemRepresentation, &first) == 0 && stat(caseAlias.fileSystemRepresentation, &second) == 0 && first.st_ino == second.st_ino;
    if (!same) {
        Save(caseAlias, original.files[@"sheet.png"]); Rejected(directory, @"大小写别名文件拒绝");
        Require(unlink(caseAlias.fileSystemRepresentation) == 0, @"回收测试别名");
    }
    NSString *hidden = [directory stringByAppendingPathComponent:@".hidden"];
    Save(hidden, [@"x" dataUsingEncoding:NSUTF8StringEncoding]); Rejected(directory, @"隐藏额外文件拒绝");
    Require(unlink(hidden.fileSystemRepresentation) == 0, @"回收隐藏测试文件");

    NSMutableDictionary *json = [NSJSONSerialization JSONObjectWithData:original.files[@"manifest.json"] options:NSJSONReadingMutableContainers error:nil];
    json[@"states"][@"idle"][@"sheet"] = @"sheet.jpg";
    NSData *jpegManifest = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
    NSString *jpegPath = [directory stringByAppendingPathComponent:@"sheet.jpg"];
    Require(unlink(sheet.fileSystemRepresentation) == 0, @"切换测试 JPEG");
    Save(manifest, jpegManifest); Save(jpegPath, JPEG(original.files[@"sheet.png"]));
    Require(LPPreparePetPackAtURL(URL(directory), &error) != nil && error == nil, @"JPEG 单帧图可解码并验证");
    Save(jpegPath, original.files[@"sheet.png"]); Rejected(directory, @"图像类型必须匹配扩展名");
}
static void CheckByteMutations(LPPreparedPetPack *original) {
    NSError *error = nil;
    NSData *zip = LPCopyPetPackZIP(original, &error);
    for (NSUInteger offset = 0; offset < zip.length; offset++) {
        @autoreleasepool {
            NSMutableData *input = zip.mutableCopy;
            ((uint8_t *)input.mutableBytes)[offset] ^= 0x80;
            LPPreparedPetPack *result = LPPreparePetPackZIPData(input, &error);
            Require(result ? (error == nil && [result.files isEqualToDictionary:original.files]) : error != nil,
                    @"逐字节高位扰动只能拒绝或保留原内容，错误对象在返回后仍有效");
        }
    }
}
static void CheckMutableInput(LPPreparedPetPack *original) {
    NSError *error = nil;
    NSMutableData *input = [LPCopyPetPackZIP(original, &error) mutableCopy];
    LPPreparedPetPack *pack = LPPreparePetPackZIPData(input, &error);
    Require(pack != nil && error == nil, @"内存 ZIP 入口通过");
    memset(input.mutableBytes, 0, input.length);
    Require([pack.files isEqualToDictionary:original.files], @"可变 ZIP 输入后续覆盖不能改变已准备内容");
    Require(LPPreparePetPackZIPData(input, &error) == nil && error != nil, @"被覆盖输入重新准备必须失败");
    NSMutableData *oversize = [NSMutableData dataWithLength:LPPackZIPLimit + 1];
    Require(LPPreparePetPackZIPData(oversize, &error) == nil && error.code == LPPetPackLimitExceeded, @"归档输入上限在复制前检查");
    for (NSUInteger length = 0; length < 22; length++) {
        Require(LPPreparePetPackZIPData([NSMutableData dataWithLength:length], &error) == nil && error != nil, @"短 ZIP 输入失败关闭");
    }
    Require(LPPreparePetPackAtURL([NSURL URLWithString:@"https://example.invalid/pet.zip"], &error) == nil && error != nil, @"核心不联网或把远程 URL 当文件");
}
int main(int argc, char **argv) {
    @autoreleasepool {
        Require(argc == 3, @"必须指定项目临时工作目录和独立夹具目录");
        NSString *work = [NSString stringWithUTF8String:argv[1]], *fixtures = [NSString stringWithUTF8String:argv[2]];
        CheckFixtureZIPs(fixtures);
        NSError *error = nil;
        LPPreparedPetPack *original = LPPreparePetPackAtURL(URL([fixtures stringByAppendingPathComponent:@"good-store.zip"]), &error);
        Require(original != nil && error == nil, @"独立标准 ZIP 基准");
        CheckDirectory(work, original); CheckMutableInput(original); CheckByteMutations(original);
        printf("角色包固定字节与内存 ZIP 核心：%u 项断言通过；未安装角色包或启动 HUD。\n", checks);
    }
    return 0;
}
