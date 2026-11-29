/* 有界、只读的 Mach-O 元数据视图；地址均为磁盘静态地址。 */
#import "Runtime.h"

@interface RAObjCMachO : NSObject
@property(nonatomic, strong, readonly) NSArray<NSDictionary *> *sections;
- (instancetype)initWithData:(NSData *)data call:(RACall *)call;
- (uint32_t)u32:(uint64_t)offset;
- (uint64_t)u64:(uint64_t)offset;
- (uint64_t)fileOffset:(uint64_t)address length:(uint64_t)length;
- (id)pointer:(uint64_t)address;
- (uint64_t)localPointer:(uint64_t)address;
- (NSString *)string:(uint64_t)address;
- (NSString *)pointedString:(uint64_t)address;
- (void)check;
@end
