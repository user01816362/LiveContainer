#import <Foundation/Foundation.h>
#import "Hooks.h"
#import <objc/runtime.h>
#include <stdatomic.h>

@implementation NSString(LiveContainer)
- (NSString *)lc_realpath {
    // stringByResolvingSymlinksInPath does not fully resolve symlink, and some apps will crash without /private prefix
    char result[PATH_MAX];
    if (!self.fileSystemRepresentation || !realpath(self.fileSystemRepresentation, result)) {
        return self;
    }
    return [NSString stringWithUTF8String:result];
}
@end
@implementation NSBundle(LiveContainer)
// Built-in initWith* will strip out the /private prefix, which could crash certain apps
// This initializer replicates +[NSBundle mainBundle] to solve this issue
- (instancetype)initWithPathForMainBundle:(NSString *)path {
    if (!path) return nil;
    CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:path.lc_realpath];
    CFBundleRef newCFBundle = CFBundleCreate(NULL, url);
    if (!newCFBundle) return nil;

    self = [self initWithPath:path];
    if (!self) {
        CFRelease(newCFBundle);
        return nil;
    }

    Ivar ivar = class_getInstanceVariable(self.class, "_cfBundle");
    if (ivar) {
        ptrdiff_t offset = ivar_getOffset(ivar);
        _Atomic(CFBundleRef) *slot = (_Atomic(CFBundleRef) *)((uint8_t *)(__bridge void *)self + offset);
        CFRetain(newCFBundle);
        CFBundleRef oldCFBundle = atomic_exchange_explicit(slot, newCFBundle, memory_order_acq_rel);
        if (oldCFBundle) {
            CFRelease(oldCFBundle);
        }
    }
    CFRelease(newCFBundle);
    return self;
}
@end
