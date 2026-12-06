// SPDX-License-Identifier: MIT
#import "APPluginManagementSupport.h"
#import "../Runtime/APPluginInternal.h"
#import "../Storage/APPluginArchive.h"
#import <errno.h>
#import <fcntl.h>
#import <stdio.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

static BOOL Failed(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"com.xyzl.apelin.plugin-management-data" code:1 userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}
static BOOL Identity(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode == b.st_mode && a.st_uid == b.st_uid && a.st_gid == b.st_gid;
}
static BOOL Snapshot(struct stat a, struct stat b) {
    return Identity(a,b) && a.st_size == b.st_size && a.st_nlink == b.st_nlink &&
        a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
        a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}
static BOOL Directory(struct stat st) { return S_ISDIR(st.st_mode) && st.st_uid == getuid() && !(st.st_mode & 0022); }
static BOOL Named(int parent, NSString *name, struct stat expected, BOOL full) {
    struct stat actual;
    return fstatat(parent, name.fileSystemRepresentation, &actual, AT_SYMLINK_NOFOLLOW) == 0 && (full ? Snapshot(actual,expected) : Identity(actual,expected));
}
static int OpenRoot(NSURL *url, NSString **canonical, struct stat *opened) {
    NSString *path = url.isFileURL ? url.path : nil;
    if (!path.isAbsolutePath || [path rangeOfString:@"\0"].location != NSNotFound) return -1;
    char *resolved = realpath(path.fileSystemRepresentation, NULL);
    if (!resolved) return -1;
    NSString *real = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolved length:strlen(resolved)];
    free(resolved);
    struct stat named;
    if (lstat(path.fileSystemRepresentation,&named) || !Directory(named)) return -1;
    int fd = open(real.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
    if (fd < 0) return -1;
    if (fstat(fd,opened) || !Directory(*opened) || !Identity(named,*opened)) { close(fd); return -1; }
    *canonical = real;
    return fd;
}
static NSData *Read(int parent, NSString *name, NSUInteger limit, BOOL *missing, struct stat *snapshot) {
    *missing = NO;
    int fd = openat(parent,name.fileSystemRepresentation,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC);
    if (fd < 0) { *missing = errno == ENOENT; return nil; }
    struct stat before,after;
    BOOL valid = fstat(fd,&before) == 0 && S_ISREG(before.st_mode) && before.st_uid == getuid() && !(before.st_mode & 0022) &&
        before.st_nlink == 1 && before.st_size >= 0 && (uint64_t)before.st_size <= limit && Named(parent,name,before,YES);
    NSMutableData *data = valid ? [NSMutableData dataWithLength:(NSUInteger)before.st_size] : nil;
    NSUInteger cursor = 0;
    while (valid && cursor < data.length) {
        ssize_t n = read(fd,(uint8_t *)data.mutableBytes+cursor,data.length-cursor);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { valid=NO; break; }
        cursor += (NSUInteger)n;
    }
    uint8_t extra; ssize_t n = -1;
    if (valid) { do { n = read(fd,&extra,1); } while (n < 0 && errno == EINTR); }
    valid = valid && n == 0 && fstat(fd,&after) == 0 && Snapshot(before,after) && Named(parent,name,after,YES);
    close(fd);
    if (!valid) return nil;
    *snapshot = after;
    return data.copy;
}
static BOOL WriteNew(int parent, NSString *name, NSData *data, struct stat *snapshot) {
    int fd = openat(parent,name.fileSystemRepresentation,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
    if (fd < 0) return NO;
    BOOL valid=YES; NSUInteger cursor=0;
    while (cursor < data.length) {
        ssize_t n=write(fd,(const uint8_t *)data.bytes+cursor,data.length-cursor);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { valid=NO; break; }
        cursor += (NSUInteger)n;
    }
    valid = valid && fsync(fd) == 0 && fstat(fd,snapshot) == 0 && S_ISREG(snapshot->st_mode) && snapshot->st_nlink == 1 && Named(parent,name,*snapshot,YES);
    close(fd);
    return valid;
}

APPreparedPlugin *APPrepareManagedPluginArchive(NSData *archive, NSString *expectedID, NSString *expectedVersion, NSError **error) {
    if (error) *error=nil;
    NSDictionary<NSString *,NSData *> *files=APPluginReadPackageZIP(archive,error);
    if (!files) return nil;
    NSString *manifest=[[NSString alloc] initWithData:files[@"manifest.json"] encoding:NSUTF8StringEncoding];
    NSString *backend=[[NSString alloc] initWithData:files[@"backend.js"] encoding:NSUTF8StringEncoding];
    if (!manifest || !backend || ![[manifest dataUsingEncoding:NSUTF8StringEncoding] isEqual:files[@"manifest.json"]] ||
        ![[backend dataUsingEncoding:NSUTF8StringEncoding] isEqual:files[@"backend.js"]]) { Failed(error,@"插件原文不是无损 UTF-8，未准备导入。"); return nil; }
    NSMutableDictionary *panel=[files mutableCopy];
    [panel removeObjectForKey:@"manifest.json"]; [panel removeObjectForKey:@"backend.js"];
    APPreparedPlugin *plugin=APPreparePluginWithPanelFiles(manifest,backend,panel,error);
    if (!plugin) return nil;
    if ((expectedID && ![plugin.identifier isEqual:expectedID]) || (expectedVersion && ![plugin.ap_manifest[@"version"] isEqual:expectedVersion])) {
        Failed(error,@"下载清单标识或版本与本次商店选择不一致。"); return nil;
    }
    return plugin;
}
APPreparedPlugin *APCreateManagedPlugin(NSString *identifier, NSString *name, NSError **error) {
    if (error) *error=nil;
    NSDictionary *manifest=@{@"schemaVersion":@1,@"id":identifier ?: @"",@"name":name ?: @"",@"version":@"1.0.0",@"main":@"backend.js",
        @"description":@"新建的插件草稿；请先审阅，再单独授权与启动。",@"permissions":@[],@"contributes":@{}};
    NSData *data=[NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingPrettyPrinted|NSJSONWritingSortedKeys error:error];
    if (!data) return nil;
    return APPreparePlugin([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding],
        @"// 插件草稿，不会自动启用。\nmodule.exports = { activate(ctx) {\n  // 在这里实现所需能力，并在清单中明确声明。\n} };\n",error);
}

@interface APPluginManagementDocument ()
@property (nonatomic,weak) APPluginManagementDataStore *owner;
@property (nonatomic,copy) NSData *bytes;
@property (nonatomic) BOOL exists;
@property (nonatomic) struct stat fileStat;
- (instancetype)initWithOwner:(APPluginManagementDataStore *)owner bytes:(NSData *)bytes exists:(BOOL)exists stat:(struct stat)st;
@end
@implementation APPluginManagementDocument
- (instancetype)initWithOwner:(APPluginManagementDataStore *)owner bytes:(NSData *)bytes exists:(BOOL)exists stat:(struct stat)st {
    if ((self=[super init])) { _owner=owner; _bytes=bytes.copy; _exists=exists; _fileStat=st; _JSON=[[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding]; }
    return self;
}
@end
@implementation APPluginManagementDataStore {
    int _rootFD,_directoryFD;
    NSURL *_rootURL;
    NSString *_canonical;
    struct stat _rootStat,_directoryStat;
}
- (instancetype)initWithDataRootURL:(NSURL *)root error:(NSError **)error {
    if (error) *error=nil;
    if ((self=[super init])) {
        _rootFD=-1; _directoryFD=-1; _rootURL=root.copy;
        NSString *canonical=nil;
        _rootFD=OpenRoot(root,&canonical,&_rootStat);
        _canonical=canonical;
        if (_rootFD < 0) { Failed(error,@"管理数据根不是当前用户的安全真实目录。"); return nil; }
        BOOL created=mkdirat(_rootFD,"PluginManagement",0700) == 0;
        if (!created && errno != EEXIST) { Failed(error,@"不能建立插件管理数据目录。"); return nil; }
        _directoryFD=openat(_rootFD,"PluginManagement",O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        if (_directoryFD < 0 || fstat(_directoryFD,&_directoryStat) || !Directory(_directoryStat) ||
            !Named(_rootFD,@"PluginManagement",_directoryStat,NO) || (created && fsync(_rootFD))) {
            Failed(error,@"插件管理目录无效或同步失败，保留现场。"); return nil;
        }
    }
    return self;
}
- (void)dealloc { if (_directoryFD >= 0) close(_directoryFD); if (_rootFD >= 0) close(_rootFD); }
- (BOOL)ap_check:(NSError **)error {
    struct stat st,named;
    if (fstat(_rootFD,&st) || !Identity(st,_rootStat) || !Directory(st) ||
        lstat(_rootURL.path.fileSystemRepresentation,&named) || !Identity(st,named) ||
        lstat(_canonical.fileSystemRepresentation,&named) || !Identity(st,named) ||
        fstat(_directoryFD,&st) || !Identity(st,_directoryStat) || !Directory(st) || !Named(_rootFD,@"PluginManagement",st,NO))
        return Failed(error,@"插件管理目录已换绑，请重新读取。");
    return YES;
}
- (APPluginManagementDocument *)ap_read:(NSError **)error {
    BOOL missing=NO; struct stat st={0};
    NSData *data=Read(_directoryFD,@"state.json",APPluginJSONLimit,&missing,&st);
    if (!data && !missing) { Failed(error,@"插件源或配置文件无法读取，原数据仍在；禁止用空状态覆盖。"); return nil; }
    if (missing) data=[@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    NSString *text=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    id value=text ? APPluginParseJSON(text,NULL) : nil;
    if (![value isKindOfClass:NSDictionary.class] || ![[text dataUsingEncoding:NSUTF8StringEncoding] isEqual:data]) {
        Failed(error,@"插件管理文档损坏、重复键或超限，原文件保持不变。"); return nil;
    }
    if (![self ap_check:error]) return nil;
    return [[APPluginManagementDocument alloc] initWithOwner:self bytes:data exists:!missing stat:st];
}
- (APPluginManagementDocument *)readDocument:(NSError **)error {
    if (error) *error=nil;
    @synchronized(self) {
        if (![self ap_check:error]) return nil;
        if (flock(_directoryFD,LOCK_EX|LOCK_NB)) { Failed(error,@"其他插件管理操作正在进行。"); return nil; }
        @try { return [self ap_read:error]; } @finally { flock(_directoryFD,LOCK_UN); }
    }
}
- (APPluginManagementDocument *)writeJSON:(NSString *)JSON replacingDocument:(APPluginManagementDocument *)document error:(NSError **)error {
    if (error) *error=nil;
    @synchronized(self) {
        if (document.class != APPluginManagementDocument.class || document.owner != self ||
            ![APPluginParseJSON(JSON,NULL) isKindOfClass:NSDictionary.class] || ![self ap_check:error]) {
            Failed(error,@"管理文档确认无效或新内容超限，请重新读取。"); return nil;
        }
        if (flock(_directoryFD,LOCK_EX|LOCK_NB)) { Failed(error,@"其他插件管理操作正在进行。"); return nil; }
        @try {
            APPluginManagementDocument *current=[self ap_read:error];
            if (!current) return nil;
            if (current.exists != document.exists || ![current.bytes isEqual:document.bytes] || (document.exists && !Snapshot(current.fileStat,document.fileStat))) {
                Failed(error,@"源或配置已被其他操作修改，请重新读取后再保存。"); return nil;
            }
            NSData *data=[JSON dataUsingEncoding:NSUTF8StringEncoding];
            NSString *stage=[@".write-" stringByAppendingString:NSUUID.UUID.UUIDString]; struct stat staged={0};
            if (!WriteNew(_directoryFD,stage,data,&staged) || ![self ap_check:error]) { Failed(error,@"新配置尚未发布；暂存失败现场已保留。"); return nil; }
            // 发布前再读一遍；交换后验证移出的对象，未知文件不获得清理授权。
            current=[self ap_read:error];
            if (!current || current.exists != document.exists || ![current.bytes isEqual:document.bytes] || (document.exists && !Snapshot(current.fileStat,document.fileStat))) {
                Failed(error,@"发布前配置已改变；没有覆盖未知对象，暂存保留。"); return nil;
            }
            unsigned int flags=document.exists ? RENAME_SWAP : RENAME_EXCL;
            if (renameatx_np(_directoryFD,stage.fileSystemRepresentation,_directoryFD,"state.json",flags)) { Failed(error,@"配置发布失败；现场保留，请重新读取。"); return nil; }
            if (document.exists) {
                BOOL missing=NO; struct stat displaced={0}; NSData *old=Read(_directoryFD,stage,APPluginJSONLimit,&missing,&displaced);
                if (!old || !Identity(displaced,document.fileStat) || ![old isEqual:document.bytes]) {
                    if (Named(_directoryFD,@"state.json",staged,NO)) renameatx_np(_directoryFD,stage.fileSystemRepresentation,_directoryFD,"state.json",RENAME_SWAP);
                    Failed(error,@"配置发布瞬间发生冲突；没有删除移出对象，请重新读取。"); return nil;
                }
                if (!Named(_directoryFD,stage,displaced,YES) || unlinkat(_directoryFD,stage.fileSystemRepresentation,0)) {
                    Failed(error,@"配置可能已保存，但旧快照回收失败；现场保留，请重新读取。"); return nil;
                }
            }
            if (fsync(_directoryFD) || ![self ap_check:error]) { Failed(error,@"配置可能已保存但同步未确认，请重新读取。"); return nil; }
            APPluginManagementDocument *result=[self ap_read:error];
            if (!result || ![result.bytes isEqual:data]) { Failed(error,@"配置写后回读未确认，请重新读取。"); return nil; }
            return result;
        } @finally { flock(_directoryFD,LOCK_UN); }
    }
}
@end

@interface APPluginPackageExport ()
- (nullable instancetype)initWithBytes:(NSData *)bytes temporaryRoot:(NSURL *)root error:(NSError **)error;
@end
@implementation APPluginPackageExport {
    int _parentFD,_directoryFD;
    NSString *_directoryName;
    struct stat _directoryStat,_fileStat;
    NSData *_bytes;
    NSURL *_parentURL;
    NSString *_parentCanonical;
    struct stat _parentStat;
    BOOL _finished;
}
- (BOOL)ap_checkExportRoot {
    struct stat current,named;
    return fstat(_parentFD,&current) == 0 && Identity(current,_parentStat) && Directory(current) &&
        lstat(_parentURL.path.fileSystemRepresentation,&named) == 0 && Identity(current,named) &&
        lstat(_parentCanonical.fileSystemRepresentation,&named) == 0 && Identity(current,named);
}
- (instancetype)initWithBytes:(NSData *)bytes temporaryRoot:(NSURL *)root error:(NSError **)error {
    if ((self=[super init])) {
        _parentFD=-1; _directoryFD=-1; NSString *canonical=nil; struct stat parent={0};
        _parentFD=OpenRoot(root,&canonical,&parent);
        _parentURL=root.copy; _parentCanonical=canonical; _parentStat=parent;
        if (_parentFD < 0) { Failed(error,@"临时根不是安全的真实目录。"); return nil; }
        _directoryName=[@"plugin-export-" stringByAppendingString:NSUUID.UUID.UUIDString];
        if (mkdirat(_parentFD,_directoryName.fileSystemRepresentation,0700)) { Failed(error,@"不能建立独占导出目录。"); return nil; }
        _directoryFD=openat(_parentFD,_directoryName.fileSystemRepresentation,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        if (_directoryFD < 0 || fstat(_directoryFD,&_directoryStat) || !Directory(_directoryStat) || !Named(_parentFD,_directoryName,_directoryStat,NO) ||
            !WriteNew(_directoryFD,@"plugin.zip",bytes,&_fileStat) || fsync(_directoryFD) || ![self ap_checkExportRoot]) { Failed(error,@"ZIP 导出写入失败或临时根换绑；未回收不确定现场。"); return nil; }
        _bytes=bytes.copy;
        _URL=[[NSURL fileURLWithPath:canonical isDirectory:YES] URLByAppendingPathComponent:[_directoryName stringByAppendingPathComponent:@"plugin.zip"]];
    }
    return self;
}
- (void)dealloc { if (_directoryFD >= 0) close(_directoryFD); if (_parentFD >= 0) close(_parentFD); }
- (BOOL)finish:(NSError **)error {
    if (error) *error=nil;
    @synchronized(self) {
        if (_finished) return YES;
        BOOL missing=NO; struct stat st={0};
        NSData *data=Read(_directoryFD,@"plugin.zip",APPluginPanelArchiveLimit,&missing,&st);
        if (![self ap_checkExportRoot] || !Named(_parentFD,_directoryName,_directoryStat,NO) || !data || !Snapshot(st,_fileStat) || ![data isEqual:_bytes])
            return Failed(error,@"导出文件已改变，保留现场而不删除未知内容。");
        if (unlinkat(_directoryFD,"plugin.zip",0) || !Named(_parentFD,_directoryName,_directoryStat,NO) || unlinkat(_parentFD,_directoryName.fileSystemRepresentation,AT_REMOVEDIR))
            return Failed(error,@"本次导出回收未完成，目录保持原样；不递归清理。");
        _finished=YES; return YES;
    }
}
@end
APPluginPackageExport *APExportManagedPlugin(APPluginStore *store, APPluginRecord *record, NSURL *temporaryRoot, NSError **error) {
    if (error) *error=nil;
    APPreparedPlugin *plugin=[store preparedPluginForRecord:record error:error];
    if (!plugin) return nil;
    NSMutableDictionary *files=[plugin.ap_panelFiles ?: @{} mutableCopy];
    files[@"manifest.json"]=[plugin.ap_manifestJSON dataUsingEncoding:NSUTF8StringEncoding];
    files[@"backend.js"]=[plugin.ap_entrySource dataUsingEncoding:NSUTF8StringEncoding];
    NSData *zip=APPluginWritePackageArchive(files,error);
    if (!zip || ![store validateRecord:record error:error]) return nil;
    return [[APPluginPackageExport alloc] initWithBytes:zip temporaryRoot:temporaryRoot error:error];
}
