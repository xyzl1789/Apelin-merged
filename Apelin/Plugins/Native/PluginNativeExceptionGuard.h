#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Swift cannot `@catch` Objective-C exceptions. Arbitrary selector invocation,
/// KVC and instantiation driven by plugins go through this guard so a thrown
/// NSException becomes a returned error instead of tearing down the app.
@interface PluginNativeExceptionGuard : NSObject
+ (nullable id)catching:(id _Nonnull (^ _Nonnull)(void))block
                  error:(NSString *_Nullable *_Nullable)error;
@end

NS_ASSUME_NONNULL_END