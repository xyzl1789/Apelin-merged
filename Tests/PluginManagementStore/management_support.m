// SPDX-License-Identifier: MIT
#import "../../Apelin/Plugins/Management/APPluginManagement.h"
#import "../../Apelin/Plugins/Storage/APPluginArchive.h"
#import "../../Apelin/Plugins/Runtime/APPluginInternal.h"
#import <fcntl.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

static NSUInteger count;
#define CHECK(x) do { count++; if (!(x)) { fprintf(stderr,"第 %lu 项断言失败（行 %d）: %s\n",(unsigned long)count,__LINE__,#x); return 1; } } while (0)
static BOOL Write(NSURL *url, NSString *text) { return [text writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:NULL]; }
int main(int argc,char **argv) { @autoreleasepool {
    if (argc != 2) return 64;
    NSURL *root=[NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
    CHECK([[NSFileManager defaultManager] createDirectoryAtURL:root withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:NULL]);
    NSError *error=nil;
    APPluginManagementDataStore *store=[[APPluginManagementDataStore alloc] initWithDataRootURL:root error:&error];
    CHECK(store != nil && error == nil);
    APPluginManagementDocument *first=[store readDocument:&error];
    CHECK(first != nil && [first.JSON isEqual:@"{}"]);
    APPluginManagementDocument *written=[store writeJSON:@"{\"unknown\":{\"keep\":7},\"sources\":[{\"future\":true}]}" replacingDocument:first error:&error];
    CHECK(written != nil && error == nil);
    CHECK([written.JSON containsString:@"future"] && [written.JSON containsString:@"keep"]);
    CHECK([store writeJSON:@"{}" replacingDocument:first error:&error] == nil && error != nil);
    CHECK([store writeJSON:@"{\"a\":1,\"a\":2}" replacingDocument:written error:&error] == nil);
    CHECK([store writeJSON:@"[]" replacingDocument:written error:&error] == nil);
    CHECK([store writeJSON:@"{\"x\":NaN}" replacingDocument:written error:&error] == nil);
    APPluginManagementDataStore *other=[[APPluginManagementDataStore alloc] initWithDataRootURL:root error:&error];
    CHECK(other != nil);
    CHECK([other writeJSON:@"{}" replacingDocument:written error:&error] == nil);
    NSURL *directory=[root URLByAppendingPathComponent:@"PluginManagement" isDirectory:YES];
    NSURL *state=[directory URLByAppendingPathComponent:@"state.json"];
    CHECK(Write(state,@"{\"broken\":"));
    CHECK([store readDocument:&error] == nil);
    CHECK([[NSString stringWithContentsOfURL:state encoding:NSUTF8StringEncoding error:NULL] isEqual:@"{\"broken\":"]);
    CHECK([store writeJSON:@"{}" replacingDocument:written error:&error] == nil);
    CHECK(Write(state,@"{}"));
    APPluginManagementDocument *restored=[store readDocument:&error]; CHECK(restored != nil);
    CHECK(Write(state,@"{}"));
    CHECK([store writeJSON:@"{\"x\":1}" replacingDocument:restored error:&error] == nil);
    CHECK(unlink(state.path.fileSystemRepresentation) == 0);
    NSURL *external=[root URLByAppendingPathComponent:@"external.json"];
    CHECK(Write(external,@"{\"secret\":true}"));
    CHECK(symlink(external.path.fileSystemRepresentation,state.path.fileSystemRepresentation) == 0);
    CHECK([store readDocument:&error] == nil);
    CHECK(unlink(state.path.fileSystemRepresentation) == 0);
    CHECK(link(external.path.fileSystemRepresentation,state.path.fileSystemRepresentation) == 0);
    CHECK([store readDocument:&error] == nil);
    CHECK(unlink(state.path.fileSystemRepresentation) == 0);
    CHECK(mkfifo(state.path.fileSystemRepresentation,0600) == 0);
    CHECK([store readDocument:&error] == nil);
    CHECK(unlink(state.path.fileSystemRepresentation) == 0);
    CHECK(Write(state,@"{}"));
    CHECK(chmod(state.path.fileSystemRepresentation,0666) == 0);
    CHECK([store readDocument:&error] == nil);
    CHECK(chmod(state.path.fileSystemRepresentation,0600) == 0);
    int lock=open(directory.path.fileSystemRepresentation,O_RDONLY|O_DIRECTORY);
    CHECK(lock >= 0 && flock(lock,LOCK_EX|LOCK_NB) == 0);
    CHECK([store readDocument:&error] == nil);
    CHECK(flock(lock,LOCK_UN) == 0); close(lock);
    CHECK([store readDocument:&error] != nil);
    NSString *huge=[@"a" stringByPaddingToLength:70000 withString:@"a" startingAtIndex:0];
    CHECK(Write(state,[NSString stringWithFormat:@"{\"s\":\"%@\"}",huge]));
    CHECK([store readDocument:&error] == nil);
    CHECK(Write(state,@"{}"));
    NSURL *moved=[root URLByAppendingPathComponent:@"PluginManagement-old"];
    CHECK(rename(directory.path.fileSystemRepresentation,moved.path.fileSystemRepresentation) == 0);
    CHECK([[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:NULL]);
    CHECK([store readDocument:&error] == nil);
    APPluginManagementDataStore *newStore=[[APPluginManagementDataStore alloc] initWithDataRootURL:root error:&error];
    CHECK(newStore != nil && [newStore readDocument:&error] != nil);

    APPreparedPlugin *draft=APCreateManagedPlugin(@"com.xyzl.draft",@"中文插件草稿",&error);
    CHECK(draft != nil && [draft.identifier isEqual:@"com.xyzl.draft"] && draft.requestedCapabilities.count == 0);
    CHECK(APCreateManagedPlugin(@"../escape",@"无效",&error) == nil);
    CHECK(APCreateManagedPlugin(@"com.xyzl.empty",@"",&error) == nil);
    NSMutableDictionary *files=[draft.ap_panelFiles ?: @{} mutableCopy];
    files[@"manifest.json"]=[draft.ap_manifestJSON dataUsingEncoding:NSUTF8StringEncoding];
    files[@"backend.js"]=[draft.ap_entrySource dataUsingEncoding:NSUTF8StringEncoding];
    NSData *zip=APPluginWritePackageArchive(files,&error);
    if (!zip) fprintf(stderr,"ZIP 准备失败：%s，文件=%s\n",error.localizedDescription.UTF8String,files.description.UTF8String);
    CHECK(zip != nil);
    NSMutableDictionary *badFiles=[files mutableCopy];
    badFiles[@"ui/index.html"]=[@"<html>孤立资源</html>" dataUsingEncoding:NSUTF8StringEncoding];
    CHECK(APPluginWritePackageArchive(badFiles,&error) == nil);
    for (NSString *invalid in @[@"[]", @"null", @"1", @"\"text\"", @"{\"ui\":null}", @"{\"ui\":[]}", @"{\"ui\":{}}", @"{\"ui\":{\"entry\":\"backend.js\"}}", @"{\"ui\":{\"entry\":\"ui/missing.html\"}}"] ) {
        badFiles=[files mutableCopy];
        badFiles[@"manifest.json"]=[invalid dataUsingEncoding:NSUTF8StringEncoding];
        CHECK(APPluginWritePackageArchive(badFiles,&error) == nil);
    }
    NSMutableDictionary *validPanel=[files mutableCopy];
    validPanel[@"ui/index.html"]=[@"<html>审核资源</html>" dataUsingEncoding:NSUTF8StringEncoding];
    validPanel[@"manifest.json"]=[@"{\"ui\":{\"entry\":\"ui/index.html\"}}" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *panelZIP=APPluginWritePackageArchive(validPanel,&error);
    CHECK(panelZIP != nil && [APPluginReadPackageZIP(panelZIP,&error) isEqual:validPanel]);
    APPreparedPlugin *frozen=APPrepareManagedPluginArchive(zip,@"com.xyzl.draft",@"1.0.0",&error);
    CHECK(frozen != nil && [frozen.reviewDigest isEqual:draft.reviewDigest]);
    CHECK(APPrepareManagedPluginArchive(zip,@"other.plugin",@"1.0.0",&error) == nil);
    CHECK(APPrepareManagedPluginArchive(zip,@"com.xyzl.draft",@"9.0.0",&error) == nil);
    NSMutableData *damaged=[zip mutableCopy]; ((uint8_t *)damaged.mutableBytes)[40] ^= 1;
    CHECK(APPrepareManagedPluginArchive(damaged,nil,nil,&error) == nil);
    APPluginStore *pluginStore=[[APPluginStore alloc] initWithDataRootURL:root createIfMissing:YES error:&error];
    CHECK(pluginStore != nil && [pluginStore installPreparedPlugin:draft replacing:nil error:&error]);
    APPluginRecord *record=[pluginStore snapshotForIdentifier:draft.identifier error:&error]; CHECK(record != nil && !record.enabled);
    APPluginPackageExport *export=APExportManagedPlugin(pluginStore,record,root,&error);
    CHECK(export != nil && error == nil);
    NSData *exportData=[NSData dataWithContentsOfURL:export.URL];
    CHECK([APPluginReadPackageZIP(exportData,&error) isEqual:files]);
    CHECK([export finish:&error] && [export finish:&error]);
    CHECK(![[NSFileManager defaultManager] fileExistsAtPath:export.URL.path]);
    APPluginPackageExport *changed=APExportManagedPlugin(pluginStore,record,root,&error); CHECK(changed != nil);
    CHECK(Write(changed.URL,@"未知替换对象"));
    CHECK(![changed finish:&error]);
    CHECK([[NSFileManager defaultManager] fileExistsAtPath:changed.URL.path]);
    CHECK([pluginStore disableRecord:record error:&error]);
    CHECK(APExportManagedPlugin(pluginStore,record,root,&error) == nil);
    APPluginRecord *newRecord=[pluginStore snapshotForIdentifier:draft.identifier error:&error]; CHECK(newRecord != nil);
    CHECK([pluginStore authorizeRecord:newRecord reviewedDigest:newRecord.reviewDigest capabilities:newRecord.requestedCapabilities error:&error]);
    APPluginRecord *enabled=[pluginStore snapshotForIdentifier:draft.identifier error:&error]; CHECK(enabled.enabled);
    APPluginPackageExport *authorizedExport=APExportManagedPlugin(pluginStore,enabled,root,&error); CHECK(authorizedExport != nil);
    NSDictionary *authorizedFiles=APPluginReadPackageZIP([NSData dataWithContentsOfURL:authorizedExport.URL],&error);
    CHECK(authorizedFiles.count == 2 && authorizedFiles[@"authorization.json"] == nil);
    CHECK([authorizedExport finish:&error]);
    APPluginManagementSession *session=[[APPluginManagementSession alloc] initWithStore:pluginStore];
    APPluginManagementReview *review=[session reviewRecord:enabled action:APPluginManagementActionDisable error:&error];
    CHECK(review != nil && [review.reviewedManifestJSON isEqual:draft.ap_manifestJSON] && [review.reviewedEntrySource isEqual:draft.ap_entrySource]);
    CHECK(review.reviewedResourcePaths.count == 0);
    APPluginPackageExport *sameBytes=APExportManagedPlugin(pluginStore,enabled,root,&error); CHECK(sameBytes != nil);
    CHECK([exportData writeToURL:sameBytes.URL options:0 error:&error]);
    CHECK(![sameBytes finish:&error]);
    NSURL *temporary=[root URLByAppendingPathComponent:@"Temporary" isDirectory:YES];
    CHECK([[NSFileManager defaultManager] createDirectoryAtURL:temporary withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:&error]);
    APPluginPackageExport *rootChanged=APExportManagedPlugin(pluginStore,enabled,temporary,&error); CHECK(rootChanged != nil);
    NSURL *oldTemporary=[root URLByAppendingPathComponent:@"Temporary-old" isDirectory:YES];
    CHECK(rename(temporary.path.fileSystemRepresentation,oldTemporary.path.fileSystemRepresentation) == 0);
    CHECK([[NSFileManager defaultManager] createDirectoryAtURL:temporary withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:&error]);
    CHECK(![rootChanged finish:&error]);

    // 两个合法实例各自读快照后竞争：第一份发布，第二份必须拒绝旧修订。
    APPluginManagementDataStore *writerA=[[APPluginManagementDataStore alloc] initWithDataRootURL:root error:&error];
    APPluginManagementDataStore *writerB=[[APPluginManagementDataStore alloc] initWithDataRootURL:root error:&error];
    APPluginManagementDocument *snapshotA=[writerA readDocument:&error], *snapshotB=[writerB readDocument:&error];
    CHECK(snapshotA != nil && snapshotB != nil);
    APPluginManagementDocument *published=[writerA writeJSON:@"{\"unknown\":{\"version\":2},\"sources\":[{\"future\":true}]}" replacingDocument:snapshotA error:&error];
    CHECK(published != nil);
    CHECK([writerB writeJSON:@"{\"sources\":[]}" replacingDocument:snapshotB error:&error] == nil);
    CHECK([[[writerB readDocument:&error] JSON] isEqual:published.JSON]);
    APPluginManagementDocument *currentDocument=[writerA readDocument:&error];
    NSString *oversizedDocument=[NSString stringWithFormat:@"{\"oversize\":\"%@\"}",huge];
    CHECK([writerA writeJSON:oversizedDocument replacingDocument:currentDocument error:&error] == nil);
    CHECK([[[writerA readDocument:&error] JSON] isEqual:published.JSON]);

    // 临时根符号链接本身不成为可用根；不跟随来源目录或导出内容的链接。
    NSURL *linkedRoot=[root URLByAppendingPathComponent:@"linked-root" isDirectory:YES];
    CHECK(symlink(root.path.fileSystemRepresentation,linkedRoot.path.fileSystemRepresentation) == 0);
    CHECK([[APPluginManagementDataStore alloc] initWithDataRootURL:linkedRoot error:&error] == nil);
    CHECK(APExportManagedPlugin(pluginStore,enabled,linkedRoot,&error) == nil);
    APPluginPackageExport *linkedExport=APExportManagedPlugin(pluginStore,enabled,root,&error); CHECK(linkedExport != nil);
    NSURL *savedExport=[[linkedExport.URL URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"original.zip"];
    CHECK(rename(linkedExport.URL.path.fileSystemRepresentation,savedExport.path.fileSystemRepresentation) == 0);
    CHECK(symlink(external.path.fileSystemRepresentation,linkedExport.URL.path.fileSystemRepresentation) == 0);
    CHECK(![linkedExport finish:&error]);
    CHECK([[NSString stringWithContentsOfURL:external encoding:NSUTF8StringEncoding error:NULL] isEqual:@"{\"secret\":true}"]);
    CHECK([[NSFileManager defaultManager] fileExistsAtPath:savedExport.path]);
    APPluginPackageExport *hardExport=APExportManagedPlugin(pluginStore,enabled,root,&error); CHECK(hardExport != nil);
    NSURL *hardAlias=[root URLByAppendingPathComponent:@"export-hardlink.zip"];
    CHECK(link(hardExport.URL.path.fileSystemRepresentation,hardAlias.path.fileSystemRepresentation) == 0);
    CHECK(![hardExport finish:&error]);
    CHECK([[NSFileManager defaultManager] fileExistsAtPath:hardAlias.path]);
    APPluginPackageExport *extraExport=APExportManagedPlugin(pluginStore,enabled,root,&error); CHECK(extraExport != nil);
    NSURL *unknown=[[extraExport.URL URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"unknown.txt"];
    CHECK(Write(unknown,@"未知文件必须保留"));
    CHECK(![extraExport finish:&error]);
    CHECK([[NSString stringWithContentsOfURL:unknown encoding:NSUTF8StringEncoding error:NULL] isEqual:@"未知文件必须保留"]);
    NSMutableData *mutableInput=[zip mutableCopy];
    APPreparedPlugin *inputFrozen=APPrepareManagedPluginArchive(mutableInput,@"com.xyzl.draft",@"1.0.0",&error); CHECK(inputFrozen != nil);
    memset(mutableInput.mutableBytes,0,mutableInput.length);
    CHECK([inputFrozen.reviewDigest isEqual:draft.reviewDigest] && [inputFrozen.ap_manifestJSON isEqual:draft.ap_manifestJSON] && [inputFrozen.ap_entrySource isEqual:draft.ap_entrySource]);
    printf("管理文档与冻结归档：%lu 项断言通过。\n",(unsigned long)count);
    return 0;
} }
