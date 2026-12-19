//
//  LCDebugMemoryPeek.h
//  ModuleLoader
//
//  100% JIT-less bounded read-only memory inspector using mach_vm_read_overwrite.
//  Never crashes on unmapped or invalid addresses.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCDebugMemoryPeek : NSObject

/// Reads `1...4096` bytes from either an absolute `addressString` (hex/decimal) OR an
/// `imageName` substring + `unslidOffsetString` (resolved via dyld header + ASLR slide).
/// Returns hex bytes, ASCII dump, formatted 16-byte hexdump, dladdr symbol/image/offset, and slide.
+ (NSDictionary<NSString *, id> *)peekWithAddressString:(nullable NSString *)addressString
                                              imageName:(nullable NSString *)imageName
                                     unslidOffsetString:(nullable NSString *)unslidOffsetString
                                                 length:(NSInteger)length;

@end

NS_ASSUME_NONNULL_END
