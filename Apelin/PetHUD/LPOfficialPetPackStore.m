// SPDX-License-Identifier: MIT
#import "LPOfficialPetPackStore.h"
#import "LPOfficialPetPackInternal.h"

@implementation LPOfficialPetPackStore {
    LPPetPackStore *_store;
}
- (instancetype)initWithDataRootURL:(NSURL *)dataRoot createIfMissing:(BOOL)create error:(NSError **)error {
    if ((self = [super init])) {
        _store = [[LPPetPackStore alloc] initWithDataRootURL:dataRoot createIfMissing:create officialOverrides:YES error:error];
        if (!_store) return nil;
    }
    return self;
}
- (LPPetPackListing *)readListing:(NSError **)error { return [_store readListing:error]; }
- (LPPetPackRecord *)snapshotForIdentifier:(NSString *)identifier error:(NSError **)error {
    return [_store snapshotForIdentifier:identifier error:error];
}
- (BOOL)installPreparedPack:(LPPreparedPetPack *)pack replacing:(LPPetPackRecord *)record error:(NSError **)error {
    return [_store installPreparedPack:pack replacing:record error:error];
}
- (BOOL)removeRecord:(LPPetPackRecord *)record error:(NSError **)error { return [_store removeRecord:record error:error]; }
- (BOOL)validateRecord:(LPPetPackRecord *)record error:(NSError **)error { return [_store validateRecord:record error:error]; }
@end
