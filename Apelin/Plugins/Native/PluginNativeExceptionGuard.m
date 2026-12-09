#import "PluginNativeExceptionGuard.h"

@implementation PluginNativeExceptionGuard

+ (id)catching:(id (^)(void))block error:(NSString **)error {
    @try {
        return block();
    } @catch (NSException *exception) {
        if (error) {
            *error = exception.reason ?: exception.name;
        }
        return nil;
    }
}

@end