// 合成插件仅存在本次项目临时目录；不访问真实插件、偏好、会话或服务，也不链接 JSC。
#import "APPluginStore.h"
#import "APPluginArchive.h"
#import "APPluginInternal.h"
#import <errno.h>
#import <fcntl.h>
#import <stdio.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

static unsigned checks, syncFailureIndex;
static BOOL failWrite, failRename, failUnlink, interruptWrite, interruptRead, raceRename, failUndo, corruptPublished;
static NSString *mutateOnRead;
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "插件存储回归失败：%s\n", message.UTF8String); exit(1); }
}
static NSURL *URL(NSString *path) { return [NSURL fileURLWithPath:path isDirectory:YES]; }
static void Directory(NSString *path) { Require(mkdir(path.fileSystemRepresentation, 0700) == 0, @"创建隔离夹具目录"); }
static NSArray *Names(NSString *path) { return [[NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil] sortedArrayUsingSelector:@selector(compare:)]; }
static void Save(NSString *path, NSData *bytes) { Require([bytes writeToFile:path atomically:NO], @"写入隔离夹具文件"); }
static NSData *Bytes(NSString *text) { return [text dataUsingEncoding:NSUTF8StringEncoding]; }
static NSData *JSON(id value) { return [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil]; }
static NSString *TextJSON(id value) { return [[NSString alloc] initWithData:JSON(value) encoding:NSUTF8StringEncoding]; }
static NSString *Manifest(NSString *identifier) {
    return [TextJSON(@{@"schemaVersion": @1, @"id": identifier, @"name": @"中文插件", @"version": @"1.0",
        @"contributes": @{@"tools": @YES, @"hooks": @[@"PreToolUse"]}, @"permissions": @[@"tools.register", @"hooks.PreToolUse"]}) stringByAppendingString:@" \n"];
}
static APPreparedPlugin *Plugin(NSString *identifier, NSString *suffix) {
    NSError *error = nil;
    // 即使入口语法有误或顶层会抛错，本层也不编译、不运行脚本。
    APPreparedPlugin *plugin = APPreparePlugin(Manifest(identifier), [@"throw new Error('不得执行');" stringByAppendingString:suffix], &error);
    Require(plugin && !error, @"准备清单原文及固定入口，不编译执行");
    return plugin;
}
static APPluginStore *Store(NSString *root, BOOL create) {
    NSError *error = nil;
    APPluginStore *store = [[APPluginStore alloc] initWithDataRootURL:URL(root) createIfMissing:create error:&error];
    Require(store && !error, @"打开隔离存储"); return store;
}
static APPluginRecord *Record(APPluginStore *store, NSString *identifier) {
    NSError *error = nil;
    APPluginRecord *record = [store snapshotForIdentifier:identifier error:&error];
    Require(record && !error, @"读取当前确认快照"); return record;
}
static void Failure(BOOL result, NSError *error, NSString *message) {
    Require(!result && error && error.localizedDescription.length, message);
}
static NSString *Child(NSString *base, NSString *name) { return [base stringByAppendingPathComponent:name]; }
static NSString *Package(NSString *root, NSString *identifier) { return Child(Child(root, @"Plugins"), identifier); }
static APPluginRecord *Install(APPluginStore *store, APPreparedPlugin *plugin) {
    NSError *error = nil;
    Require([store installPreparedPlugin:plugin replacing:nil error:&error] && !error, @"新增始终不启用插件");
    return Record(store, plugin.identifier);
}
int APPluginTestRename(int fromFD, const char *from, int toFD, const char *to, unsigned int flags) {
    if (failRename) { failRename = NO; errno = EIO; return -1; }
    if (raceRename) {
        raceRename = NO;
        const char *target = flags == RENAME_SWAP ? to : from;
        Require(renameat(toFD, target, toFD, "intruder-original") == 0, @"竞态移走原目标");
        Require(mkdirat(toFD, target, 0700) == 0, @"竞态换入未知目录");
        int parent = openat(toFD, target, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        int file = openat(parent, "keep.txt", O_WRONLY | O_CREAT | O_EXCL, 0600);
        Require(file >= 0 && write(file, "preserve", 8) == 8, @"建立不能清理的未知文件");
        close(file); close(parent);
        if (failUndo) { failUndo = NO; failRename = YES; }
    }
    int result = renameatx_np(fromFD, from, toFD, to, flags);
    if (!result && corruptPublished) {
        corruptPublished = NO;
        int parent = openat(toFD, to, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        int file = openat(parent, "backend.js", O_WRONLY | O_APPEND | O_NOFOLLOW);
        Require(file >= 0 && write(file, "changed", 7) == 7, @"发布后并发改变新脚本");
        close(file); close(parent);
    }
    return result;
}
int APPluginTestSync(int fd) {
    if (syncFailureIndex && --syncFailureIndex == 0) { errno = ENOSPC; return -1; }
    return fsync(fd);
}
ssize_t APPluginTestWrite(int fd, const void *bytes, size_t length) {
    if (failWrite) { failWrite = NO; errno = ENOSPC; return -1; }
    if (interruptWrite) { interruptWrite = NO; errno = EINTR; return -1; }
    return write(fd, bytes, MIN(length, (size_t)11));
}
ssize_t APPluginTestRead(int fd, void *bytes, size_t length) {
    if (interruptRead) { interruptRead = NO; errno = EINTR; return -1; }
    ssize_t result = read(fd, bytes, MIN(length, (size_t)13));
    if (mutateOnRead) {
        NSString *path = mutateOnRead; mutateOnRead = nil;
        NSData *same = [NSData dataWithContentsOfFile:path];
        Save(path, same);
    }
    return result;
}
int APPluginTestUnlink(int parent, const char *name, int flags) {
    if (failUnlink) { failUnlink = NO; errno = EACCES; return -1; }
    return unlinkat(parent, name, flags);
}
static void Basic(NSString *work, APPreparedPlugin *plugin) {
    NSString *root = Child(work, @"basic"); Directory(root);
    APPluginStore *empty = Store(root, NO);
    NSError *error = nil;
    Require([empty readListing:&error].records.count == 0 && !error && Names(root).count == 0, @"只读缺失 Plugins 不创建目录");
    Require([empty snapshotForIdentifier:plugin.identifier error:&error] == nil && !error, @"不存在是无错误空位");
    APPluginStore *store = Store(root, YES);
    Require([empty readListing:&error] == nil && error.code == APPluginStoreChanged, @"缺失目录句柄不悄悄接纳后来新建根");
    interruptWrite = interruptRead = YES;
    APPluginRecord *first = Install(store, plugin);
    NSString *directory = Package(root, plugin.identifier);
    Require(!first.isEnabled && first.authorizationRevision.length == 36 && [first.manifest[@"version"] isEqual:@"1.0"], @"新安装明确停用且每次生成新修订");
    Require([[NSData dataWithContentsOfFile:Child(directory, @"manifest.json")] isEqual:Bytes([plugin ap_manifestJSON])], @"清单保留尾空白等全部原字节");
    Require([[NSData dataWithContentsOfFile:Child(directory, @"backend.js")] isEqual:Bytes([plugin ap_entrySource])], @"入口原字节保持不变");
    Require([store authorizedPluginForRecord:first error:&error] == nil && error.code == APPluginAuthorizationRequired, @"未授权不返回执行输入");
    APPreparedPlugin *exported = [store preparedPluginForRecord:first error:&error];
    Require(exported && !error && [exported.reviewDigest isEqual:plugin.reviewDigest], @"停用插件可取得管理导出的冻结包，不授予执行权");
    Require([[exported ap_manifestJSON] isEqual:[plugin ap_manifestJSON]] && [[exported ap_entrySource] isEqual:[plugin ap_entrySource]], @"导出保留清单尾空白及入口完整原字节");
    Require(!Record(store, plugin.identifier).isEnabled && [store authorizedPluginForRecord:first error:&error] == nil, @"管理导出不启用或授权插件");
    BOOL result = [store authorizeRecord:first reviewedDigest:@"old" capabilities:first.requestedCapabilities error:&error]; Failure(result, error, @"错误审核摘要拒绝");
    for (NSArray *caps in @[@[], @[@"exec"], @[@"hooks.PreToolUse", @"tools.register", @"tools.register"], @[@"tools.register", @"hooks.PreToolUse"]]) {
        result = [store authorizeRecord:first reviewedDigest:first.reviewDigest capabilities:caps error:&error]; Failure(result, error, @"缺失、多余、重复或非规范能力集拒绝");
    }
    Require(!Record(store, plugin.identifier).isEnabled && [store validateRecord:first error:&error], @"拒绝授权不改变原快照");
    Require([store authorizeRecord:first reviewedDigest:first.reviewDigest capabilities:first.requestedCapabilities error:&error] && !error, @"显式同快照完整能力授权");
    APPluginRecord *enabled = Record(store, plugin.identifier);
    Require(enabled.isEnabled && ![enabled.authorizationRevision isEqual:first.authorizationRevision], @"授权后启用且修订改变");
    APPreparedPlugin *frozen = [store authorizedPluginForRecord:enabled error:&error];
    Require(frozen && !error && [frozen.reviewDigest isEqual:plugin.reviewDigest], @"仅回读当前授权匹配的冻结字节");
    Require([store authorizedPluginForRecord:first error:&error] == nil, @"授权前旧快照不能携带或升级权限");
    Require([store preparedPluginForRecord:first error:&error] == nil && error.code == APPluginStoreChanged, @"旧修订即使只用于导出也不能替代当前审核快照");
    result = [store disableRecord:first error:&error]; Failure(result, error, @"旧快照不能停用新修订");
    Require([store disableRecord:enabled error:&error] && !error, @"当前快照明确停用");
    APPluginRecord *disabled = Record(store, plugin.identifier);
    Require(!disabled.isEnabled && [store authorizedPluginForRecord:enabled error:&error] == nil, @"停用后旧授权快照失效");
    Require([store authorizeRecord:disabled reviewedDigest:disabled.reviewDigest capabilities:disabled.requestedCapabilities error:&error], @"重新人工确认可以授权");
    enabled = Record(store, plugin.identifier);
    Require([store installPreparedPlugin:plugin replacing:enabled error:&error], @"同原字节重装也需明确替换");
    disabled = Record(store, plugin.identifier);
    Require(!disabled.isEnabled && ![disabled.authorizationRevision isEqual:enabled.authorizationRevision], @"相同字节重装不继承启用记录");
    Require([store authorizedPluginForRecord:enabled error:&error] == nil, @"相同摘要不能复用旧授权快照");
    APPreparedPlugin *next = Plugin(plugin.identifier, @"//新版本");
    Require([store installPreparedPlugin:next replacing:disabled error:&error], @"确认后完整原子更新");
    APPluginRecord *current = Record(store, plugin.identifier);
    Require(!current.isEnabled && ![current.reviewDigest isEqual:plugin.reviewDigest], @"更新脚本使旧审核摘要失效且停用");
    result = [store installPreparedPlugin:plugin replacing:nil error:&error]; Failure(result, error, @"存在的插件不能当成空位");
    result = [store removeRecord:disabled error:&error]; Failure(result, error, @"旧快照不能移除新版本");
    NSString *source = Child(directory, @"backend.js"); Save(source, Bytes([next ap_entrySource]));
    Require(![store validateRecord:current error:&error], @"同字节重写也使 inode/时间快照失效");
    Require([store preparedPluginForRecord:current error:&error] == nil && error, @"导出拒绝审核后被重写的文件，即使内容字节相同");
    current = Record(store, plugin.identifier);
    Require([store removeRecord:current error:&error] && !error && Names(Child(root, @"Plugins")).count == 0, @"当前快照移除只清理已知文件及空目录");
    Require([store authorizedPluginForRecord:current error:&error] == nil, @"移除后旧记录不能返回脚本");
    Install(store, plugin);
    Save(Child(Child(root, @"Plugins"), @"broken"), Bytes(@"保留"));
    Directory(Child(Child(root, @"Plugins"), @".txn-old"));
    APPluginListing *listing = [store readListing:&error];
    Require(listing.records.count == 1 && listing.warnings.count == 2 && Names(Child(root, @"Plugins")).count == 3, @"坏记录与旧事务逐项保留，不丢其他插件");
    Require(![store installPreparedPlugin:Plugin(@"broken", @"") replacing:nil error:NULL], @"即使调用方不传错误出参，损坏条目仍不能覆盖");
    Require([[frozen ap_entrySource] isEqual:[plugin ap_entrySource]], @"先前取回的冻结字节不受源目录重写影响，但不是持续执行许可");
}
static void Sources(NSString *work, APPreparedPlugin *plugin) {
    NSString *root = Child(work, @"sources"); Directory(root);
    for (NSString *kind in @[@"good", @"missing", @"extra", @"auth", @"link", @"hardlink", @"fifo", @"nested", @"utf8", @"nul", @"large", @"manifest-large", @"alias", @"duplicate", @"mutation"]) {
        NSString *directory = Child(root, kind); Directory(directory);
        NSString *source = Child(directory, @"backend.js"), *manifest = Child(directory, @"manifest.json");
        Save(manifest, Bytes([plugin ap_manifestJSON])); Save(source, Bytes([plugin ap_entrySource]));
        if ([kind isEqual:@"missing"]) Require(unlink(source.fileSystemRepresentation) == 0, @"删除夹具入口");
        if ([kind isEqual:@"extra"] || [kind isEqual:@"auth"]) Save(Child(directory, [kind isEqual:@"auth"] ? @"authorization.json" : @"extra.txt"), Bytes(@"{}"));
        if ([@[@"link", @"hardlink", @"fifo", @"nested"] containsObject:kind]) {
            Require(unlink(source.fileSystemRepresentation) == 0, @"替换来源入口");
            if ([kind isEqual:@"link"]) Require(symlink("manifest.json", source.fileSystemRepresentation) == 0, @"来源链接");
            if ([kind isEqual:@"hardlink"]) Require(link(manifest.fileSystemRepresentation, source.fileSystemRepresentation) == 0, @"来源硬链接");
            if ([kind isEqual:@"fifo"]) Require(mkfifo(source.fileSystemRepresentation, 0600) == 0, @"来源 FIFO 不得挂起");
            if ([kind isEqual:@"nested"]) Directory(source);
        }
        if ([kind isEqual:@"utf8"]) { uint8_t data[] = {0xff, 0xfe}; Save(source, [NSData dataWithBytes:data length:2]); }
        if ([kind isEqual:@"nul"]) { uint8_t data[] = {'x', 0, 'y'}; Save(source, [NSData dataWithBytes:data length:3]); }
        if ([kind isEqual:@"large"]) Save(source, [NSMutableData dataWithLength:APPluginSourceLimit + 1]);
        if ([kind isEqual:@"manifest-large"]) Save(manifest, [NSMutableData dataWithLength:APPluginManifestLimit + 1]);
        if ([kind isEqual:@"alias"]) Require(rename(manifest.fileSystemRepresentation, Child(directory, @"Manifest.json").fileSystemRepresentation) == 0, @"来源名称大小写不折叠");
        if ([kind isEqual:@"duplicate"]) Save(manifest, Bytes([@"{\"id\":\"fake\"," stringByAppendingString:[[plugin ap_manifestJSON] substringFromIndex:1]]));
        if ([kind isEqual:@"mutation"]) mutateOnRead = source;
        NSError *error = nil;
        APPreparedPlugin *prepared = APPreparePluginAtDirectory(URL(directory), &error);
        if ([kind isEqual:@"good"]) {
            Require(prepared && !error && [prepared.reviewDigest isEqual:plugin.reviewDigest], @"双文件目录读取固定原字节");
            Save(source, Bytes(@"changed"));
            Require([[prepared ap_entrySource] isEqual:[plugin ap_entrySource]], @"确认前后改写来源不改变准备对象");
        } else Require(!prepared && error, @"坏来源拒绝，不落盘、不执行");
    }
    NSString *alias = Child(root, @"directory-link");
    Require(symlink("good", alias.fileSystemRepresentation) == 0, @"构造来源根链接");
    NSError *error = nil;
    Require(APPreparePluginAtDirectory(URL(alias), &error) == nil && error, @"来源目录本身不能为链接");
}
static NSDictionary *PanelFiles(void) {
    return @{
        @"ui/index.html": Bytes(@"<!doctype html><html><head><link rel=\"stylesheet\" href=\"css/app.css\"></head><body><img src=\"assets/mark.svg\"><script src=\"js/app.js\"></script></body></html>"),
        @"ui/css/app.css": Bytes(@"body{color:#123456}"),
        @"ui/js/app.js": Bytes(@"window.panelReady=true"),
        @"ui/assets/mark.svg": Bytes(@"<svg xmlns=\"http://www.w3.org/2000/svg\">panel-asset-crc-probe</svg>")
    };
}
static NSString *PanelManifest(NSString *identifier) {
    return TextJSON(@{@"schemaVersion": @1, @"id": identifier, @"name": @"面板插件", @"version": @"1.0",
        @"ui": @{@"entry": @"ui/index.html", @"title": @"资源面板", @"placement": @[@"plugins"]},
        @"contributes": @{@"ui": @YES}, @"permissions": @[@"ui.register"]});
}
static APPreparedPlugin *PanelPlugin(NSString *identifier) {
    NSError *error = nil;
    APPreparedPlugin *plugin = APPreparePluginWithPanelFiles(PanelManifest(identifier), @"module.exports=function(ctx){};", PanelFiles(), &error);
    Require(plugin && !error && plugin.ap_panelArchive.length, @"准备含多级静态资源的面板固定字节包");
    return plugin;
}
static void PanelPackages(NSString *work) {
    APPreparedPlugin *plugin = PanelPlugin(@"com.xyzl.panel");
    NSError *error = nil;
    NSDictionary *roundTrip = APPluginReadPackageZIP(plugin.ap_panelArchive, &error);
    Require(roundTrip && !error && [roundTrip[@"manifest.json"] isEqual:Bytes(PanelManifest(plugin.identifier))] &&
        [roundTrip[@"ui/assets/mark.svg"] isEqual:PanelFiles()[@"ui/assets/mark.svg"]], @"完整 ZIP32 回读清单、入口及嵌套资源原字节");

    NSMutableData *corrupt = plugin.ap_panelArchive.mutableCopy;
    NSData *marker = Bytes(@"panel-asset-crc-probe");
    NSRange found = [corrupt rangeOfData:marker options:0 range:NSMakeRange(0, corrupt.length)];
    Require(found.location != NSNotFound, @"测试归档中存在 CRC 资源标记");
    ((uint8_t *)corrupt.mutableBytes)[found.location] ^= 1;
    Require(APPluginReadPackageZIP(corrupt, &error) == nil && error, @"资源任意改字节导致 CRC 拒绝");

    NSString *directory = Child(work, @"panel-source");
    Directory(directory); Directory(Child(directory, @"ui")); Directory(Child(Child(directory, @"ui"), @"css"));
    Directory(Child(Child(directory, @"ui"), @"js")); Directory(Child(Child(directory, @"ui"), @"assets"));
    Save(Child(directory, @"manifest.json"), Bytes(PanelManifest(plugin.identifier)));
    Save(Child(directory, @"backend.js"), Bytes(@"module.exports=function(ctx){};"));
    for (NSString *path in PanelFiles()) {
        NSString *relative = [path substringFromIndex:3];
        NSString *target = [directory stringByAppendingPathComponent:path];
        (void)relative;
        Save(target, PanelFiles()[path]);
    }
    APPreparedPlugin *fromDirectory = APPreparePluginAtDirectory(URL(directory), &error);
    Require(fromDirectory && !error && [fromDirectory.reviewDigest isEqual:plugin.reviewDigest], @"协调目录导入固定所有嵌套资源字节");
    Save(Child(Child(Child(directory, @"ui"), @"assets"), @"mark.svg"), Bytes(@"changed after read"));
    Require([fromDirectory.ap_panelFiles[@"ui/assets/mark.svg"] isEqual:PanelFiles()[@"ui/assets/mark.svg"]], @"确认阶段不重读已改变的源资源");

    NSString *archivePath = Child(work, @"panel-import.zip"); Save(archivePath, plugin.ap_panelArchive);
    APPreparedPlugin *fromZIP = APPreparePluginAtURL([NSURL fileURLWithPath:archivePath], &error);
    Require(fromZIP && !error && [fromZIP.reviewDigest isEqual:plugin.reviewDigest], @"协调 ZIP 导入与目录导入产生同一内容摘要");

    NSString *root = Child(work, @"panel-store"); Directory(root);
    APPluginStore *store = Store(root, YES); APPluginRecord *record = Install(store, plugin);
    NSString *stored = Package(root, plugin.identifier);
    Require(Names(stored).count == 4 && [NSFileManager.defaultManager fileExistsAtPath:Child(stored, @"panel.zip")], @"资源归档与授权/清单/入口一起原子存储");
    APPluginRecord *readBack = Record(store, plugin.identifier);
    APPreparedPlugin *frozen = APPreparePluginWithPanelFiles(PanelManifest(plugin.identifier), @"module.exports=function(ctx){};", PanelFiles(), &error);
    Require(readBack.reviewDigest == record.reviewDigest || [readBack.reviewDigest isEqual:record.reviewDigest], @"资源回读保留原审核摘要");
    Require(frozen && [frozen.reviewDigest isEqual:readBack.reviewDigest], @"回读的资源包与准备对象摘要绑定一致");
    error = nil;
    Require([store panelFilesForRecord:record error:&error] == nil && error.code == APPluginAuthorizationRequired,
            @"未授权面板不能取得可显示资源");
    error = nil;
    Require([store authorizeRecord:record reviewedDigest:record.reviewDigest capabilities:record.requestedCapabilities error:&error] && !error,
            @"面板资源需先完成显式摘要与能力授权");
    APPluginRecord *enabled = Record(store, plugin.identifier);
    NSDictionary<NSString *, NSData *> *resources = [store panelFilesForRecord:enabled error:&error];
    Require(resources && !error && [resources isEqualToDictionary:PanelFiles()], @"资源 API 只返回重新核验后的完整冻结字节");
    Require([store disableRecord:enabled error:&error] && !error, @"停用面板插件");
    APPluginRecord *disabled = Record(store, plugin.identifier);
    error = nil;
    Require([store panelFilesForRecord:disabled error:&error] == nil && error.code == APPluginAuthorizationRequired,
            @"停用后不能为旧实例重新取面板资源");
}
static void InvalidTargets(NSString *work, APPreparedPlugin *plugin) {
    for (NSString *kind in @[@"link", @"hardlink", @"fifo", @"nested", @"extra", @"alias", @"writable", @"file-writable", @"auth-missing", @"auth-truncated", @"source-changed"]) {
        NSString *root = Child(work, [@"target-" stringByAppendingString:kind]); Directory(root);
        APPluginStore *store = Store(root, YES); APPluginRecord *record = Install(store, plugin);
        NSString *directory = Package(root, plugin.identifier), *source = Child(directory, @"backend.js");
        if ([kind isEqual:@"alias"]) Require(rename(directory.fileSystemRepresentation, Package(root, plugin.identifier.uppercaseString).fileSystemRepresentation) == 0, @"目标大小写别名");
        else if ([kind isEqual:@"writable"]) Require(chmod(directory.fileSystemRepresentation, 0777) == 0, @"目标目录外部可写");
        else if ([kind isEqual:@"file-writable"]) Require(chmod(source.fileSystemRepresentation, 0666) == 0, @"目标文件外部可写");
        else if ([kind isEqual:@"extra"]) Save(Child(directory, @"keep.txt"), Bytes(@"保留"));
        else if ([kind isEqual:@"auth-missing"]) Require(unlink(Child(directory, @"authorization.json").fileSystemRepresentation) == 0, @"缺失授权文件");
        else if ([kind isEqual:@"auth-truncated"]) Save(Child(directory, @"authorization.json"), Bytes(@"{"));
        else if ([kind isEqual:@"source-changed"]) Save(source, Bytes(@"changed"));
        else {
            Require(unlink(source.fileSystemRepresentation) == 0, @"替换目标文件");
            if ([kind isEqual:@"link"]) Require(symlink("manifest.json", source.fileSystemRepresentation) == 0, @"目标符号链接");
            if ([kind isEqual:@"hardlink"]) Require(link(Child(directory, @"manifest.json").fileSystemRepresentation, source.fileSystemRepresentation) == 0, @"目标多硬链接");
            if ([kind isEqual:@"fifo"]) Require(mkfifo(source.fileSystemRepresentation, 0600) == 0, @"目标 FIFO");
            if ([kind isEqual:@"nested"]) Directory(source);
        }
        NSError *error = nil;
        Require(![store validateRecord:record error:&error] && error, @"目标改变令旧快照失效");
        Require([store authorizedPluginForRecord:record error:&error] == nil && error, @"旧记录不能返回已改目标");
        Require(![store authorizeRecord:record reviewedDigest:record.reviewDigest capabilities:record.requestedCapabilities error:&error], @"旧记录不能授权已改目标");
        Require(![store disableRecord:record error:&error], @"旧记录不能重写已改授权");
        Require(![store removeRecord:record error:&error], @"坏目标不获清理权限");
        Require(![store installPreparedPlugin:plugin replacing:record error:&error], @"坏目标不获替换权限");
        Require(![store installPreparedPlugin:plugin replacing:nil error:NULL], @"坏目标不能作为新增空位");
        APPluginListing *listing = [store readListing:&error];
        if ([kind isEqual:@"source-changed"]) Require(listing.records.count == 1 && !listing.records.firstObject.isEnabled, @"未授权已改脚本仍保持停用，新摘要需重审");
        else Require(listing.records.count == 0 && listing.warnings.count == 1, @"坏记录保留并给出独立警告");
    }
}
static void InvalidAuthorization(NSString *work, APPreparedPlugin *plugin) {
    for (NSString *kind in @[@"numeric-on", @"string-on", @"schema-bool", @"schema-version", @"wrong-id", @"digest", @"missing", @"extra", @"duplicate", @"escaped-duplicate", @"cap-missing", @"cap-extra", @"cap-duplicate", @"cap-order", @"revision", @"disabled-with-grant", @"oversize", @"truncated", @"invalid-utf8", @"root-array", @"changed-code"]) {
        NSString *root = Child(work, [@"auth-" stringByAppendingString:kind]); Directory(root);
        APPluginStore *store = Store(root, YES); APPluginRecord *record = Install(store, plugin);
        NSError *error = nil;
        Require([store authorizeRecord:record reviewedDigest:record.reviewDigest capabilities:record.requestedCapabilities error:&error], @"建立已授权基准");
        record = Record(store, plugin.identifier);
        NSString *file = Child(Package(root, plugin.identifier), @"authorization.json");
        NSMutableDictionary *value = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:file] options:NSJSONReadingMutableContainers error:nil];
        if ([kind isEqual:@"numeric-on"]) value[@"enabled"] = @1;
        if ([kind isEqual:@"string-on"]) value[@"enabled"] = @"true";
        if ([kind isEqual:@"schema-bool"]) value[@"schemaVersion"] = @YES;
        if ([kind isEqual:@"schema-version"]) value[@"schemaVersion"] = @2;
        if ([kind isEqual:@"wrong-id"]) value[@"pluginID"] = @"other";
        if ([kind isEqual:@"digest"]) value[@"reviewDigest"] = @"old";
        if ([kind isEqual:@"missing"]) [value removeObjectForKey:@"enabled"];
        if ([kind isEqual:@"extra"]) value[@"ownerVerified"] = @YES;
        if ([kind isEqual:@"cap-missing"]) value[@"capabilities"] = @[];
        if ([kind isEqual:@"cap-extra"]) value[@"capabilities"] = @[@"tools.register", @"hooks.PreToolUse", @"exec"];
        if ([kind isEqual:@"cap-duplicate"]) value[@"capabilities"] = @[@"tools.register", @"hooks.PreToolUse", @"tools.register"];
        if ([kind isEqual:@"cap-order"]) value[@"capabilities"] = @[@"tools.register", @"hooks.PreToolUse"];
        if ([kind isEqual:@"revision"]) value[@"revision"] = @"not-a-revision";
        if ([kind isEqual:@"disabled-with-grant"]) value[@"enabled"] = @NO;
        NSData *bytes = JSON(value);
        if ([kind isEqual:@"duplicate"] || [kind isEqual:@"escaped-duplicate"]) {
            NSString *key = [kind isEqual:@"duplicate"] ? @"enabled" : @"\\u0065nabled";
            bytes = Bytes([NSString stringWithFormat:@"{\"%@\":false,%@", key, [TextJSON(value) substringFromIndex:1]]);
        }
        if ([kind isEqual:@"oversize"]) bytes = [NSMutableData dataWithLength:4097];
        if ([kind isEqual:@"truncated"]) bytes = Bytes(@"{");
        if ([kind isEqual:@"invalid-utf8"]) { const uint8_t raw[] = {0xff}; bytes = [NSData dataWithBytes:raw length:1]; }
        if ([kind isEqual:@"root-array"]) bytes = Bytes(@"[]");
        Save(file, bytes);
        if ([kind isEqual:@"changed-code"]) Save(Child(Package(root, plugin.identifier), @"backend.js"), Bytes(@"changed"));
        Require([store authorizedPluginForRecord:record error:&error] == nil && error, @"篡改授权或已授权脚本不返回执行输入");
        APPluginListing *listing = [store readListing:&error];
        if ([kind isEqual:@"changed-code"]) Require(listing.warnings.count == 1 && listing.records.count == 0, @"已启用脚本改变但旧摘要保留时整个条目拒绝");
        else Require(listing.records.count == 0 && listing.warnings.count == 1, @"授权文件严格拒绝未知、重复、缺失、错误类型及非规范集合");
        Require([NSFileManager.defaultManager fileExistsAtPath:file], @"无效授权文件原地保留");
    }
}
static void Roots(NSString *work, APPreparedPlugin *plugin) {
    NSString *root = Child(work, @"roots"); Directory(root);
    APPluginStore *store = Store(root, YES); APPluginRecord *record = Install(store, plugin);
    NSError *error = nil;
    int lock = open(Child(root, @"Plugins").fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    Require(lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) == 0, @"独立句柄占用存储锁");
    Require([store readListing:&error] == nil && error.code == APPluginStoreBusy, @"读操作也受目录锁保护");
    Require(![store removeRecord:record error:&error] && error.code == APPluginStoreBusy, @"并发写失败关闭");
    flock(lock, LOCK_UN); close(lock);
    Require(rename(Child(root, @"Plugins").fileSystemRepresentation, Child(root, @"Plugins-old").fileSystemRepresentation) == 0, @"更换存储根名字绑定");
    Directory(Child(root, @"Plugins"));
    Require(![store validateRecord:record error:&error] && error.code == APPluginStoreChanged, @"旧存储句柄拒绝换根");
    APPluginStore *newStore = Store(root, NO);
    Require(![newStore removeRecord:record error:&error], @"记录不能跨存储根移除");
    Require(Names(Child(root, @"Plugins-old")).count == 1 && Names(Child(root, @"Plugins")).count == 0, @"换根两侧均不清理");
    for (NSString *kind in @[@"root-link", @"root-writable", @"plugins-link", @"plugins-file", @"plugins-writable"]) {
        NSString *base = Child(work, kind);
        if ([kind isEqual:@"root-link"]) Require(symlink("roots", base.fileSystemRepresentation) == 0, @"数据根符号链接");
        else {
            Directory(base);
            if ([kind isEqual:@"root-writable"]) Require(chmod(base.fileSystemRepresentation, 0777) == 0, @"数据根外部可写");
            if ([kind isEqual:@"plugins-link"]) Require(symlink("../roots/Plugins", Child(base, @"Plugins").fileSystemRepresentation) == 0, @"插件根符号链接");
            if ([kind isEqual:@"plugins-file"]) Save(Child(base, @"Plugins"), Bytes(@"保留"));
            if ([kind isEqual:@"plugins-writable"]) { Directory(Child(base, @"Plugins")); Require(chmod(Child(base, @"Plugins").fileSystemRepresentation, 0777) == 0, @"插件根外部可写"); }
        }
        Require([[APPluginStore alloc] initWithDataRootURL:URL(base) createIfMissing:YES error:&error] == nil && error, @"不安全数据根或 Plugins 不能初始化");
    }
    NSString *syncRoot = Child(work, @"root-create-sync"); Directory(syncRoot);
    syncFailureIndex = 1;
    Require([[APPluginStore alloc] initWithDataRootURL:URL(syncRoot) createIfMissing:YES error:&error] == nil && error.code == APPluginStoreUncertain && syncFailureIndex == 0,
        @"新建根的父目录同步失败必须报告不确定，不能声称未创建");
    Require(Names(syncRoot).count == 1 && [Store(syncRoot, NO) readListing:&error].records.count == 0, @"父目录同步失败保留本次根供明确回读，不假装初始化成功");
    NSString *baseAside = Child(work, @"roots-moved");
    Require(rename(root.fileSystemRepresentation, baseAside.fileSystemRepresentation) == 0, @"更换数据根绑定"); Directory(root);
    Require([newStore readListing:&error] == nil && error, @"数据根换绑后旧对象拒绝读取");
}
static void Faults(NSString *work, APPreparedPlugin *plugin) {
    for (NSString *kind in @[@"write", @"file-sync", @"stage-sync", @"rename", @"post-sync", @"cleanup", @"race-update", @"race-remove", @"race-no-undo", @"published-change", @"pre-cleanup"]) {
        NSString *root = Child(work, [@"fault-" stringByAppendingString:kind]); Directory(root);
        APPluginStore *store = Store(root, YES); APPluginRecord *record = Install(store, plugin);
        NSError *error = nil;
        if ([kind isEqual:@"write"]) failWrite = YES;
        if ([kind isEqual:@"file-sync"]) syncFailureIndex = 2;
        if ([kind isEqual:@"stage-sync"]) syncFailureIndex = 4;
        if ([kind isEqual:@"rename"]) failRename = YES;
        if ([kind isEqual:@"post-sync"]) syncFailureIndex = 5;
        if ([kind isEqual:@"cleanup"]) failUnlink = YES;
        if ([kind hasPrefix:@"race-"]) raceRename = YES;
        if ([kind isEqual:@"race-no-undo"]) failUndo = YES;
        if ([kind isEqual:@"published-change"]) corruptPublished = YES;
        if ([kind isEqual:@"pre-cleanup"]) { failWrite = YES; failUnlink = YES; }
        BOOL result = [kind isEqual:@"race-remove"] ? [store removeRecord:record error:&error] : [store installPreparedPlugin:plugin replacing:record error:&error];
        Failure(result, error, @"注入故障不能报告事务成功");
        Require(!failWrite && !failRename && !failUnlink && !raceRename && !failUndo && !corruptPublished && syncFailureIndex == 0, @"故障边界确实命中而非夹具未使用");
        if ([@[@"post-sync", @"cleanup", @"race-no-undo", @"published-change"] containsObject:kind])
            Require(error.code == APPluginStoreUncertain, @"发布后失败明确报告结果不确定");
        else if ([kind hasPrefix:@"race-"]) Require(error.code == APPluginStoreChanged, @"未知目标安全恢复后报告目标已改变");
        else Require(error.code == APPluginStoreWriteFailed || error.code == APPluginStoreChanged, @"发布前失败不声称新内容已发布");
        if ([@[@"write", @"file-sync", @"stage-sync", @"rename", @"pre-cleanup"] containsObject:kind])
            Require([store validateRecord:record error:NULL], @"发布前失败保留原记录和授权");
        if ([kind hasPrefix:@"race-"]) {
            NSString *plugins = Child(root, @"Plugins");
            BOOL marker = NO;
            for (NSString *name in Names(plugins)) if ([NSFileManager.defaultManager fileExistsAtPath:Child(Child(plugins, name), @"keep.txt")]) marker = YES;
            Require(marker && [NSFileManager.defaultManager fileExistsAtPath:Child(plugins, @"intruder-original")], @"竞态换入的未知目录与原目录都保留");
        }
        if ([@[@"write", @"file-sync", @"stage-sync", @"rename"] containsObject:kind])
            Require(Names(Child(root, @"Plugins")).count == 1, @"只清理本次身份未变的失败暂存");
        if ([kind isEqual:@"pre-cleanup"] || [kind isEqual:@"cleanup"]) Require([store readListing:NULL].warnings.count > 0, @"未完成清理保留为可见警告，不扫旧暂存");
    }
}
static void AuthorizationFaults(NSString *work, APPreparedPlugin *plugin) {
    for (NSString *operation in @[@"authorize", @"disable", @"remove"]) {
        for (NSString *phase in @[@"before", @"after"]) {
            NSString *root = Child(work, [NSString stringWithFormat:@"transition-%@-%@", operation, phase]); Directory(root);
            APPluginStore *store = Store(root, YES); APPluginRecord *record = Install(store, plugin);
            NSError *error = nil;
            if (![operation isEqual:@"authorize"]) {
                Require([store authorizeRecord:record reviewedDigest:record.reviewDigest capabilities:record.requestedCapabilities error:&error], @"建立停用或移除前的授权记录");
                record = Record(store, plugin.identifier);
            }
            if ([phase isEqual:@"before"]) {
                if ([operation isEqual:@"remove"]) failRename = YES;
                else failWrite = YES;
            } else {
                if ([operation isEqual:@"remove"]) syncFailureIndex = 1;
                else syncFailureIndex = 5;
            }
            BOOL result;
            if ([operation isEqual:@"authorize"]) result = [store authorizeRecord:record reviewedDigest:record.reviewDigest capabilities:record.requestedCapabilities error:&error];
            else if ([operation isEqual:@"disable"]) result = [store disableRecord:record error:&error];
            else result = [store removeRecord:record error:&error];
            Failure(result, error, @"授权、停用或移除的失败不能当成成功");
            Require(!failWrite && !failRename && syncFailureIndex == 0, @"授权转换故障确实命中");
            if ([phase isEqual:@"before"]) {
                Require(error.code != APPluginStoreUncertain && [store validateRecord:record error:NULL], @"发布前故障仍保持旧修订");
                APPluginRecord *current = Record(store, plugin.identifier);
                Require(current.isEnabled == ![operation isEqual:@"authorize"], @"失败授权不启用，失败停用不能谎称磁盘已撤销");
            } else {
                Require(error.code == APPluginStoreUncertain && ![store validateRecord:record error:NULL], @"发布后失败必须回读新状态，不复用旧快照");
                if ([operation isEqual:@"remove"]) Require([store snapshotForIdentifier:plugin.identifier error:&error] == nil && !error, @"移除后同步失败可能已无公开记录");
                else Require(Record(store, plugin.identifier).isEnabled == [operation isEqual:@"authorize"], @"同步失败时授权或停用可能已发布，不能猜测为旧状态");
            }
        }
    }
    NSString *root = Child(work, @"capability-update"); Directory(root);
    APPluginStore *store = Store(root, YES); APPluginRecord *record = Install(store, plugin); NSError *error = nil;
    Require([store authorizeRecord:record reviewedDigest:record.reviewDigest capabilities:record.requestedCapabilities error:&error], @"能力变化前明确授权");
    record = Record(store, plugin.identifier);
    NSDictionary *manifest = @{@"schemaVersion": @1, @"id": plugin.identifier, @"name": @"能力已变", @"version": @"1.0",
        @"contributes": @{@"hooks": @[@"AfterTurn"]}, @"permissions": @[@"hooks.AfterTurn"]};
    APPreparedPlugin *changed = APPreparePlugin(TextJSON(manifest), [plugin ap_entrySource], &error);
    Require(changed && [store installPreparedPlugin:changed replacing:record error:&error], @"同版本不同能力必须明确更新");
    APPluginRecord *current = Record(store, plugin.identifier);
    Require(!current.isEnabled && ![current.reviewDigest isEqual:record.reviewDigest] && ![current.requestedCapabilities isEqual:record.requestedCapabilities], @"版本相同也不继承摘要和能力授权");
    Require(![store authorizeRecord:current reviewedDigest:current.reviewDigest capabilities:record.requestedCapabilities error:&error], @"新摘要不能搭配旧能力集授权");
}
static void Budget(NSString *work, APPreparedPlugin *plugin) {
    NSString *root = Child(work, @"budget"); Directory(root);
    APPluginStore *store = Store(root, YES); Install(store, plugin);
    NSString *plugins = Child(root, @"Plugins");
    for (unsigned i = 1; i < 64; i++) Save(Child(plugins, [NSString stringWithFormat:@"unknown-%u", i]), Bytes(@"保留"));
    NSError *error = nil;
    Require(![store installPreparedPlugin:Plugin(@"another", @"") replacing:nil error:&error] && error.code == APPluginStoreLimit, @"无效条目也占新增预算，不为腾空间删除");
    Require([store readListing:&error].records.count == 1 && [store readListing:&error].warnings.count == 63, @"达到新增预算仍可读取有效插件及逐项警告");
    for (unsigned i = 64; i <= 128; i++) Save(Child(plugins, [NSString stringWithFormat:@"unknown-%u", i]), Bytes(@"保留"));
    Require([store readListing:&error] == nil && error.code == APPluginStoreLimit && Names(plugins).count == 129, @"遍历超限报错，不返回可覆盖磁盘的假空状态");
}
int main(int argc, char **argv) {
    @autoreleasepool {
        Require(argc == 2, @"须传本次临时夹具根");
        NSString *work = [NSString stringWithUTF8String:argv[1]]; Directory(work);
        APPreparedPlugin *plugin = Plugin(@"com.xyzl.fixture", @"");
        Basic(work, plugin); Sources(work, plugin); PanelPackages(work); InvalidTargets(work, plugin); InvalidAuthorization(work, plugin);
        Roots(work, plugin); Faults(work, plugin); AuthorizationFaults(work, plugin); Budget(work, plugin);
        printf("插件存储与授权 %u 项断言通过；未执行 JS 或启动生产宿主。\n", checks);
    }
    return 0;
}
