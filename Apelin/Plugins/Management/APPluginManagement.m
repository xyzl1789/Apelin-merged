// SPDX-License-Identifier: MIT
#import "APPluginManagement.h"
#import "../Runtime/APPluginInternal.h"

NSErrorDomain const APPluginManagementErrorDomain = @"com.xyzl.apelin.plugin-management";
static BOOL Reject(NSError **error, APPluginManagementError code) {
    if (error) {
        NSString *message;
        switch (code) {
            case APPluginManagementInvalidReview: message = @"确认对象无效或不属于本次管理目录，请重新读取并确认。"; break;
            case APPluginManagementReviewConsumed: message = @"本次确认已尝试提交，不能重复使用；请重新读取实际状态后再次确认。"; break;
            case APPluginManagementUncertain: message = @"写入可能已经发生，但未确认回读结果；宿主不会自动重启，请重新读取。"; break;
        }
        *error = [NSError errorWithDomain:APPluginManagementErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}
@interface APPluginManagementReview ()
@property (nonatomic, strong) APPluginManagementSession *owner;
@property (nonatomic, strong, nullable) APPreparedPlugin *prepared;
@property (nonatomic) BOOL consumed;
- (instancetype)initWithOwner:(APPluginManagementSession *)owner action:(APPluginManagementAction)action
                    prepared:(nullable APPreparedPlugin *)prepared record:(nullable APPluginRecord *)record;
@end
@implementation APPluginManagementReview
- (instancetype)initWithOwner:(APPluginManagementSession *)owner action:(APPluginManagementAction)action
                    prepared:(APPreparedPlugin *)prepared record:(APPluginRecord *)record {
    if ((self = [super init])) {
        _owner = owner; _action = action; _prepared = prepared; _previousRecord = record;
        _identifier = (prepared ? prepared.identifier : record.identifier).copy;
        _displayName = (prepared ? prepared.displayName : record.displayName).copy;
        _reviewDigest = (prepared ? prepared.reviewDigest : record.reviewDigest).copy;
        _requestedCapabilities = (prepared ? prepared.requestedCapabilities : record.requestedCapabilities).copy;
        _version = (prepared ? prepared.ap_manifest[@"version"] : record.manifest[@"version"]) ?: @"";
        _reviewedManifestJSON = prepared.ap_manifestJSON ?: @"";
        _reviewedEntrySource = prepared.ap_entrySource ?: @"";
        _reviewedResourcePaths = [prepared.ap_panelFiles.allKeys sortedArrayUsingSelector:@selector(compare:)] ?: @[];
    }
    return self;
}
@end
@interface APPluginManagementOutcome ()
- (instancetype)initWithRecord:(nullable APPluginRecord *)record removed:(BOOL)removed;
@end
@implementation APPluginManagementOutcome
- (instancetype)initWithRecord:(APPluginRecord *)record removed:(BOOL)removed {
    if ((self = [super init])) { _record = record; _removed = removed; }
    return self;
}
@end
@implementation APPluginManagementSession {
    APPluginStore *_store;
}
- (instancetype)initWithStore:(APPluginStore *)store {
    if (store.class != APPluginStore.class) return nil;
    if ((self = [super init])) _store = store;
    return self;
}
- (APPluginManagementReview *)reviewImport:(APPreparedPlugin *)prepared error:(NSError **)error {
    if (error) *error = nil;
    @synchronized (self) {
        if (prepared.class != APPreparedPlugin.class) { Reject(error, APPluginManagementInvalidReview); return nil; }
        NSError *failure = nil;
        APPluginRecord *current = [_store snapshotForIdentifier:prepared.identifier error:&failure];
        if (failure) { if (error) *error = failure; return nil; }
        return [[APPluginManagementReview alloc] initWithOwner:self action:APPluginManagementActionInstall prepared:prepared record:current];
    }
}
- (APPluginManagementReview *)reviewRecord:(APPluginRecord *)record action:(APPluginManagementAction)action error:(NSError **)error {
    if (error) *error = nil;
    @synchronized (self) {
        if (record.class != APPluginRecord.class || action < APPluginManagementActionAuthorize || action > APPluginManagementActionRemove) {
            Reject(error, APPluginManagementInvalidReview); return nil;
        }
        APPreparedPlugin *prepared = [_store preparedPluginForRecord:record error:error];
        if (!prepared) return nil;
        return [[APPluginManagementReview alloc] initWithOwner:self action:action prepared:prepared record:record];
    }
}
- (APPluginManagementOutcome *)commitReview:(APPluginManagementReview *)review error:(NSError **)error {
    if (error) *error = nil;
    @synchronized (self) {
        if (review.class != APPluginManagementReview.class || review.owner != self) { Reject(error, APPluginManagementInvalidReview); return nil; }
        if (review.consumed) { Reject(error, APPluginManagementReviewConsumed); return nil; }
        // 在任何检查或写入之前消费；异常、失效快照及发布后故障都不能沿用旧确认自动重试。
        review.consumed = YES;
        BOOL success = NO;
        switch (review.action) {
            case APPluginManagementActionInstall:
                success = [_store installPreparedPlugin:review.prepared replacing:review.previousRecord error:error]; break;
            case APPluginManagementActionAuthorize:
                success = [_store authorizeRecord:review.previousRecord reviewedDigest:review.reviewDigest capabilities:review.requestedCapabilities error:error]; break;
            case APPluginManagementActionDisable:
                success = [_store disableRecord:review.previousRecord error:error]; break;
            case APPluginManagementActionRemove:
                success = [_store removeRecord:review.previousRecord error:error]; break;
        }
        if (!success) return nil;
        NSError *failure = nil;
        APPluginRecord *current = [_store snapshotForIdentifier:review.identifier error:&failure];
        if (review.action == APPluginManagementActionRemove) {
            if (current || failure) { Reject(error, APPluginManagementUncertain); return nil; }
            return [[APPluginManagementOutcome alloc] initWithRecord:nil removed:YES];
        }
        BOOL enabled = review.action == APPluginManagementActionAuthorize;
        if (failure || !current || current.isEnabled != enabled || ![current.identifier isEqual:review.identifier] ||
            ![current.reviewDigest isEqual:review.reviewDigest] || ![current.requestedCapabilities isEqual:review.requestedCapabilities] ||
            [current.authorizationRevision isEqual:review.previousRecord.authorizationRevision] || ![_store validateRecord:current error:&failure]) {
            Reject(error, APPluginManagementUncertain); return nil;
        }
        return [[APPluginManagementOutcome alloc] initWithRecord:current removed:NO];
    }
}
@end
