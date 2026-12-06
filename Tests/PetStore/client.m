// 仅测试项目内的生产代码和内存夹具；不访问网络、真实角色、偏好、窗口或服务。
#import "../../Apelin/Service/PetStoreClient.m"
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

static unsigned checks;
static NSDictionary<NSString *, NSData *> *fixtures;
static NSMutableArray<NSString *> *requests;
static void Require(BOOL value, NSString *message) {
    ++checks;
    if (!value) { fprintf(stderr, "宠物商店回归失败：%s\n", message.UTF8String); exit(1); }
}
static NSData *JSON(id value) { return [NSJSONSerialization dataWithJSONObject:value options:0 error:nil]; }
static NSData *StringBytes(NSString *text) { return [text dataUsingEncoding:NSUTF8StringEncoding]; }
static NSData *PNG(void) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, 32, 16, 8, 128, space, kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space); Require(context != NULL, @"图像夹具");
    CGImageRef image = CGBitmapContextCreateImage(context); CGContextRelease(context);
    NSMutableData *bytes = [NSMutableData new];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)bytes, CFSTR("public.png"), 1, NULL);
    Require(destination != NULL, @"PNG 编码器");
    CGImageDestinationAddImage(destination, image, NULL); Require(CGImageDestinationFinalize(destination), @"PNG 编码");
    CGImageRelease(image); CFRelease(destination); return bytes.copy;
}
static NSDictionary *Entry(NSString *identifier) {
    return @{@"id": identifier, @"name": @"测试宠物", @"localizedNames": @{@"zh-Hans": @"中文宠物"}, @"version": @"1.2", @"manifestPath": [NSString stringWithFormat:@"pets/%@/manifest.json", identifier]};
}
static NSDictionary *Manifest(NSString *identifier) {
    return @{@"id": identifier, @"name": @"测试宠物", @"version": @"1.2", @"frameWidth": @16, @"frameHeight": @16, @"states": @{@"idle": @{@"sheet": @"idle.png", @"frames": @2}, @"happy": @{@"sheet": @"idle.png", @"frames": @2}}};
}
static NSData *FixtureRead(PetStoreClient *client, SEL selector, NSString *path, NSUInteger maximum, NSTimeInterval deadline, NSError **error) {
    (void)selector;
    Require(StoreURL(path) != nil, @"每个下载路径均来自固定官方源");
    Require(deadline > NSProcessInfo.processInfo.systemUptime && maximum <= 8 * 1024 * 1024, @"下载有明确时间和单文件预算");
    [requests addObject:path];
    NSData *bytes = fixtures[path];
    if ([client isCancelled] || !bytes || bytes.length > maximum) {
        if (error) *error = StoreError(@"夹具缺失、取消或超限");
        return nil;
    }
    return bytes;
}
static NSArray<PetStoreEntry *> *Catalog(NSData *bytes, BOOL valid) {
    fixtures = @{@"index.json": bytes}; requests = [NSMutableArray new];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSArray *items; __block NSError *failure;
    PetStoreClient *client = [PetStoreClient new];
    [client fetchCatalogWithCompletion:^(NSArray *entries, NSError *error) { items = entries; failure = error; dispatch_semaphore_signal(done); }];
    Require(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, @"目录完成回调有界");
    Require(valid ? items != nil && failure == nil : items == nil && failure != nil, valid ? @"合法目录可读" : @"危险目录明确拒绝");
    Require(requests.count == 1 && [requests[0] isEqualToString:@"index.json"], @"目录只请求官方索引");
    __block BOOL reused = NO;
    [client fetchCatalogWithCompletion:^(NSArray *entries, NSError *error) { reused = entries == nil && error != nil; }];
    Require(reused, @"一次性目录请求不可重用");
    return items;
}
static PetStoreDownload *Prepare(PetStoreEntry *entry, NSDictionary *sources, BOOL valid) {
    fixtures = sources; requests = [NSMutableArray new];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block PetStoreDownload *download; __block NSError *failure;
    PetStoreClient *client = [PetStoreClient new];
    [client prepareEntry:entry completion:^(PetStoreDownload *result, NSError *error) { download = result; failure = error; dispatch_semaphore_signal(done); }];
    Require(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0, @"下载完成回调有界");
    Require(valid ? download != nil && failure == nil : download == nil && failure != nil, valid ? @"合法包通过生产审核" : @"危险包审核拒绝");
    return download;
}
static void TransferChecks(void) {
    // 真实但从不 resume 的任务只承担 delegate 参数；不会发起网络请求。
    NSURLSession *session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    NSURLSessionDataTask *task = [session dataTaskWithURL:StoreURL(@"index.json")];
    PetStoreTransfer *transfer = [PetStoreTransfer new]; transfer.maximum = 10; transfer.buffer = [NSMutableData new];
    NSArray *urls = @[PetStoreBase, @"http://raw.githubusercontent.com/1103945342/LurosPets/main/index.json", @"https://evil.invalid/index.json"];
    for (NSUInteger i = 0; i < urls.count; ++i) {
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:urls[i]] statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Length": @"9"}];
        __block NSURLSessionResponseDisposition result = NSURLSessionResponseCancel;
        [transfer URLSession:session dataTask:task didReceiveResponse:response completionHandler:^(NSURLSessionResponseDisposition value) { result = value; }];
        Require(i == 0 ? result == NSURLSessionResponseAllow : result == NSURLSessionResponseCancel, @"响应URL再次验证HTTPS和固定源");
    }
    for (NSNumber *status in @[@206, @302, @404, @500]) {
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:PetStoreBase] statusCode:status.integerValue HTTPVersion:@"HTTP/1.1" headerFields:@{}];
        [transfer URLSession:session dataTask:task didReceiveResponse:response completionHandler:^(NSURLSessionResponseDisposition value) { Require(value == NSURLSessionResponseCancel, @"拒绝分片/重定向/错误响应"); }];
    }
    NSHTTPURLResponse *large = [[NSHTTPURLResponse alloc] initWithURL:[NSURL URLWithString:PetStoreBase] statusCode:200 HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Length": @"11"}];
    [transfer URLSession:session dataTask:task didReceiveResponse:large completionHandler:^(NSURLSessionResponseDisposition value) { Require(value == NSURLSessionResponseCancel, @"接收头先拒绝大响应"); }];
    transfer.accepted = YES; transfer.failure = nil;
    [transfer URLSession:session dataTask:task didReceiveData:[NSMutableData dataWithLength:10]];
    Require(transfer.buffer.length == 10 && transfer.failure == nil, @"恰好预算可以接收");
    [transfer URLSession:session dataTask:task didReceiveData:[NSMutableData dataWithLength:1]];
    Require(transfer.buffer.length == 10 && transfer.failure != nil && !transfer.accepted, @"流式溢出在追加前拒绝");
    __block BOOL rejected = NO;
    [transfer URLSession:session task:task willPerformHTTPRedirection:large newRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:PetStoreBase]] completionHandler:^(NSURLRequest *request) { rejected = request == nil; }];
    Require(rejected, @"即使同源重定向也不跟随");
    transfer.done = dispatch_semaphore_create(0); transfer.failure = nil; transfer.accepted = YES; transfer.buffer = [NSMutableData new];
    [transfer URLSession:session task:task didCompleteWithError:nil];
    Require(transfer.failure != nil && dispatch_semaphore_wait(transfer.done, DISPATCH_TIME_NOW) == 0, @"空响应不是有效包且完成只唤醒本请求");
    [session invalidateAndCancel];
}
int main(void) { @autoreleasepool {
    alarm(30);
    for (NSString *path in @[@"index.json", @"pets/builtin.cat/manifest.json", @"pets/community.test/idle.png"]) Require(StoreURL(path) != nil, @"合法相对路径");
    for (id path in @[@"", @"../index.json", @"pets/../x", @"https://evil.invalid/x", @"//evil/x", @"/index.json", @"pets//idle.png", @"a%2fb", @"a?token=b", @"a#x", @"a\\b", @".hidden", @42, NSNull.null]) Require(StoreURL(path) == nil, @"危险路径拒绝");
    for (NSString *value in @[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"]) Require(Builtin(value), @"只有四个明确内置ID");
    Require(!Builtin(@"builtin.custom") && !Builtin(@"BUILTIN.cat"), @"不依远程自述扩张内置ID");
    NSError *failure = nil;
    for (NSString *text in @[@"{\"id\":1,\"id\":2}", @"{\"id\":1,\"i\\u0064\":2}", @"{\"x\":true,}", @"[]", @"{} trailing", @"{\"x\":\"unterminated}"]) Require(StoreJSON(StringBytes(text), &failure) == nil, @"重复/转义重复/残缺JSON拒绝");
    Require(StoreJSON(StringBytes(@"{\"x\": [true, null, 1, \"中文\"]}"), &failure) != nil, @"普通JSON有效");
    NSMutableString *deep = [NSMutableString stringWithString:@"{\"x\":"];
    for (int i = 0; i < 18; ++i) [deep appendString:@"["];
    [deep appendString:@"1"]; for (int i = 0; i < 18; ++i) [deep appendString:@"]"]; [deep appendString:@"}"];
    Require(StoreJSON(StringBytes(deep), &failure) == nil, @"有界深度拒绝");
    TransferChecks();
    Method method = class_getInstanceMethod(PetStoreClient.class, @selector(readPath:maximum:deadline:error:));
    IMP original = method_setImplementation(method, (IMP)FixtureRead);
    NSArray *entries = Catalog(JSON(@{@"pets": @[Entry(@"community.test"), Entry(@"builtin.cat")]}), YES);
    Require(entries.count == 2 && [entries[0] displayName] && ![entries[0] builtin] && [entries[1] builtin], @"中文名称和官方类型正确");
    Require([[entries[0] displayName] isEqualToString:@"中文宠物"], @"优先显示简体中文");
    NSMutableDictionary *bad = [Entry(@"community.test") mutableCopy]; bad[@"manifestPath"] = @"https://evil.invalid/a";
    Catalog(JSON(@{@"pets": @[bad]}), NO);
    bad = [Entry(@"builtin.custom") mutableCopy]; Catalog(JSON(@{@"pets": @[bad]}), NO);
    Catalog(JSON(@{@"pets": @[Entry(@"community.test"), Entry(@"community.test")]}), NO);
    Catalog(StringBytes(@"{\"pets\":[],\"p\\u0065ts\":[]}"), NO);
    bad = [Entry(@"community.test") mutableCopy]; bad[@"sha256"] = @"unverifiable"; Catalog(JSON(@{@"pets": @[bad]}), NO);
    NSMutableArray *tooMany = [NSMutableArray new]; for (int i = 0; i < 257; ++i) [tooMany addObject:Entry([NSString stringWithFormat:@"community.%d", i])]; Catalog(JSON(@{@"pets": tooMany}), NO);
    NSData *png = PNG();
    for (PetStoreEntry *entry in entries) {
        NSDictionary *manifest = Manifest(entry.identifier);
        NSString *sheet = [entry.manifestPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"idle.png"];
        PetStoreDownload *download = Prepare(entry, @{entry.manifestPath: JSON(manifest), sheet: png}, YES);
        Require(requests.count == 2, @"重复引用的同图只下载一次");
        Require(download.reviewDigest.length == 64 && [download.preparedPack.identifier isEqualToString:entry.identifier] && download.preparedPack.officialOverride == entry.builtin, @"审核摘要和官方来源标记由原生生成");
        NSData *snapshot = download.preparedPack.files[@"idle.png"];
        fixtures = @{};
        Require([snapshot isEqualToData:png] && [download.preparedPack.files[@"idle.png"] isEqualToData:png], @"下载后不再引用可变来源");
        NSMutableDictionary *wrong = [manifest mutableCopy]; wrong[@"version"] = @"new";
        Prepare(entry, @{entry.manifestPath: JSON(wrong), sheet: png}, NO);
        Require(requests.count == 1, @"版本变化在读取图像之前拒绝");
        wrong = [manifest mutableCopy]; wrong[@"id"] = @42; Prepare(entry, @{entry.manifestPath: JSON(wrong)}, NO);
        Prepare(entry, @{entry.manifestPath: JSON(manifest), sheet: StringBytes(@"not an image")}, NO);
    }
    PetStoreClient *cancelled = [PetStoreClient new]; [cancelled cancel]; __block BOOL refused = NO;
    [cancelled fetchCatalogWithCompletion:^(NSArray *items, NSError *error) { refused = items == nil && error != nil; }]; Require(refused, @"已取消请求不启动网络");
    method_setImplementation(method, original);
    printf("宠物商店独立回归通过：%u 项断言，无网络、真实数据和屏幕访问。\n", checks);
    return 0;
} }
