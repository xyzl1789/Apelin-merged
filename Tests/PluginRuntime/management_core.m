// 合成插件只在项目临时目录；仅 Foundation，不编译或执行 JS，也不控制任何宿主。
#import "../../Apelin/Plugins/Management/APPluginManagement.h"
#import "../../Apelin/Plugins/Runtime/APPluginInternal.h"
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

static unsigned checks, syncFailureIndex;
static BOOL failWrite, failRename, failUnlink, snapshotFailure, mutateSnapshot;
static NSString *snapshotFile;
static void Require(BOOL value, NSString *text) {
    checks++;
    if (!value) { fprintf(stderr, "插件人工确认回归失败：%s\n", text.UTF8String); exit(1); }
}
static NSString *Child(NSString *root, NSString *name) { return [root stringByAppendingPathComponent:name]; }
static void Directory(NSString *path) { Require(mkdir(path.fileSystemRepresentation, 0700) == 0, @"创建本次隔离夹具目录"); }
static NSURL *URL(NSString *path) { return [NSURL fileURLWithPath:path isDirectory:YES]; }
static NSData *Bytes(NSString *text) { return [text dataUsingEncoding:NSUTF8StringEncoding]; }
static void Save(NSString *path, NSData *bytes) { Require([bytes writeToFile:path atomically:NO], @"只写本次夹具字节"); }
static APPreparedPlugin *Prepared(NSString *identifier, NSString *suffix) {
    NSDictionary *manifest = @{@"schemaVersion": @1, @"id": identifier, @"name": @"中文人工管理夹具", @"version": @"1.0",
        @"contributes": @{@"tools": @YES, @"hooks": @[@"PreToolUse"]}, @"permissions": @[@"tools.register", @"hooks.PreToolUse"]};
    NSString *text = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingSortedKeys error:nil] encoding:NSUTF8StringEncoding];
    APPreparedPlugin *plugin = APPreparePlugin([text stringByAppendingString:@" \n"], [@"throw new Error('不得执行');" stringByAppendingString:suffix], nil);
    Require(plugin != nil, @"只准备字节，不尝试运行脚本"); return plugin;
}
static APPluginStore *Store(NSString *root) {
    NSError *error = nil;
    APPluginStore *store = [[APPluginStore alloc] initWithDataRootURL:URL(root) createIfMissing:YES error:&error];
    Require(store != nil && !error, @"锚定本次数据根"); return store;
}
static APPluginRecord *Record(APPluginStore *store, NSString *identifier) {
    NSError *error = nil; APPluginRecord *record = [store snapshotForIdentifier:identifier error:&error];
    Require(record != nil && !error, @"回读原生快照"); return record;
}
static void Failed(APPluginManagementOutcome *result, NSError *error, NSString *text) { Require(!result && error && error.localizedDescription.length, text); }
int APPluginTestRename(int fromFD, const char *from, int toFD, const char *to, unsigned int flags) {
    if (failRename) { failRename = NO; errno = EIO; return -1; }
    return renameatx_np(fromFD, from, toFD, to, flags);
}
int APPluginTestSync(int fd) { if (syncFailureIndex && --syncFailureIndex == 0) { errno = ENOSPC; return -1; } return fsync(fd); }
ssize_t APPluginTestWrite(int fd, const void *bytes, size_t length) { if (failWrite) { failWrite = NO; errno = ENOSPC; return -1; } return write(fd, bytes, MIN(length, (size_t)13)); }
ssize_t APPluginTestRead(int fd, void *bytes, size_t length) { return read(fd, bytes, MIN(length, (size_t)17)); }
int APPluginTestUnlink(int fd, const char *name, int flags) { if (failUnlink) { failUnlink = NO; errno = EACCES; return -1; } return unlinkat(fd, name, flags); }
@implementation APPluginStore (ManagementFixture)
- (APPluginRecord *)ap_fixtureSnapshotForIdentifier:(NSString *)identifier error:(NSError **)error {
    if (snapshotFailure) {
        snapshotFailure = NO;
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:EIO userInfo:nil];
        return nil;
    }
    APPluginRecord *value = [self snapshotForIdentifier:identifier error:error];
    if (mutateSnapshot) {
        mutateSnapshot = NO;
        NSData *same = [NSData dataWithContentsOfFile:snapshotFile];
        Save(snapshotFile, same);
    }
    return value;
}
@end
static APPluginRecord *Commit(APPluginManagementSession *session, APPluginManagementReview *review) {
    NSError *error = nil; APPluginManagementOutcome *outcome = [session commitReview:review error:&error];
    Require(outcome && outcome.record && !outcome.isRemoved && !error, @"明确提交后返回已校验的新记录"); return outcome.record;
}
static APPluginManagementReview *Review(APPluginManagementSession *session, APPluginRecord *record, APPluginManagementAction action) {
    NSError *error = nil; APPluginManagementReview *review = [session reviewRecord:record action:action error:&error];
    Require(review && !error, @"当前记录可准备明确操作"); return review;
}
static void Basic(NSString *root) {
    Directory(root); APPluginStore *store = Store(root);
    APPluginManagementSession *session = [[APPluginManagementSession alloc] initWithStore:store];
    APPreparedPlugin *prepared = Prepared(@"com.xyzl.manage", @""); NSError *error = nil;
    APPluginManagementReview *imported = [session reviewImport:prepared error:&error];
    Require(imported && !error && !imported.previousRecord && imported.action == APPluginManagementActionInstall, @"新增确认绑定空位，不安装");
    Require([store readListing:nil].records.count == 0, @"只准备确认不落盘任何插件");
    Require([imported.reviewDigest isEqual:prepared.reviewDigest] && [imported.requestedCapabilities isEqual:prepared.requestedCapabilities] &&
        [imported.identifier isEqual:prepared.identifier] && [imported.version isEqual:@"1.0"], @"确认展示来自原生冻结字节的完整摘要与能力");
    APPluginManagementSession *other = [[APPluginManagementSession alloc] initWithStore:store];
    Failed([other commitReview:imported error:&error], error, @"同一目录的另一个管理会话也不能偷用确认");
    APPluginRecord *record = Commit(session, imported);
    Require(!record.isEnabled, @"新增明确停用，无默认授权");
    Failed([session commitReview:imported error:&error], error, @"成功后的确认不能重放");
    Require(error.code == APPluginManagementReviewConsumed, @"重放报告明确已消费");
    APPluginManagementReview *authorization = Review(session, record, APPluginManagementActionAuthorize);
    Require(!Record(store, record.identifier).isEnabled, @"进入授权确认页不保存或开启");
    Require([authorization.reviewDigest isEqual:record.reviewDigest] && [authorization.requestedCapabilities isEqual:record.requestedCapabilities], @"完整能力由目标记录固定，不接页面传入字段");
    APPluginRecord *enabled = Commit(session, authorization);
    Require(enabled.isEnabled && ![enabled.authorizationRevision isEqual:record.authorizationRevision], @"明确授权产生新修订并回读");
    Require(![session reviewRecord:record action:APPluginManagementActionDisable error:&error], @"旧快照不能准备停用新授权");
    for (NSNumber *action in @[@0, @1, @5, @(-1)]) {
        Require(![session reviewRecord:enabled action:action.integerValue error:&error], @"记录操作不能伪装为导入或未知操作");
    }
    APPluginManagementReview *replacement = [session reviewImport:prepared error:&error];
    Require(replacement && replacement.previousRecord.isEnabled, @"相同字节重装也显示旧授权和目标");
    record = Commit(session, replacement);
    Require(!record.isEnabled && [record.reviewDigest isEqual:enabled.reviewDigest], @"同摘要同版本重装清除授权");
    enabled = Commit(session, Review(session, record, APPluginManagementActionAuthorize));
    APPluginManagementReview *stale = Review(session, enabled, APPluginManagementActionRemove);
    record = Commit(session, Review(session, enabled, APPluginManagementActionDisable));
    Require(!record.isEnabled, @"明确停用回读不靠旧界面假定");
    Failed([session commitReview:stale error:&error], error, @"确认期间修订改变，移除拒绝");
    Require([store validateRecord:record error:nil], @"拒绝旧确认不影响新记录");
    Failed([session commitReview:stale error:&error], error, @"失败的确认也消费，不允许盲目重试");
    Require(error.code == APPluginManagementReviewConsumed, @"失败重试给出消费错误");
    APPluginManagementReview *remove = Review(session, record, APPluginManagementActionRemove);
    APPluginManagementOutcome *removed = [session commitReview:remove error:&error];
    Require(removed && removed.isRemoved && !removed.record && !error && ![store snapshotForIdentifier:record.identifier error:nil], @"移除后回读真实空位");
    Failed([session commitReview:remove error:&error], error, @"删除确认不重放");
}
static void FrozenSource(NSString *root) {
    Directory(root); NSString *source = Child(root, @"source"); Directory(source);
    APPreparedPlugin *plugin = Prepared(@"com.xyzl.frozen", @"//冻结");
    Save(Child(source, @"manifest.json"), Bytes(plugin.ap_manifestJSON)); Save(Child(source, @"backend.js"), Bytes(plugin.ap_entrySource));
    APPreparedPlugin *frozen = APPreparePluginAtDirectory(URL(source), nil);
    Require(frozen != nil, @"在协调来源等价的合成目录内固定字节");
    NSString *data = Child(root, @"data"); Directory(data); APPluginStore *store = Store(data);
    APPluginManagementSession *session = [[APPluginManagementSession alloc] initWithStore:store];
    APPluginManagementReview *review = [session reviewImport:frozen error:nil];
    Save(Child(source, @"backend.js"), Bytes(@"更换后的来源不得读取"));
    APPluginRecord *installed = Commit(session, review);
    Require([installed.reviewDigest isEqual:plugin.reviewDigest], @"提交只用原固定摘要，不重新读取来源");
    NSString *file = Child(Child(Child(data, @"Plugins"), installed.identifier), @"backend.js");
    Require([[NSData dataWithContentsOfFile:file] isEqual:Bytes(plugin.ap_entrySource)], @"原来源改写不改变导入字节");
    APPluginManagementReview *grant = Review(session, installed, APPluginManagementActionAuthorize);
    Save(file, Bytes(plugin.ap_entrySource)); NSError *error = nil;
    Failed([session commitReview:grant error:&error], error, @"确认后同字节重写也失效，不仅比较摘要");
    Require(!Record(store, installed.identifier).isEnabled, @"目标改变后没有获得授权");
}
static void Failures(NSString *root) {
    Directory(root);
    for (NSString *scenario in @[@"write", @"rename", @"cleanup", @"published-sync", @"readback", @"readback-mutation"]) {
        NSString *data = Child(root, scenario); Directory(data); APPluginStore *store = Store(data);
        APPluginManagementSession *session = [[APPluginManagementSession alloc] initWithStore:store];
        APPreparedPlugin *plugin = Prepared(@"com.xyzl.failure", @"");
        APPluginRecord *disabled = Commit(session, [session reviewImport:plugin error:nil]);
        APPluginManagementReview *grant = Review(session, disabled, APPluginManagementActionAuthorize);
        if ([scenario isEqual:@"write"]) failWrite = YES;
        if ([scenario isEqual:@"rename"]) failRename = YES;
        if ([scenario isEqual:@"cleanup"]) failUnlink = YES;
        if ([scenario isEqual:@"published-sync"]) syncFailureIndex = 5;
        if ([scenario isEqual:@"readback"]) snapshotFailure = YES;
        if ([scenario isEqual:@"readback-mutation"]) {
            snapshotFile = Child(Child(Child(data, @"Plugins"), disabled.identifier), @"backend.js"); mutateSnapshot = YES;
        }
        NSError *error = nil;
        Failed([session commitReview:grant error:&error], error, @"发布前后与回读故障不返回假成功");
        Require(!failWrite && !failRename && !failUnlink && !syncFailureIndex && !snapshotFailure && !mutateSnapshot, @"本轮注入确实命中");
        APPluginRecord *actual = Record(store, disabled.identifier);
        Require(actual.isEnabled == !([scenario isEqual:@"write"] || [scenario isEqual:@"rename"]), @"失败后读取实际状态，而不是一律当作未变");
        Failed([session commitReview:grant error:&error], error, @"任何失败后仍不自动重试旧确认");
        Require(error.code == APPluginManagementReviewConsumed, @"失败重试报告消费状态");
    }
}
static void ConcurrentReplay(NSString *root) {
    Directory(root); APPluginStore *store = Store(root);
    APPluginManagementSession *session = [[APPluginManagementSession alloc] initWithStore:store];
    APPluginManagementReview *review = [session reviewImport:Prepared(@"com.xyzl.concurrent", @"") error:nil];
    __block unsigned successes = 0, consumed = 0;
    dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t index) {
        (void)index;
        @autoreleasepool {
            NSError *error = nil; APPluginManagementOutcome *outcome = [session commitReview:review error:&error];
            @synchronized (review) { if (outcome) successes++; else if ([error.domain isEqual:APPluginManagementErrorDomain] && error.code == APPluginManagementReviewConsumed) consumed++; }
        }
    });
    Require(successes == 1 && consumed == 7 && !Record(store, review.identifier).isEnabled, @"并发重复确认仅一次写入，不能自动授权");
}
static void CompetingReviews(NSString *root) {
    Directory(root); APPluginStore *firstStore = Store(root), *secondStore = Store(root);
    APPluginManagementSession *first = [[APPluginManagementSession alloc] initWithStore:firstStore];
    APPluginManagementSession *second = [[APPluginManagementSession alloc] initWithStore:secondStore];
    APPreparedPlugin *plugin = Prepared(@"com.xyzl.competing", @""); NSError *error = nil;
    APPluginManagementReview *one = [first reviewImport:plugin error:&error];
    APPluginManagementReview *two = [second reviewImport:plugin error:&error];
    Require(one && two && !error && !one.previousRecord && !two.previousRecord, @"两个页面分别确认同一目录空位");
    APPluginRecord *disabled = Commit(first, one);
    Failed([second commitReview:two error:&error], error, @"确认空位后已有其他导入，不能覆盖新记录");
    Require([secondStore validateRecord:disabled error:nil] && !disabled.isEnabled, @"空位竞争失败保留胜出的停用记录");
    Failed([second commitReview:two error:&error], error, @"空位竞争失败也消费旧确认");
    Require(error.code == APPluginManagementReviewConsumed, @"竞争不能自动变成替换操作");

    APPluginManagementReview *grantOne = Review(first, disabled, APPluginManagementActionAuthorize);
    APPluginManagementReview *grantTwo = Review(second, disabled, APPluginManagementActionAuthorize);
    APPluginRecord *enabled = Commit(first, grantOne);
    Failed([second commitReview:grantTwo error:&error], error, @"另一个页面保存新授权后旧确认不得再次授权");
    Require([secondStore validateRecord:enabled error:nil], @"竞争失败不覆盖已经保存的新授权修订");
    Failed([second commitReview:grantTwo error:&error], error, @"旧授权确认不能盲目重试");
    Require(error.code == APPluginManagementReviewConsumed, @"旧授权确认已消费");

    APPluginManagementReview *oldDisable = Review(first, enabled, APPluginManagementActionDisable);
    APPluginManagementReview *oldRemove = Review(first, enabled, APPluginManagementActionRemove);
    APPluginManagementOutcome *removed = [second commitReview:Review(second, enabled, APPluginManagementActionRemove) error:&error];
    Require(removed && removed.isRemoved && !error, @"另一个页面先明确移除旧记录");
    APPluginRecord *replacement = Commit(second, [second reviewImport:plugin error:nil]);
    Require([replacement.reviewDigest isEqual:enabled.reviewDigest] && ![replacement.authorizationRevision isEqual:enabled.authorizationRevision], @"同 ID 同字节重新导入仍有新目录身份和授权修订");
    Failed([first commitReview:oldDisable error:&error], error, @"迟到的停用确认不能改写同 ID 的新记录");
    Failed([first commitReview:oldRemove error:&error], error, @"迟到的删除确认不能移除同 ID 的新目录");
    Require([firstStore validateRecord:replacement error:nil] && !replacement.isEnabled, @"同 ID 复用后新记录完整保留且不继承旧授权");
}
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        Require(argc == 2, @"只接受项目内合成根");
        NSString *work = @(argv[1]); Directory(work);
        Basic(Child(work, @"basic")); FrozenSource(Child(work, @"source")); Failures(Child(work, @"failures")); ConcurrentReplay(Child(work, @"concurrent")); CompetingReviews(Child(work, @"competing"));
        printf("插件人工确认：%u 项断言通过；未执行 JS、启动生产宿主或访问真实插件。\n", checks);
        return 0;
    }
}
