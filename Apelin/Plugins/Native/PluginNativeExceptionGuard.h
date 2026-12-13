#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Swift cannot `@catch` Objective-C exceptions. Arbitrary selector invocation,
/// KVC and instantiation driven by plugins go through this guard so a thrown
/// NSException becomes a returned error instead of tearing down the app.
@interface PluginNativeExceptionGuard : NSObject
+ (nullable id)catching:(id _Nonnull (^ _Nonnull)(void))block
                  error:(NSString *_Nullable *_Nullable)error;

/// 按运行时方法签名编组对象、数值、SEL及几何结构，不由插件猜测IMP签名。
+ (nullable id)invokeTarget:(id)target
                   selector:(SEL)selector
                  arguments:(NSArray *)arguments
             hasReturnValue:(BOOL *_Nullable)hasReturnValue
                      error:(NSString *_Nullable *_Nullable)error;

/// 物化延迟菜单；异常或缺少提供器时返回NO。
+ (BOOL)fulfillDeferredMenuElement:(UIMenuElement *)element
                        completion:(void (^)(NSArray<UIMenuElement *> *_Nullable elements))completion;
@end

NS_ASSUME_NONNULL_END