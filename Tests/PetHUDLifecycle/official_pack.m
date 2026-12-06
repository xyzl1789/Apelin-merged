// 仅在项目临时目录使用合成字节，不访问真实角色／偏好，不启动 HUD。
#import "LPOfficialPetPackStore.h"
#import "LPPetPackInternal.h"
#import <errno.h>
#import <fcntl.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

static unsigned checks;
static BOOL failWrite, failSync, failRename, failUnlink, interruptWrite, raceRename;
static unsigned syncFailureIndex;
static void Require(BOOL value, NSString *message) {
    checks++;
    if (!value) { fprintf(stderr, "官方角色覆盖回归失败：%s\n", message.UTF8String); exit(1); }
}
static NSURL *URL(NSString *path) { return [NSURL fileURLWithPath:path isDirectory:YES]; }
static void Directory(NSString *path) { Require(mkdir(path.fileSystemRepresentation, 0700) == 0, @"创建隔离目录"); }
static NSArray *Names(NSString *path) { return [[NSFileManager.defaultManager contentsOfDirectoryAtPath:path error:nil] sortedArrayUsingSelector:@selector(compare:)]; }
static void Save(NSString *path, NSData *bytes) { Require([bytes writeToFile:path atomically:NO], @"写入隔离夹具"); }
static void Failure(BOOL result, NSError *error, NSString *message) {
    Require(!result && [error.domain isEqualToString:LPPetPackErrorDomain] && error.localizedDescription.length, message);
}
int LPPetTestRename(int fromFD, const char *from, int toFD, const char *to, unsigned int flags) {
    if (failRename) { failRename = NO; errno = EIO; return -1; }
    if (raceRename) {
        raceRename = NO;
        const char *target = flags == RENAME_SWAP ? to : from;
        Require(renameat(toFD, target, toFD, "intruder-original") == 0, @"最后瞬间移走已审核目标");
        Require(mkdirat(toFD, target, 0700) == 0, @"最后瞬间放入未审核目录");
        int fd = openat(toFD, target, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
        int file = openat(fd, "keep.txt", O_WRONLY | O_CREAT | O_EXCL, 0600);
        Require(file >= 0 && write(file, "preserve", 8) == 8, @"标记不可删除的竞态目标");
        close(file); close(fd);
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
    return write(fd, bytes, MIN(length, (size_t)7));
}
int LPPetTestUnlink(int fd, const char *name, int flags) {
    if (failUnlink) { failUnlink = NO; errno = EACCES; return -1; }
    return unlinkat(fd, name, flags);
}
static NSData *Archive(LPPreparedPetPack *seed, NSString *identifier, NSString *version, NSDictionary *extra) {
    NSMutableDictionary *manifest = [NSJSONSerialization JSONObjectWithData:seed.files[@"manifest.json"] options:NSJSONReadingMutableContainers error:nil];
    manifest[@"id"] = identifier; manifest[@"version"] = version;
    [manifest addEntriesFromDictionary:extra ?: @{}];
    NSMutableDictionary *files = seed.files.mutableCopy;
    files[@"manifest.json"] = [NSJSONSerialization dataWithJSONObject:manifest options:0 error:nil];
    NSData *zip = LPPackWriteZIP(files, nil);
    Require(zip != nil, @"生成固定测试归档");
    return zip;
}
static LPPreparedPetPack *Official(LPPreparedPetPack *seed, NSString *identifier, NSString *version) {
    NSError *error = nil;
    LPPreparedPetPack *result = LPPrepareOfficialPetPackZIPData(Archive(seed, identifier, version, nil), &error);
    Require(result && result.officialOverride && !error, @"明确原生官方入口准备内置覆盖");
    return result;
}
static LPOfficialPetPackStore *Store(NSString *root, BOOL create) {
    NSError *error = nil;
    LPOfficialPetPackStore *result = [[LPOfficialPetPackStore alloc] initWithDataRootURL:URL(root) createIfMissing:create error:&error];
    Require(result && !error, @"打开官方覆盖存储");
    return result;
}
static LPPetPackRecord *Snapshot(LPOfficialPetPackStore *store, NSString *identifier) {
    NSError *error = nil;
    LPPetPackRecord *record = [store snapshotForIdentifier:identifier error:&error];
    Require(record && record.officialOverride && !error, @"读取官方审核快照");
    return record;
}
static NSString *PackPath(NSString *root, NSString *identifier) { return [[root stringByAppendingPathComponent:@"OfficialPets"] stringByAppendingPathComponent:identifier]; }
static void EntryBoundaries(NSString *work, NSString *fixtures, LPPreparedPetPack *seed) {
    NSError *error = nil;
    for (NSString *identifier in @[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"]) {
        NSData *zip = Archive(seed, identifier, @"1.0", nil);
        Require(LPIsOfficialPetIdentifier(identifier), @"精确有限官方映射");
        Require(LPPreparePetPackZIPData(zip, &error) == nil && error.code == LPPetPackInvalidManifest, @"普通内存导入仍拒绝内置 ID");
        LPPreparedPetPack *prepared = LPPrepareOfficialPetPackZIPData(zip, &error);
        Require(prepared && prepared.officialOverride && !error, @"四种官方内置归档通过");
        NSString *path = [work stringByAppendingPathComponent:[identifier stringByAppendingString:@".zip"]]; Save(path, zip);
        Require(LPPreparePetPackAtURL([NSURL fileURLWithPath:path], &error) == nil && error != nil, @"本地ZIP不能伪装官方入口");
        NSString *directory = [work stringByAppendingPathComponent:identifier]; Directory(directory);
        for (NSString *name in prepared.files) Save([directory stringByAppendingPathComponent:name], prepared.files[name]);
        Require(LPPreparePetPackAtURL(URL(directory), &error) == nil && error != nil, @"本地目录不能伪装官方入口");
        NSMutableData *mutable = zip.mutableCopy;
        LPPreparedPetPack *frozen = LPPrepareOfficialPetPackZIPData(mutable, &error);
        memset(mutable.mutableBytes, 0, mutable.length);
        Require([frozen.files isEqualToDictionary:prepared.files], @"确认后下载缓冲变化不改变准备字节");
    }
    for (NSString *identifier in @[@"builtin.unknown", @"Builtin.cat", @"builtin.CAT", @"xyzl.test", @"../builtin.cat", @"builtin.cat.extra"]) {
        Require(!LPIsOfficialPetIdentifier(identifier), @"未知或别名不在原生官方映射");
        Require(LPPrepareOfficialPetPackZIPData(Archive(seed, identifier, @"1", nil), &error) == nil && error != nil, @"专用入口也拒绝未知及外部 ID");
    }
    for (NSString *identifier in @[@"builtin.cat", @"xyzl.test"]) {
        NSData *zip = Archive(seed, identifier, @"1", @{@"official": @YES});
        Require(!LPPrepareOfficialPetPackZIPData(zip, &error) && error, @"清单official自述不能获得身份");
        Require(!LPPreparePetPackZIPData(zip, &error) && error, @"普通入口同样拒绝official自述");
    }
    NSData *zip = Archive(seed, @"builtin.cat", @"1", nil);
    for (NSUInteger index = 0; index < zip.length; index++) {
        @autoreleasepool {
            NSMutableData *mutation = zip.mutableCopy; ((uint8_t *)mutation.mutableBytes)[index] ^= 0x80;
            LPPreparedPetPack *prepared = LPPrepareOfficialPetPackZIPData(mutation, &error);
            Require(prepared ? (!error && [prepared.files isEqualToDictionary:LPPrepareOfficialPetPackZIPData(zip, nil).files]) : error != nil,
                @"官方ZIP逐字节扰动只能拒绝或保持原字节");
        }
    }
    Require(LPPrepareOfficialPetPackZIPData([NSMutableData dataWithLength:LPPackZIPLimit + 1], &error) == nil && error.code == LPPetPackLimitExceeded, @"官方ZIP输入上限在复制前检查");
    for (NSString *name in Names(fixtures)) {
        if (![name hasPrefix:@"bad-"] || [name hasPrefix:@"bad-id-"]) continue;
        Require(LPPrepareOfficialPetPackZIPData([NSData dataWithContentsOfFile:[fixtures stringByAppendingPathComponent:name]], &error) == nil && error, @"普通恶意ZIP结构在官方入口同样拒绝");
    }
}
static void Basic(NSString *work, LPPreparedPetPack *seed) {
    NSString *root = [work stringByAppendingPathComponent:@"basic"]; Directory(root);
    NSError *error = nil;
    LPOfficialPetPackStore *empty = Store(root, NO);
    Require([empty readListing:&error].records.count == 0 && !error && Names(root).count == 0, @"缺失官方目录只读为空且不创建");
    Require([empty snapshotForIdentifier:@"builtin.cat" error:&error] == nil && !error, @"缺失覆盖表示回退bundle");
    Require(!LPOfficialPetOverrideRevision(root, @"builtin.cat") && Names(root).count == 0, @"修订读取不创建目录");
    LPPetPackStore *external = [[LPPetPackStore alloc] initWithDataRootURL:URL(root) createIfMissing:YES error:&error];
    Require([external installPreparedPack:seed replacing:nil error:&error], @"保留普通外部用户角色");
    LPPetPackRecord *externalRecord = [external snapshotForIdentifier:seed.identifier error:nil];
    NSString *legacy = [[root stringByAppendingPathComponent:@"Pets"] stringByAppendingPathComponent:@"builtin.cat"]; Directory(legacy);
    Save([legacy stringByAppendingPathComponent:@"keep.txt"], [@"旧外部数据" dataUsingEncoding:NSUTF8StringEncoding]);
    LPOfficialPetPackStore *store = Store(root, YES);
    Require([empty readListing:&error] == nil && error.code == LPPetPackChangedTarget, @"旧缺失根句柄不接纳后来目录");
    LPPreparedPetPack *first = Official(seed, @"builtin.cat", @"1");
    Require(![external installPreparedPack:first replacing:nil error:&error] && error, @"普通store拒绝官方准备包");
    Require(![store installPreparedPack:seed replacing:nil error:&error] && error, @"官方store拒绝普通准备包");
    Require(![store validateRecord:externalRecord error:&error] && error, @"普通快照不能跨域授权");
    interruptWrite = YES;
    Require([store installPreparedPack:first replacing:nil error:&error] && !error, @"官方短写和EINTR后完整原子新增");
    LPPetPackRecord *old = Snapshot(store, first.identifier);
    Require(![external removeRecord:old error:&error] && error, @"官方快照不能删除普通数据");
    Require([store readListing:&error].records.count == 1 && !error, @"官方列表复用记录模型");
    Require(![store installPreparedPack:first replacing:nil error:&error] && error.code == LPPetPackConflict, @"未审核不覆盖现有内置更新");
    NSString *revision = LPOfficialPetOverrideRevision(root, first.identifier);
    Require(revision.length && [revision isEqualToString:LPOfficialPetOverrideRevision(root, first.identifier)], @"未变覆盖修订稳定");
    Require([LPReadOfficialPetOverrideAsset(root, first.identifier, @"manifest.json", LPPackManifestLimit) isEqualToData:first.files[@"manifest.json"]], @"官方清单返回固定原字节");
    Require([LPReadOfficialPetOverrideAsset(root, first.identifier, @"sheet.png", LPPackImageLimit) isEqualToData:first.files[@"sheet.png"]], @"官方图像返回固定原字节");
    for (NSString *idValue in @[@"xyzl.test", @"Builtin.cat", @"builtin.unknown"]) {
        Require(!LPReadOfficialPetOverrideAsset(root, idValue, @"sheet.png", LPPackImageLimit), @"资产入口只接已知精确内置 ID");
        Require(!LPOfficialPetOverrideRevision(root, idValue), @"修订入口只接已知精确内置 ID");
    }
    for (NSString *name in @[@"../manifest.json", @"missing.png", @".hidden"]) Require(!LPReadOfficialPetOverrideAsset(root, first.identifier, name, 1024), @"非法或不存在资源拒绝");
    Require(!LPReadOfficialPetOverrideAsset(root, first.identifier, @"sheet.png", 1) && !LPReadOfficialPetOverrideAsset(root, first.identifier, @"sheet.png", 0), @"资产读取尊重字节预算");
    LPPreparedPetPack *second = Official(seed, first.identifier, @"2");
    Require([store installPreparedPack:second replacing:old error:&error] && !error, @"人工审核快照可替换官方覆盖");
    Require(![revision isEqualToString:LPOfficialPetOverrideRevision(root, first.identifier)], @"原子替换改变HUD修订");
    Require(![store removeRecord:old error:&error] && error.code == LPPetPackChangedTarget, @"旧审核不能移除新覆盖");
    LPPetPackRecord *current = Snapshot(store, first.identifier);
    Require([current.manifest[@"version"] isEqualToString:@"2"], @"替换后回读版本");
    NSString *sheet = [PackPath(root, first.identifier) stringByAppendingPathComponent:@"sheet.png"];
    revision = LPOfficialPetOverrideRevision(root, first.identifier); Save(sheet, second.files[@"sheet.png"]);
    Require(![revision isEqualToString:LPOfficialPetOverrideRevision(root, first.identifier)] && ![store validateRecord:current error:&error], @"同字节重写使修订和审核失效");
    current = Snapshot(store, first.identifier);
    Require([store removeRecord:current error:&error] && !error, @"移除已审核覆盖");
    Require(!LPOfficialPetOverrideRevision(root, first.identifier) && !LPReadOfficialPetOverrideAsset(root, first.identifier, @"sheet.png", LPPackImageLimit), @"移除后只读入口为空供恢复原bundle");
    Require(Names([root stringByAppendingPathComponent:@"OfficialPets"]).count == 0, @"移除仅清理本次已知覆盖");
    for (NSString *identifier in @[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"]) {
        LPPreparedPetPack *prepared = Official(seed, identifier, @"3");
        Require([store installPreparedPack:prepared replacing:nil error:&error], @"每个官方内置ID可独立安装");
        Require([LPReadOfficialPetOverrideAsset(root, identifier, @"sheet.png", LPPackImageLimit) isEqualToData:prepared.files[@"sheet.png"]], @"每个官方内置ID可解析覆盖");
    }
    Require([store readListing:nil].records.count == 4, @"四种覆盖同时存在且不相互替换");
    for (NSString *identifier in @[@"builtin.cat", @"builtin.girl", @"builtin.pony", @"builtin.whale"]) {
        Require([store removeRecord:Snapshot(store, identifier) error:&error] && !LPOfficialPetOverrideRevision(root, identifier), @"每个官方内置ID可独立恢复");
    }
    Require([external validateRecord:externalRecord error:&error], @"普通外部用户数据未改变");
    Require([[NSString stringWithContentsOfFile:[legacy stringByAppendingPathComponent:@"keep.txt"] encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"旧外部数据"], @"旧Pets中的builtin数据也原地保留");
}
static void Targets(NSString *work, LPPreparedPetPack *pack) {
    for (NSString *kind in @[@"link", @"fifo", @"hardlink", @"nested", @"alias", @"writable", @"invalid-manifest", @"unknown"]) {
        NSString *root = [work stringByAppendingPathComponent:kind]; Directory(root);
        LPOfficialPetPackStore *store = Store(root, YES); NSError *error = nil;
        Require([store installPreparedPack:pack replacing:nil error:&error], @"目标攻击分支基准");
        LPPetPackRecord *record = Snapshot(store, pack.identifier);
        NSString *directory = PackPath(root, pack.identifier), *sheet = [directory stringByAppendingPathComponent:@"sheet.png"];
        if ([kind isEqualToString:@"alias"]) {
            Require(rename(directory.fileSystemRepresentation, PackPath(root, pack.identifier.uppercaseString).fileSystemRepresentation) == 0, @"大小写目标别名");
        } else if ([kind isEqualToString:@"writable"]) Require(chmod(directory.fileSystemRepresentation, 0777) == 0, @"外部可写目录");
        else if ([kind isEqualToString:@"invalid-manifest"]) Save([directory stringByAppendingPathComponent:@"manifest.json"], [@"{}" dataUsingEncoding:NSUTF8StringEncoding]);
        else if ([kind isEqualToString:@"unknown"]) Save([directory stringByAppendingPathComponent:@"keep.txt"], [@"保留" dataUsingEncoding:NSUTF8StringEncoding]);
        else {
            Require(unlink(sheet.fileSystemRepresentation) == 0, @"替换测试资产");
            if ([kind isEqualToString:@"link"]) Require(symlink("../../outside", sheet.fileSystemRepresentation) == 0, @"资产符号链接");
            if ([kind isEqualToString:@"fifo"]) Require(mkfifo(sheet.fileSystemRepresentation, 0600) == 0, @"资产FIFO");
            if ([kind isEqualToString:@"nested"]) Directory(sheet);
            if ([kind isEqualToString:@"hardlink"]) {
                NSString *outside = [root stringByAppendingPathComponent:@"outside"]; Save(outside, pack.files[@"sheet.png"]);
                Require(link(outside.fileSystemRepresentation, sheet.fileSystemRepresentation) == 0, @"资产多硬链接");
            }
        }
        BOOL result = [store installPreparedPack:pack replacing:record error:&error]; Failure(result, error, @"审核后目标变化拒绝替换");
        result = [store removeRecord:record error:&error]; Failure(result, error, @"审核后目标变化拒绝移除");
        result = [store installPreparedPack:pack replacing:nil error:&error]; Failure(result, error, @"坏同名目标不被当成空位");
        Require([store readListing:nil].warnings.count == 1 && [store readListing:nil].records.count == 0, @"坏条目保留并警告");
        Require(!LPReadOfficialPetOverrideAsset(root, pack.identifier, @"sheet.png", LPPackImageLimit), @"坏覆盖读取失败供bundle回退");
    }
}
static void Failures(NSString *work, LPPreparedPetPack *pack) {
    for (NSString *kind in @[@"write-fail", @"sync-fail", @"rename-fail", @"replace-race", @"remove-race", @"cleanup-fail", @"remove-cleanup-fail", @"publish-sync-fail"]) {
        NSString *root = [work stringByAppendingPathComponent:kind]; Directory(root);
        LPOfficialPetPackStore *store = Store(root, YES); NSError *error = nil;
        Require([store installPreparedPack:pack replacing:nil error:&error], @"官方故障分支基准");
        LPPetPackRecord *record = Snapshot(store, pack.identifier);
        failWrite = [kind isEqualToString:@"write-fail"]; failSync = [kind isEqualToString:@"sync-fail"];
        failRename = [kind isEqualToString:@"rename-fail"]; raceRename = [kind hasSuffix:@"-race"];
        failUnlink = [kind isEqualToString:@"cleanup-fail"] || [kind isEqualToString:@"remove-cleanup-fail"];
        syncFailureIndex = [kind isEqualToString:@"publish-sync-fail"] ? 4 : 0;
        BOOL removing = [kind isEqualToString:@"remove-race"] || [kind isEqualToString:@"remove-cleanup-fail"];
        BOOL result = removing ? [store removeRecord:record error:&error] : [store installPreparedPack:pack replacing:record error:&error];
        Failure(result, error, @"故障或竞态不得报告成功");
        NSString *pets = [root stringByAppendingPathComponent:@"OfficialPets"];
        if ([kind hasSuffix:@"-race"]) {
            Require([[NSString stringWithContentsOfFile:[PackPath(root, pack.identifier) stringByAppendingPathComponent:@"keep.txt"] encoding:NSUTF8StringEncoding error:nil] isEqualToString:@"preserve"], @"竞态未知目标原样恢复");
            Require([Names(pets) containsObject:@"intruder-original"], @"被竞态移走的原覆盖不删除");
        } else if ([kind containsString:@"cleanup-fail"]) {
            Require(error.code == LPPetPackCommitUncertain, @"发布后清理失败明确报不确定");
            Require(Names(pets).count == (removing ? 1 : 2), @"清理故障保留隐藏旧副本");
        } else if ([kind isEqualToString:@"publish-sync-fail"]) {
            Require(error.code == LPPetPackCommitUncertain && [store readListing:nil].records.count == 1, @"发布后同步失败不假称磁盘未变化");
        } else Require([store validateRecord:record error:nil] && Names(pets).count == 1, @"发布前失败保持原覆盖并收回本次暂存");
    }
}
static void RootsAndBudgets(NSString *work, LPPreparedPetPack *pack) {
    NSString *root = [work stringByAppendingPathComponent:@"root-lock"]; Directory(root);
    LPOfficialPetPackStore *store = Store(root, YES); NSError *error = nil;
    Require([store installPreparedPack:pack replacing:nil error:&error], @"根绑定基准");
    LPPetPackRecord *record = Snapshot(store, pack.identifier);
    NSString *pets = [root stringByAppendingPathComponent:@"OfficialPets"];
    int fd = open(pets.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    Require(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, @"独立句柄占有目录锁");
    Require(![store removeRecord:record error:&error] && error.code == LPPetPackStoreBusy, @"并发写锁拒绝");
    Require(!LPReadOfficialPetOverrideAsset(root, pack.identifier, @"sheet.png", LPPackImageLimit) && !LPOfficialPetOverrideRevision(root, pack.identifier), @"只读解析也尊重事务锁");
    flock(fd, LOCK_UN); close(fd);
    NSString *aside = [root stringByAppendingPathComponent:@"OfficialPets-old"];
    Require(rename(pets.fileSystemRepresentation, aside.fileSystemRepresentation) == 0, @"换绑覆盖根"); Directory(pets);
    Require(![store removeRecord:record error:&error] && error.code == LPPetPackChangedTarget, @"旧根记录不跟随新根");
    Require(Names(aside).count == 1 && Names(pets).count == 0, @"换绑根两侧都保留");
    NSString *linked = [work stringByAppendingPathComponent:@"root-alias"];
    Require(symlink(root.lastPathComponent.UTF8String, linked.fileSystemRepresentation) == 0, @"数据根链接夹具");
    Require(![[LPOfficialPetPackStore alloc] initWithDataRootURL:URL(linked) createIfMissing:YES error:&error], @"存储不跟随数据根链接");
    Require(!LPOfficialPetOverrideRevision(linked, pack.identifier), @"解析不跟随数据根链接");
    NSString *symlinkRoot = [work stringByAppendingPathComponent:@"official-root-link"]; Directory(symlinkRoot);
    Require(symlink(aside.fileSystemRepresentation, [symlinkRoot stringByAppendingPathComponent:@"OfficialPets"].fileSystemRepresentation) == 0, @"官方覆盖根符号链接夹具");
    Require(![[LPOfficialPetPackStore alloc] initWithDataRootURL:URL(symlinkRoot) createIfMissing:YES error:&error] && !LPOfficialPetOverrideRevision(symlinkRoot, pack.identifier), @"存储及解析不跟随官方覆盖根链接");
    NSString *rebind = [work stringByAppendingPathComponent:@"data-rebind"]; Directory(rebind);
    store = Store(rebind, YES); Require([store installPreparedPack:pack replacing:nil error:&error], @"数据根换绑基准");
    record = Snapshot(store, pack.identifier);
    NSString *rebindAside = [work stringByAppendingPathComponent:@"data-rebind-old"];
    Require(rename(rebind.fileSystemRepresentation, rebindAside.fileSystemRepresentation) == 0, @"移动整个数据根"); Directory(rebind);
    Require(![store installPreparedPack:pack replacing:record error:&error] && error.code == LPPetPackChangedTarget && Names(rebind).count == 0, @"数据根换绑拒绝提交且不写新位置");
    Require(Names([rebindAside stringByAppendingPathComponent:@"OfficialPets"]).count == 1, @"旧数据根覆盖仍保留");
    NSString *budget = [work stringByAppendingPathComponent:@"budget"]; Directory(budget); store = Store(budget, YES);
    pets = [budget stringByAppendingPathComponent:@"OfficialPets"];
    for (NSUInteger index = 0; index < 64; index++) Directory([pets stringByAppendingPathComponent:[NSString stringWithFormat:@"unknown-%lu", (unsigned long)index]]);
    Require(![store installPreparedPack:pack replacing:nil error:&error] && error.code == LPPetPackLimitExceeded && Names(pets).count == 64, @"数量预算包括未知条目且不删除腾位");
    for (NSUInteger index = 64; index < 129; index++) Directory([pets stringByAppendingPathComponent:[NSString stringWithFormat:@"unknown-%lu", (unsigned long)index]]);
    Require(![store readListing:&error] && error.code == LPPetPackLimitExceeded && Names(pets).count == 129, @"遍历预算失败保留全目录");
    NSString *syncRoot = [work stringByAppendingPathComponent:@"parent-sync-fail"]; Directory(syncRoot); failSync = YES;
    Require(![[LPOfficialPetPackStore alloc] initWithDataRootURL:URL(syncRoot) createIfMissing:YES error:&error] && error.code == LPPetPackStorageFailure, @"新官方目录父同步失败不报成功");
    Require(Names(syncRoot).count == 1, @"父同步失败保留已建空目录不越权清理");
}
int main(int argc, char **argv) {
    @autoreleasepool {
        Require(argc == 4, @"指定隔离工作目录、普通与官方ZIP夹具目录");
        NSString *work = [NSString stringWithUTF8String:argv[1]], *fixtures = [NSString stringWithUTF8String:argv[2]];
        NSString *officialFixtures = [NSString stringWithUTF8String:argv[3]];
        Require(Names(officialFixtures).count >= 30, @"官方已知ID独立夹具数量");
        for (NSString *name in Names(officialFixtures)) {
            NSError *failure = nil;
            LPPreparedPetPack *prepared = LPPrepareOfficialPetPackZIPData([NSData dataWithContentsOfFile:[officialFixtures stringByAppendingPathComponent:name]], &failure);
            Require([name hasPrefix:@"good-"] ? (prepared && prepared.officialOverride && !failure) : (!prepared && failure),
                [@"已知内置ID官方ZIP正反例：" stringByAppendingString:name]);
        }
        LPPreparedPetPack *seed = LPPreparePetPackAtURL([NSURL fileURLWithPath:[fixtures stringByAppendingPathComponent:@"good-store.zip"]], nil);
        Require(seed && !seed.officialOverride, @"读取普通准备包基准");
        EntryBoundaries(work, fixtures, seed); Basic(work, seed);
        LPPreparedPetPack *pack = Official(seed, @"builtin.cat", @"1");
        Targets(work, pack); Failures(work, pack); RootsAndBudgets(work, pack);
        printf("官方内置覆盖原子核心：%u 项断言通过；只访问项目合成夹具，不修改bundle或真实角色。\n", checks);
    }
    return 0;
}
