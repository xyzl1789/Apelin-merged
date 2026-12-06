// SPDX-License-Identifier: MIT
#import "PetStoreClient.h"
#import "../PetHUD/LPPetPackInternal.h"
#import "../PetHUD/LPOfficialPetPackStore.h"
#import <CommonCrypto/CommonDigest.h>

static NSString *const PetStoreBase = @"https://raw.githubusercontent.com/1103945342/LurosPets/main/";
static NSError *StoreError(NSString *message) {
    return [NSError errorWithDomain:@"com.xyzl.apelin.pet-store" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}
static BOOL Component(id value) {
    if (![value isKindOfClass:NSString.class] || ![value length] || [value length] > 128 ||
        [value hasPrefix:@"."] || [value containsString:@".."] || [value hasPrefix:@"-"] || [value hasPrefix:@"_"]) return NO;
    for (NSUInteger i = 0; i < [value length]; ++i) {
        unichar c = [value characterAtIndex:i];
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '.' || c == '_' || c == '-')) return NO;
    }
    return YES;
}
static BOOL Builtin(NSString *identifier) {
    return [@[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"] containsObject:identifier];
}
static NSURL *StoreURL(NSString *path) {
    if (![path isKindOfClass:NSString.class] || path.length > 512) return nil;
    NSArray *parts = [path componentsSeparatedByString:@"/"];
    if (!parts.count || parts.count > 8) return nil;
    for (NSString *part in parts) if (!Component(part)) return nil;
    NSURL *url = [NSURL URLWithString:[PetStoreBase stringByAppendingString:path]];
    return url;
}
static BOOL Text(id value, NSUInteger limit, BOOL empty) {
    if (![value isKindOfClass:NSString.class] || [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > limit || (!empty && ![value length])) return NO;
    return [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound;
}
static NSString *Localized(NSDictionary *map, NSString *fallback) {
    if (![map isKindOfClass:NSDictionary.class]) return fallback;
    for (NSString *key in @[@"zh-Hans", @"zh-CN", @"zh", @"zh_Hans", @"zh_CN"]) {
        if (Text(map[key], 4096, NO)) return map[key];
    }
    return fallback;
}
static BOOL LocalizedMap(id value, NSUInteger limit) {
    if (!value) return YES;
    if (![value isKindOfClass:NSDictionary.class] || [value count] > 32) return NO;
    for (id key in value) if (!Text(key, 64, NO) || !Text(value[key], limit, YES)) return NO;
    return YES;
}
static BOOL Keys(id value, NSArray *allowed) {
    if (![value isKindOfClass:NSDictionary.class]) return NO;
    for (id key in value) if (![allowed containsObject:key]) return NO;
    return YES;
}

// 先有界遍历 JSON 并拒绝转义后重名键，再交系统解码；不让末尾 id/version 覆盖审核语义。
typedef struct { const unsigned char *bytes; NSUInteger length, position, nodes; } StoreJSONCursor;
static void StoreSkip(StoreJSONCursor *cursor) {
    while (cursor->position < cursor->length && strchr(" \t\r\n", cursor->bytes[cursor->position])) ++cursor->position;
}
static NSString *StoreString(StoreJSONCursor *cursor) {
    if (cursor->position >= cursor->length || cursor->bytes[cursor->position] != '"') return nil;
    NSUInteger start = cursor->position++;
    BOOL escaped = NO, closed = NO;
    while (cursor->position < cursor->length) {
        unsigned char c = cursor->bytes[cursor->position++];
        if (c < 0x20) return nil;
        if (!escaped && c == '"') { closed = YES; break; }
        if (!escaped && c == '\\') escaped = YES; else escaped = NO;
    }
    if (!closed) return nil;
    NSMutableData *wrapped = [NSMutableData dataWithBytes:"[" length:1];
    [wrapped appendBytes:cursor->bytes + start length:cursor->position - start];
    [wrapped appendBytes:"]" length:1];
    id value = [NSJSONSerialization JSONObjectWithData:wrapped options:0 error:nil];
    return [value isKindOfClass:NSArray.class] && [value count] == 1 && [value[0] isKindOfClass:NSString.class] ? value[0] : nil;
}
static BOOL StoreScan(StoreJSONCursor *cursor, NSUInteger depth) {
    if (depth > 16 || ++cursor->nodes > 32768) return NO;
    StoreSkip(cursor);
    if (cursor->position >= cursor->length) return NO;
    unsigned char first = cursor->bytes[cursor->position];
    if (first == '"') return StoreString(cursor) != nil;
    if (first == '{' || first == '[') {
        BOOL object = first == '{'; unsigned char close = object ? '}' : ']';
        ++cursor->position; StoreSkip(cursor);
        if (cursor->position < cursor->length && cursor->bytes[cursor->position] == close) { ++cursor->position; return YES; }
        NSMutableSet *keys = object ? [NSMutableSet new] : nil;
        while (cursor->position < cursor->length) {
            if (object) {
                NSString *key = StoreString(cursor);
                if (!key || [keys containsObject:key]) return NO;
                [keys addObject:key]; StoreSkip(cursor);
                if (cursor->position >= cursor->length || cursor->bytes[cursor->position++] != ':') return NO;
            }
            if (!StoreScan(cursor, depth + 1)) return NO;
            StoreSkip(cursor);
            if (cursor->position >= cursor->length) return NO;
            unsigned char delimiter = cursor->bytes[cursor->position++];
            if (delimiter == close) return YES;
            if (delimiter != ',') return NO;
            StoreSkip(cursor);
        }
        return NO;
    }
    NSUInteger start = cursor->position;
    while (cursor->position < cursor->length && !strchr(" \t\r\n,]}", cursor->bytes[cursor->position])) ++cursor->position;
    return cursor->position > start;
}
static NSDictionary *StoreJSON(NSData *bytes, NSError **error) {
    StoreJSONCursor cursor = {.bytes = bytes.bytes, .length = bytes.length};
    BOOL valid = bytes.length && StoreScan(&cursor, 0);
    StoreSkip(&cursor);
    if (!valid || cursor.position != cursor.length) { if (error) *error = StoreError(@"目录或清单含重复键、过深结构或无效 JSON。"); return nil; }
    id result = [NSJSONSerialization JSONObjectWithData:bytes options:0 error:error];
    if (![result isKindOfClass:NSDictionary.class]) { if (error) *error = StoreError(@"目录或清单必须为 JSON 对象。"); return nil; }
    return result;
}

@interface PetStoreEntry ()
- (instancetype)initWithDictionary:(NSDictionary *)entry;
@end
@implementation PetStoreEntry
- (instancetype)initWithDictionary:(NSDictionary *)entry {
    if ((self = [super init])) {
        _identifier = [entry[@"id"] copy];
        _displayName = [Localized(entry[@"localizedNames"], entry[@"name"]) copy];
        _version = [entry[@"version"] copy];
        _author = [entry[@"author"] ?: @"" copy];
        _summary = [Localized(entry[@"localizedDescriptions"], entry[@"description"] ?: @"") copy];
        _manifestPath = [entry[@"manifestPath"] copy];
        _builtin = Builtin(_identifier);
    }
    return self;
}
@end
@interface PetStoreDownload ()
- (instancetype)initWithPack:(LPPreparedPetPack *)pack source:(NSString *)source;
@end
@implementation PetStoreDownload
- (instancetype)initWithPack:(LPPreparedPetPack *)pack source:(NSString *)source {
    if ((self = [super init])) {
        _preparedPack = pack; _source = [source copy];
        CC_SHA256_CTX context; CC_SHA256_Init(&context);
        const char domain[] = "PetStoreReview-v1";
        CC_SHA256_Update(&context, domain, sizeof(domain));
        for (NSString *name in [pack.files.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            NSData *key = [name dataUsingEncoding:NSUTF8StringEncoding], *bytes = pack.files[name];
            uint64_t size = CFSwapInt64HostToBig((uint64_t)key.length);
            CC_SHA256_Update(&context, &size, sizeof(size));
            CC_SHA256_Update(&context, key.bytes, (CC_LONG)key.length);
            size = CFSwapInt64HostToBig((uint64_t)bytes.length);
            CC_SHA256_Update(&context, &size, sizeof(size));
            CC_SHA256_Update(&context, bytes.bytes, (CC_LONG)bytes.length);
        }
        unsigned char hash[CC_SHA256_DIGEST_LENGTH]; CC_SHA256_Final(hash, &context);
        NSMutableString *digest = [NSMutableString stringWithCapacity:64];
        for (NSUInteger i = 0; i < sizeof(hash); ++i) [digest appendFormat:@"%02x", hash[i]];
        _reviewDigest = digest;
    }
    return self;
}
@end

/// 单个请求的有界缓冲；所有 delegate 回调在同一队列，取消仍等待回调收尾。
@interface PetStoreTransfer : NSObject <NSURLSessionDataDelegate, NSURLSessionTaskDelegate>
@property(nonatomic) NSUInteger maximum;
@property(nonatomic, strong) NSMutableData *buffer;
@property(nonatomic, strong) NSError *failure;
@property(nonatomic, strong) NSURLSessionDataTask *task;
@property(nonatomic, strong) dispatch_semaphore_t done;
@property(nonatomic) BOOL accepted;
@end
@implementation PetStoreTransfer
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session; (void)dataTask;
    NSHTTPURLResponse *http = [response isKindOfClass:NSHTTPURLResponse.class] ? (id)response : nil;
    BOOL valid = http.statusCode == 200 && [response.URL.scheme isEqualToString:@"https"] &&
        [response.URL.absoluteString hasPrefix:PetStoreBase] &&
        (response.expectedContentLength < 0 || (uint64_t)response.expectedContentLength <= self.maximum);
    if (!valid) self.failure = StoreError(@"官方源响应无效、超出大小限制或不是完整 HTTPS 响应。");
    self.accepted = valid;
    completionHandler(valid ? NSURLSessionResponseAllow : NSURLSessionResponseCancel);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    (void)session;
    if (!self.accepted || data.length > self.maximum - self.buffer.length) {
        self.failure = StoreError(@"下载超过大小限制，已中止；未安装任何文件。");
        self.accepted = NO;
        [dataTask cancel];
        return;
    }
    [self.buffer appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    (void)session; (void)task; (void)response; (void)request;
    self.failure = StoreError(@"官方源发生重定向，已拒绝，避免下载离开已确认的来源。");
    completionHandler(nil);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    (void)session; (void)task;
    completionHandler([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] ? NSURLSessionAuthChallengePerformDefaultHandling : NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session; (void)task;
    if (!self.failure) self.failure = error;
    if (!self.failure && (!self.accepted || !self.buffer.length)) self.failure = StoreError(@"官方源返回空数据。");
    dispatch_semaphore_signal(self.done);
}
@end

@interface PetStoreClient ()
@property(nonatomic, strong) PetStoreTransfer *active;
@property(nonatomic) BOOL cancelled;
@property(nonatomic) BOOL started;
@end
@implementation PetStoreClient
- (void)cancel {
    @synchronized(self) { self.cancelled = YES; [self.active.task cancel]; }
}
- (BOOL)beginOperation {
    @synchronized(self) { if (self.started || self.cancelled) return NO; self.started = YES; return YES; }
}
- (BOOL)isCancelled { @synchronized(self) { return self.cancelled; } }
- (NSData *)readPath:(NSString *)path maximum:(NSUInteger)maximum deadline:(NSTimeInterval)deadline error:(NSError **)error {
    NSURL *url = StoreURL(path);
    NSTimeInterval remaining = deadline - NSProcessInfo.processInfo.systemUptime;
    if (!url || remaining <= 0 || [self isCancelled]) {
        if (error) *error = [self isCancelled] ? [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil] : StoreError(@"下载路径无效或整轮下载已超时。");
        return nil;
    }
    PetStoreTransfer *transfer = [PetStoreTransfer new];
    transfer.maximum = maximum; transfer.buffer = [NSMutableData new]; transfer.done = dispatch_semaphore_create(0);
    NSURLSessionConfiguration *configuration = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.URLCache = nil; configuration.URLCredentialStorage = nil; configuration.HTTPCookieStorage = nil;
    configuration.HTTPShouldSetCookies = NO;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = MIN(25, remaining);
    configuration.timeoutIntervalForResource = MIN(30, remaining);
    NSOperationQueue *queue = [NSOperationQueue new]; queue.maxConcurrentOperationCount = 1;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration delegate:transfer delegateQueue:queue];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:MIN(25, remaining)];
    [request setValue:@"application/json, image/png, image/jpeg" forHTTPHeaderField:@"Accept"];
    transfer.task = [session dataTaskWithRequest:request];
    @synchronized(self) { self.active = transfer; if (self.cancelled) [transfer.task cancel]; else [transfer.task resume]; }
    BOOL timedOut = dispatch_semaphore_wait(transfer.done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MIN(31, remaining) * NSEC_PER_SEC))) != 0;
    [session invalidateAndCancel];
    // 超时不读取仍由 delegate 持有的缓冲；invalidate 后由会话自行收尾。
    @synchronized(self) { if (self.active == transfer) self.active = nil; }
    if (timedOut) {
        if (error) *error = StoreError(@"官方源下载超时，请手工重试。");
        return nil;
    }
    if ([self isCancelled] || transfer.failure) {
        if (error) *error = [self isCancelled] ? [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil] : transfer.failure;
        return nil;
    }
    return [transfer.buffer copy];
}
- (void)fetchCatalogWithCompletion:(void (^)(NSArray<PetStoreEntry *> *, NSError *))completion {
    if (![self beginOperation]) { completion(nil, StoreError(@"此下载请求已使用或取消，请重新读取。")); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSError *failure = nil;
            NSData *bytes = [self readPath:@"index.json" maximum:1024 * 1024 deadline:NSProcessInfo.processInfo.systemUptime + 30 error:&failure];
            id json = bytes ? StoreJSON(bytes, &failure) : nil;
            NSArray *entries = Keys(json, @[@"pets"]) && [json[@"pets"] isKindOfClass:NSArray.class] ? json[@"pets"] : nil;
            NSMutableArray *result = [NSMutableArray new]; NSMutableSet *ids = [NSMutableSet new];
            if (!entries || entries.count > 256) failure = failure ?: StoreError(@"官方目录格式或条目数量不符合规范。");
            for (id entry in entries) {
                if (failure) break;
                NSString *identifier = [entry isKindOfClass:NSDictionary.class] ? entry[@"id"] : nil;
                BOOL valid = Keys(entry, @[@"id", @"name", @"localizedNames", @"version", @"author", @"description", @"localizedDescriptions", @"manifestPath", @"previewPath", @"sha256"]) &&
                    Component(identifier) && (![identifier.lowercaseString hasPrefix:@"builtin."] || Builtin(identifier)) &&
                    Text(entry[@"name"], 256, NO) && Text(entry[@"version"], 64, NO) &&
                    (!entry[@"author"] || Text(entry[@"author"], 256, YES)) &&
                    (!entry[@"description"] || Text(entry[@"description"], 4096, YES)) &&
                    LocalizedMap(entry[@"localizedNames"], 256) && LocalizedMap(entry[@"localizedDescriptions"], 4096) &&
                    StoreURL(entry[@"manifestPath"]) && [entry[@"manifestPath"] isEqualToString:[NSString stringWithFormat:@"pets/%@/manifest.json", identifier]] &&
                    (!entry[@"previewPath"] || StoreURL(entry[@"previewPath"])) && ![ids containsObject:identifier.lowercaseString];
                // 未定义 sha256 的覆盖范围不能猜成已验证；明确拒绝直到协议给出其含义。
                if (!valid || entry[@"sha256"]) { failure = StoreError(@"官方目录含不安全、重复或无法核验的条目，旧列表保留。"); break; }
                [ids addObject:identifier.lowercaseString];
                [result addObject:[[PetStoreEntry alloc] initWithDictionary:entry]];
            }
            completion(failure ? nil : [result copy], failure);
        }
    });
}
- (void)prepareEntry:(PetStoreEntry *)entry completion:(void (^)(PetStoreDownload *, NSError *))completion {
    if (entry.class != PetStoreEntry.class || ![self beginOperation]) { completion(nil, StoreError(@"此下载请求无效、已使用或取消。")); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSError *failure = nil;
            NSTimeInterval deadline = NSProcessInfo.processInfo.systemUptime + 120;
            NSData *manifestBytes = [self readPath:entry.manifestPath maximum:LPPackManifestLimit deadline:deadline error:&failure];
            id manifest = manifestBytes ? StoreJSON(manifestBytes, &failure) : nil;
            NSDictionary *states = [manifest isKindOfClass:NSDictionary.class] && [manifest[@"states"] isKindOfClass:NSDictionary.class] ? manifest[@"states"] : nil;
            if (!failure && (!states.count || states.count > 16 || !states[@"idle"] || !Text(manifest[@"id"], 128, NO) || !Text(manifest[@"version"], 64, NO) || ![manifest[@"id"] isEqualToString:entry.identifier] || ![manifest[@"version"] isEqualToString:entry.version])) failure = StoreError(@"清单的角色、版本或动画状态与已确认目录不符，请重新读取目录。");
            NSMutableSet *sheets = [NSMutableSet new];
            for (id state in states.allValues) {
                if (failure) break;
                NSString *sheet = [state isKindOfClass:NSDictionary.class] ? state[@"sheet"] : nil;
                if (!Component(sheet) || ![@[@"png", @"jpg", @"jpeg"] containsObject:sheet.pathExtension.lowercaseString]) { failure = StoreError(@"角色清单包含不安全的图像名称。"); break; }
                [sheets addObject:sheet];
            }
            NSMutableDictionary *files = [NSMutableDictionary new];
            NSUInteger total = manifestBytes.length;
            if (manifestBytes) files[@"manifest.json"] = manifestBytes;
            NSString *folder = entry.manifestPath.stringByDeletingLastPathComponent;
            for (NSString *sheet in [sheets.allObjects sortedArrayUsingSelector:@selector(compare:)]) {
                if (failure) break;
                NSData *bytes = [self readPath:[folder stringByAppendingPathComponent:sheet] maximum:MIN((NSUInteger)LPPackImageLimit, LPPackTotalLimit - total) deadline:deadline error:&failure];
                if (bytes) { files[sheet] = bytes; total += bytes.length; }
            }
            LPPreparedPetPack *pack = nil;
            if (!failure && ![self isCancelled]) {
                NSData *zip = LPPackWriteZIP(files, &failure);
                if (zip) pack = entry.builtin ? LPPrepareOfficialPetPackZIPData(zip, &failure) : LPPreparePetPackZIPData(zip, &failure);
            }
            if ([self isCancelled]) failure = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
            if (!pack && !failure) failure = StoreError(@"角色包审核未通过；未安装任何文件。");
            PetStoreDownload *download = pack && !failure ? [[PetStoreDownload alloc] initWithPack:pack source:StoreURL(entry.manifestPath).absoluteString] : nil;
            completion(download, failure);
        }
    });
}
@end
