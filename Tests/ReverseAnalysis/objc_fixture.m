/* 自有离线样本；构造函数故意中止，测试不得加载或执行它。 */
#import <Foundation/Foundation.h>

typedef struct { double x; double y; } RAVector;
@protocol RASampleBase
- (long long)add:(long long)left to:(long long)right;
@end
@protocol RASampleProtocol <RASampleBase>
@property(nonatomic, copy) NSString *title;
@optional
- (void)notify:(id)sender;
+ (BOOL)available;
@end
@interface RASampleParent : NSObject
- (int)parentValue;
@end
@implementation RASampleParent
- (int)parentValue { return 7; }
@end
@interface RASampleSubject : RASampleParent <RASampleProtocol>
@property(nonatomic, copy) NSString *title;
@property(nonatomic, weak) id<RASampleBase> delegate;
@property(nonatomic, readonly, getter=isReady) BOOL ready;
@property(class, nonatomic, readonly) NSString *kind;
- (RAVector)scale:(double)value;
- (void)consume:(const int *)values completion:(void (^)(int))completion;
@end
@implementation RASampleSubject
- (long long)add:(long long)left to:(long long)right { return left + right; }
- (BOOL)isReady { return YES; }
+ (NSString *)kind { return @"自有样本"; }
- (RAVector)scale:(double)value { return (RAVector){value, value * 2}; }
- (void)consume:(const int *)values completion:(void (^)(int))completion { if (completion) completion(values ? *values : 0); }
@end
@interface NSObject (RASampleDebug)
- (NSString *)debugName;
+ (unsigned int)debugCount;
@end
@implementation NSObject (RASampleDebug)
- (NSString *)debugName { return @"离线声明"; }
+ (unsigned int)debugCount { return 3; }
@end
__attribute__((constructor)) static void mustNeverLoad(void) { __builtin_trap(); }
