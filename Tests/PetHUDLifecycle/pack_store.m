// 只在项目临时目录运行；不访问真实偏好、角色目录、窗口或系统服务。
#import "LPPetPackStore.h"
#import "LPPetPackInternal.h"
#import "LPAssets.h"
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <stdio.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

static unsigned checks;
static BOOL failWrite, failSync, failUnlink, replaceOnRename, failRename, interruptWrite;
static unsigned syncFailureIndex;
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "角色包事务回归失败：%s\n", message.UTF8String); exit(1); }
}
static NSURL *URL(NSString *path) { return [NSURL fileURLWithPath:path isDirectory:YES]; }
static void Directory(NSString *path) { Require(mkdir(path.fileSystemRepresentation, 0700) == 0, @"创建隔离目录"); }
static NSArray *NamesAt(NSString *path) { return [[NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil] sortedArrayUsingSelector:@selector(compare:)]; }
static void Save(NSString *path, NSData *bytes) { Require([bytes writeToFile:path atomically:NO], @"写入隔离文件"); }
static LPPreparedPetPack *Variant(LPPreparedPetPack *pack, NSString *identifier, NSString *name) {
    NSMutableDictionary *json = [NSJSONSerialization JSONObjectWithData:pack.files[@"manifest.json"] options:NSJSONReadingMutableContainers error:nil];
    json[@"id"] = identifier; json[@"name"] = name; json[@"localizedNames"] = @{@"zh-Hans": name};
    NSMutableDictionary *files = pack.files.mutableCopy;
    files[@"manifest.json"] = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
    NSError *error = nil;
    NSData *zip = LPPackWriteZIP(files, &error);
    LPPreparedPetPack *result = LPPreparePetPackZIPData(zip, &error);
    Require(result != nil && error == nil, @"生成不同标识和清单的有效角色");
    return result;
}
int LPPetTestRename(int fromFD, const char *from, int toFD, const char *to, unsigned int flags) {
    if (failRename) { failRename = NO; errno = EIO; return -1; }
    if (replaceOnRename) {
        replaceOnRename = NO;
        const char *target = flags == RENAME_SWAP ? to : from;
        Require(renameat(toFD, target, toFD, "intruder-original") == 0, @"最后一刻移走目标");
        Require(mkdirat(toFD, target, 0700) == 0, @"最后一刻换入未授权目录");
        int parent = openat(toFD, target, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        int file = openat(parent, "keep.txt", O_WRONLY | O_CREAT | O_EXCL, 0600);
        Require(file >= 0 && write(file, "outside", 7) == 7, @"写入不可删除的竞态标记");
        close(file); close(parent);
    }
    return renameatx_np(fromFD, from, toFD, to, flags);
}
int LPPetTestSync(int fd) {
    if (failSync || (syncFailureIndex && --syncFailureIndex == 0)) { failSync = NO; errno = ENOSPC; return -1; }
    return fsync(fd);
}
ssize_t LPPetTestWrite(int fd, const void *bytes, size_t length) {
    if (failWrite) { failWrite = NO; errno = ENOSPC; return -1; }
    if (interruptWrite) { interruptWrite = NO; errno = EINTR; return -1; }
    // 强制短写，确保生产循环不将一次写入当作完成。
    return write(fd, bytes, MIN(length, (size_t)11));
}
int LPPetTestUnlink(int parent, const char *name, int flags) {
    if (failUnlink) { failUnlink = NO; errno = EACCES; return -1; }
    return unlinkat(parent, name, flags);
}
static LPPetPackStore *Store(NSString *root, BOOL create) {
    NSError *error = nil;
    LPPetPackStore *store = [[LPPetPackStore alloc] initWithDataRootURL:URL(root) createIfMissing:create error:&error];
    Require(store != nil && error == nil, @"打开安全存储");
    return store;
}
static LPPetPackRecord *Record(LPPetPackStore *store, NSString *identifier) {
    NSError *error = nil;
    LPPetPackRecord *record = [store snapshotForIdentifier:identifier error:&error];
    Require(record != nil && error == nil, @"读取角色的确认快照");
    return record;
}
static void Failure(BOOL value, NSError *error, NSString *message) {
    Require(!value && [error.domain isEqualToString:LPPetPackErrorDomain] && error.localizedDescription.length > 0, message);
}
static void Basic(NSString *work, LPPreparedPetPack *original) {
    NSString *root = [work stringByAppendingPathComponent:@"basic"]; Directory(root);
    LPPetPackStore *empty = Store(root, NO);
    Require([empty readListing:nil].records.count == 0 && NamesAt(root).count == 0, @"只读缺失目录不创建 Pets");
    NSError *error = nil;
    Require([empty snapshotForIdentifier:original.identifier error:&error] == nil && error == nil, @"不存在返回无错误空位");
    LPPetPackStore *store = Store(root, YES);
    Require([empty readListing:&error] == nil && error.code == LPPetPackChangedTarget, @"旧的缺失目录句柄不悄悄接纳新目录");
    interruptWrite = YES;
    Require([store installPreparedPack:original replacing:nil error:&error] && error == nil, @"短写与 EINTR 后完整导入");
    LPPetPackListing *listing = [store readListing:&error];
    Require(listing.records.count == 1 && listing.warnings.count == 0 && error == nil, @"列表含一份已校验角色");
    LPPetPackRecord *first = Record(store, original.identifier);
    Require(first.totalBytes == original.totalBytes && [first.identifier isEqualToString:original.identifier], @"列表不丢清单与大小");
    Require([store validateRecord:first error:&error], @"当前快照可选择");
    NSString *revision = LPExternalAvatarRevision([root stringByAppendingPathComponent:@"Pets"], original.identifier);
    Require(revision.length > 0 && [revision isEqualToString:LPExternalAvatarRevision([root stringByAppendingPathComponent:@"Pets"], original.identifier)], @"未改变目录的轻量外观版本稳定");
    BOOL result = [store installPreparedPack:original replacing:nil error:&error]; Failure(result, error, @"不确认不能覆盖");
    LPPreparedPetPack *next = Variant(original, original.identifier, @"新角色");
    Require([store installPreparedPack:next replacing:first error:&error] && error == nil, @"原子替换已确认版本");
    Require(![revision isEqualToString:LPExternalAvatarRevision([root stringByAppendingPathComponent:@"Pets"], original.identifier)], @"同 ID 原子替换改变外观版本，可由 HUD 心跳发现");
    Require(NamesAt([root stringByAppendingPathComponent:@"Pets"]).count == 1, @"替换清理本次旧角色，不残留事务目录");
    result = [store removeRecord:first error:&error]; Failure(result, error, @"旧快照不能删除新版本");
    LPPetPackRecord *current = Record(store, original.identifier);
    Require([current.displayName isEqualToString:@"新角色"], @"替换回读新清单");
    NSString *temporary = [work stringByAppendingPathComponent:@"exports"]; Directory(temporary);
    LPTemporaryPetPackExport *export = [store exportRecord:current temporaryRoot:URL(temporary) error:&error];
    Require(export != nil && error == nil, @"导出固定快照到独立临时目录");
    LPPreparedPetPack *roundTrip = LPPreparePetPackAtURL(export.fileURL, &error);
    Require([roundTrip.files isEqualToDictionary:next.files], @"导出 ZIP 保留全部清单和图像原字节");
    Require([export finish] && [export finish] && NamesAt(temporary).count == 0, @"取消或完成分享均可幂等清理");
    Require([store removeRecord:current error:&error] && error == nil, @"移除已确认角色");
    Require(LPExternalAvatarRevision([root stringByAppendingPathComponent:@"Pets"], original.identifier) == nil &&
        LPExternalAvatarRevision([root stringByAppendingPathComponent:@"Pets"], @"builtin.cat") == nil, @"已移除或内置角色没有外部目录版本");
    Require([store readListing:nil].records.count == 0 && NamesAt([root stringByAppendingPathComponent:@"Pets"]).count == 0, @"移除不留下公开角色或事务目录");
    // 读取损坏条目不能删除它，也不能让其他有效角色消失。
    Require([store installPreparedPack:original replacing:nil error:&error], @"重新导入测试角色");
    NSString *pets = [root stringByAppendingPathComponent:@"Pets"];
    Save([pets stringByAppendingPathComponent:@"broken"], [@"preserve" dataUsingEncoding:NSUTF8StringEncoding]);
    Directory([pets stringByAppendingPathComponent:@".txn-old"]);
    listing = [store readListing:&error];
    Require(listing.records.count == 1 && listing.warnings.count == 2 && NamesAt(pets).count == 3, @"坏条目和历史暂存留在原处，有效角色仍列出");
    NSString *sheet = [[pets stringByAppendingPathComponent:original.identifier] stringByAppendingPathComponent:@"sheet.png"];
    current = Record(store, original.identifier);
    Save(sheet, original.files[@"sheet.png"]);
    result = [store validateRecord:current error:&error]; Failure(result, error, @"相同字节重写也使确认快照失效");
    current = Record(store, original.identifier);
    result = [store removeRecord:current error:&error]; Require(result, @"新快照可移除重写角色");
}
static void TargetRejection(NSString *work, LPPreparedPetPack *pack) {
    for (NSString *kind in @[@"link", @"fifo", @"nested", @"hardlink", @"alias", @"writable"]) {
        NSString *root = [work stringByAppendingPathComponent:kind]; Directory(root);
        LPPetPackStore *store = Store(root, YES);
        NSError *error = nil;
        Require([store installPreparedPack:pack replacing:nil error:&error], @"建立攻击分支基准");
        LPPetPackRecord *record = Record(store, pack.identifier);
        NSString *pets = [root stringByAppendingPathComponent:@"Pets"];
        NSString *directory = [pets stringByAppendingPathComponent:pack.identifier];
        NSString *sheet = [directory stringByAppendingPathComponent:@"sheet.png"];
        if ([kind isEqualToString:@"alias"]) {
            Require(rename(directory.fileSystemRepresentation, [pets stringByAppendingPathComponent:pack.identifier.uppercaseString].fileSystemRepresentation) == 0, @"构造大小写别名");
        } else if ([kind isEqualToString:@"writable"]) {
            Require(chmod(directory.fileSystemRepresentation, 0777) == 0, @"构造外部可写目录");
        } else {
            Require(unlink(sheet.fileSystemRepresentation) == 0, @"替换测试资产");
            if ([kind isEqualToString:@"link"]) Require(symlink("../../outside", sheet.fileSystemRepresentation) == 0, @"资产符号链接");
            if ([kind isEqualToString:@"fifo"]) Require(mkfifo(sheet.fileSystemRepresentation, 0600) == 0, @"资产 FIFO");
            if ([kind isEqualToString:@"nested"]) Directory(sheet);
            if ([kind isEqualToString:@"hardlink"]) {
                NSString *outside = [root stringByAppendingPathComponent:@"outside"];
                Save(outside, pack.files[@"sheet.png"]);
                Require(link(outside.fileSystemRepresentation, sheet.fileSystemRepresentation) == 0, @"资产多硬链接");
            }
        }
        BOOL result = [store removeRecord:record error:&error]; Failure(result, error, @"目标修改后不可移除");
        result = [store installPreparedPack:pack replacing:record error:&error]; Failure(result, error, @"目标修改后不可替换");
        LPPetPackListing *listing = [store readListing:&error];
        Require(listing != nil && listing.records.count == 0 && listing.warnings.count > 0, @"损坏目标逐条警告并保留");
        result = [store installPreparedPack:pack replacing:nil error:&error]; Failure(result, error, @"损坏或别名目标不被当作空位");
    }
}
static void RootAndLock(NSString *work, LPPreparedPetPack *pack) {
    NSString *root = [work stringByAppendingPathComponent:@"root"]; Directory(root);
    LPPetPackStore *store = Store(root, YES);
    NSError *error = nil;
    Require([store installPreparedPack:pack replacing:nil error:&error], @"建立根替换基准");
    LPPetPackRecord *record = Record(store, pack.identifier);
    NSString *pets = [root stringByAppendingPathComponent:@"Pets"];
    int fd = open(pets.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    Require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, @"另一句柄占用目录锁");
    BOOL result = [store removeRecord:record error:&error]; Failure(result, error, @"并发写锁失败关闭");
    Require(error.code == LPPetPackStoreBusy, @"忙状态明确区分");
    flock(fd, LOCK_UN); close(fd);
    NSString *aside = [root stringByAppendingPathComponent:@"Pets-old"];
    Require(rename(pets.fileSystemRepresentation, aside.fileSystemRepresentation) == 0, @"替换 Pets 根"); Directory(pets);
    result = [store removeRecord:record error:&error]; Failure(result, error, @"Pets 名字换绑拒绝");
    Require(NamesAt(aside).count == 1 && NamesAt(pets).count == 0, @"换绑后两侧均未清理");
    LPPetPackStore *newStore = Store(root, NO);
    result = [newStore removeRecord:record error:&error]; Failure(result, error, @"旧记录不能跨存储根授权");
    NSString *alias = [work stringByAppendingPathComponent:@"root-link"];
    Require(symlink(root.lastPathComponent.UTF8String, alias.fileSystemRepresentation) == 0, @"构造数据根链接");
    Require([[LPPetPackStore alloc] initWithDataRootURL:URL(alias) createIfMissing:YES error:&error] == nil && error != nil, @"不跟随数据根符号链接");
    NSString *bad = [work stringByAppendingPathComponent:@"pets-link"]; Directory(bad);
    Require(symlink(root.UTF8String, [bad stringByAppendingPathComponent:@"Pets"].fileSystemRepresentation) == 0, @"构造 Pets 链接");
    Require([[LPPetPackStore alloc] initWithDataRootURL:URL(bad) createIfMissing:YES error:&error] == nil && error != nil, @"不跟随 Pets 符号链接");
}
static void InjectedFailures(NSString *work, LPPreparedPetPack *pack) {
    for (NSString *kind in @[@"write-fail", @"sync-fail", @"rename-fail", @"remove-race", @"replace-race", @"cleanup-fail", @"remove-cleanup-fail", @"publish-sync-fail"]) {
        NSString *root = [work stringByAppendingPathComponent:kind]; Directory(root);
        LPPetPackStore *store = Store(root, YES);
        NSError *error = nil;
        Require([store installPreparedPack:pack replacing:nil error:&error], @"建立失败分支基准");
        LPPetPackRecord *record = Record(store, pack.identifier);
        failWrite = [kind isEqualToString:@"write-fail"]; failSync = [kind isEqualToString:@"sync-fail"];
        failRename = [kind isEqualToString:@"rename-fail"]; failUnlink = [kind isEqualToString:@"cleanup-fail"];
        replaceOnRename = [kind hasSuffix:@"-race"];
        syncFailureIndex = [kind isEqualToString:@"publish-sync-fail"] ? 4 : 0;
        BOOL removing = [kind isEqualToString:@"remove-race"] || [kind isEqualToString:@"remove-cleanup-fail"];
        if ([kind isEqualToString:@"remove-cleanup-fail"]) failUnlink = YES;
        BOOL result = removing ? [store removeRecord:record error:&error] : [store installPreparedPack:pack replacing:record error:&error];
        Failure(result, error, @"注入失败或最后一刻替换不得假报成功");
        NSString *pets = [root stringByAppendingPathComponent:@"Pets"];
        if ([kind hasSuffix:@"-race"]) {
            Require([[NSString stringWithContentsOfFile:[[pets stringByAppendingPathComponent:pack.identifier] stringByAppendingPathComponent:@"keep.txt"] encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"outside"], @"竞态换入目录被恢复，未知文件未删除");
            Require([NamesAt(pets) containsObject:@"intruder-original"], @"竞态移走的原角色仍保留");
        } else if ([kind isEqualToString:@"cleanup-fail"]) {
            Require(error.code == LPPetPackCommitUncertain && NamesAt(pets).count == 2, @"发布后清理失败明确报不确定并保留旧副本");
        } else if ([kind isEqualToString:@"remove-cleanup-fail"]) {
            Require(error.code == LPPetPackCommitUncertain && NamesAt(pets).count == 1 && ![NamesAt(pets) containsObject:pack.identifier], @"移除后清理失败保留隐藏副本，不假报原角色仍公开存在");
        } else if ([kind isEqualToString:@"publish-sync-fail"]) {
            Require(error.code == LPPetPackCommitUncertain && NamesAt(pets).count == 1 && [store readListing:nil].records.count == 1, @"发布后 fsync 失败不谎称原文件未变");
        } else {
            Require([store validateRecord:record error:&error] && NamesAt(pets).count == 1, @"发布前失败清理本次暂存且保留原角色");
        }
    }
}
static void ExportTampering(NSString *work, LPPreparedPetPack *pack) {
    NSString *root = [work stringByAppendingPathComponent:@"export-store"]; Directory(root);
    NSString *temp = [work stringByAppendingPathComponent:@"export-temp"]; Directory(temp);
    LPPetPackStore *store = Store(root, YES);
    Require([store installPreparedPack:pack replacing:nil error:nil], @"导出攻击基准");
    LPPetPackRecord *record = Record(store, pack.identifier);
    LPTemporaryPetPackExport *export = [store exportRecord:record temporaryRoot:URL(temp) error:nil];
    Require(export != nil, @"生成待干预导出");
    NSString *directory = export.fileURL.URLByDeletingLastPathComponent.path;
    NSString *keep = [directory stringByAppendingPathComponent:@"keep.txt"];
    Save(keep, [@"unknown" dataUsingEncoding:NSUTF8StringEncoding]);
    Require(![export finish] && [NSFileManager.defaultManager fileExistsAtPath:keep] && [NSFileManager.defaultManager fileExistsAtPath:export.fileURL.path], @"未知条目阻止整个清理，不递归删除");
    Require(unlink(keep.fileSystemRepresentation) == 0 && [export finish], @"未知条目移开后可安全清理");
    export = [store exportRecord:record temporaryRoot:URL(temp) error:nil];
    Require(export != nil, @"生成第二份导出");
    NSData *original = [NSData dataWithContentsOfURL:export.fileURL];
    Save(export.fileURL.path, original);
    Require(![export finish] && [NSFileManager.defaultManager fileExistsAtPath:export.fileURL.path], @"同字节重写的分享文件也不擅自删除");
}
static void FrozenAndBudgets(NSString *work, LPPreparedPetPack *pack) {
    NSString *root = [work stringByAppendingPathComponent:@"frozen-store"]; Directory(root);
    NSString *source = [work stringByAppendingPathComponent:@"frozen-source"]; Directory(source);
    for (NSString *name in pack.files) Save([source stringByAppendingPathComponent:name], pack.files[name]);
    NSError *error = nil;
    LPPreparedPetPack *prepared = LPPreparePetPackAtURL(URL(source), &error);
    Require(prepared != nil && error == nil, @"确认前固定本地目录的字节");
    Save([source stringByAppendingPathComponent:@"manifest.json"], [@"{}" dataUsingEncoding:NSUTF8StringEncoding]);
    Save([source stringByAppendingPathComponent:@"sheet.png"], [@"changed" dataUsingEncoding:NSUTF8StringEncoding]);
    LPPetPackStore *store = Store(root, YES);
    Require([store installPreparedPack:prepared replacing:nil error:&error], @"确认后来源被覆盖仍只安装固定字节");
    LPPreparedPetPack *installed = LPPreparePetPackAtURL(URL([[root stringByAppendingPathComponent:@"Pets"] stringByAppendingPathComponent:pack.identifier]), &error);
    Require([installed.files isEqualToDictionary:pack.files], @"实际落盘逐文件原字节一致");
    for (NSString *reserved in @[@"builtin.cat", @"BuIlTiN.custom", @"../escape", @".txn-x", @"_internal"]) {
        Require([store snapshotForIdentifier:reserved error:&error] == nil && error != nil, @"保留或危险标识不成为写入目标");
    }
    NSString *pets = [root stringByAppendingPathComponent:@"Pets"];
    for (unsigned index = 1; index < 64; index++) Directory([pets stringByAppendingPathComponent:[NSString stringWithFormat:@"unknown-%u", index]]);
    LPPreparedPetPack *next = Variant(pack, @"xyzl.another", @"另一个角色");
    BOOL result = [store installPreparedPack:next replacing:nil error:&error];
    Failure(result, error, @"新增数量预算在暂存前检查");
    Require(error.code == LPPetPackLimitExceeded && NamesAt(pets).count == 64, @"数量上限拒绝不产生暂存残留");
    LPPetPackListing *listing = [store readListing:&error];
    Require(listing.records.count == 1 && listing.warnings.count == 63, @"数量预算中坏记录仍各自保留");
    for (unsigned index = 64; index < 129; index++) Directory([pets stringByAppendingPathComponent:[NSString stringWithFormat:@"unknown-%u", index]]);
    Require([store readListing:&error] == nil && error.code == LPPetPackLimitExceeded && NamesAt(pets).count == 129, @"遍历上限失败不清空磁盘条目");
}
static void DataRootRebinding(NSString *work, LPPreparedPetPack *pack) {
    NSString *root = [work stringByAppendingPathComponent:@"binding"]; Directory(root);
    NSString *aside = [work stringByAppendingPathComponent:@"binding-old"];
    LPPetPackStore *store = Store(root, YES);
    Require([store installPreparedPack:pack replacing:nil error:nil], @"建立数据根换绑基准");
    LPPetPackRecord *record = Record(store, pack.identifier);
    Require(rename(root.fileSystemRepresentation, aside.fileSystemRepresentation) == 0, @"移动原数据根"); Directory(root);
    NSError *error = nil;
    BOOL result = [store installPreparedPack:pack replacing:record error:&error]; Failure(result, error, @"根路径换绑后冻结事务拒绝");
    Require([store readListing:&error] == nil && error.code == LPPetPackChangedTarget, @"旧根读取也必须失败关闭");
    Require(NamesAt(root).count == 0 && NamesAt([aside stringByAppendingPathComponent:@"Pets"]).count == 1, @"旧根和新根均不受写入影响");
    Require(chmod(root.fileSystemRepresentation, 0777) == 0, @"构造不安全数据根");
    Require([[LPPetPackStore alloc] initWithDataRootURL:URL(root) createIfMissing:YES error:&error] == nil && error != nil, @"外部可写数据根不能建立存储");
}
int main(int argc, char **argv) {
    @autoreleasepool {
        Require(argc == 3, @"指定项目内工作目录及独立 ZIP 夹具");
        NSString *work = [NSString stringWithUTF8String:argv[1]];
        NSError *error = nil;
        LPPreparedPetPack *pack = LPPreparePetPackAtURL([NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]], &error);
        Require(pack != nil && error == nil, @"读取标准 ZIP 基准");
        Basic(work, pack); TargetRejection(work, pack); RootAndLock(work, pack);
        InjectedFailures(work, pack); ExportTampering(work, pack);
        FrozenAndBudgets(work, pack); DataRootRebinding(work, pack);
        printf("角色包原生事务：%u 项断言通过；仅项目内夹具，未访问真实偏好或启动 HUD。\n", checks);
    }
    return 0;
}
