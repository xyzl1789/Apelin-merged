/* 离线 ObjC 类型渲染；不加载样本，不调用目标运行时。 */
#import <Foundation/Foundation.h>

BOOL RAObjCIdentifier(NSString *text);
void RAObjCWarning(NSMutableArray<NSString *> *warnings, NSString *text);
@interface RAObjCTypeContext : NSObject
@property(nonatomic, strong) NSMutableArray<NSString *> *warnings;
@property(nonatomic, strong) NSMutableSet<NSString *> *classes;
@property(nonatomic, strong) NSMutableSet<NSString *> *protocols;
@end
NSString *RAObjCType(NSString *encoding, NSString *name, RAObjCTypeContext *context);
NSString *RAObjCMethod(NSString *selector, NSString *encoding, BOOL classMethod, RAObjCTypeContext *context);
NSString *RAObjCProperty(NSString *name, NSString *attributes, BOOL classProperty, RAObjCTypeContext *context);
