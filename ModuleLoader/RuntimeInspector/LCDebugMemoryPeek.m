//
//  LCDebugMemoryPeek.m
//  ModuleLoader
//
//  100% JIT-less bounded read-only memory inspector using mach_vm_read_overwrite.
//

@import Foundation;

#import "LCDebugMemoryPeek.h"

#include <dlfcn.h>
#include <errno.h>
#include <mach-o/dyld.h>
#include <TargetConditionals.h>
#include <mach/mach.h>
#if !TARGET_OS_IPHONE && __has_include(<mach/mach_vm.h>)
#include <mach/mach_vm.h>
#else
extern kern_return_t mach_vm_read_overwrite(
    vm_map_t target_task,
    mach_vm_address_t address,
    mach_vm_size_t size,
    mach_vm_address_t data,
    mach_vm_size_t *outsize
);
#endif
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static const NSUInteger kLCDebugMemPeekMinBytes = 1;
static const NSUInteger kLCDebugMemPeekDefaultBytes = 64;
static const NSUInteger kLCDebugMemPeekMaxBytes = 4096;

// MARK: - Unhooked dyld Accessors

static uint32_t (*gLCMPOrigImageCount)(void) = NULL;
static const char *(*gLCMPOrigImageName)(uint32_t) = NULL;
static const struct mach_header *(*gLCMPOrigImageHeader)(uint32_t) = NULL;
static intptr_t (*gLCMPOrigImageSlide)(uint32_t) = NULL;

static void LCMPResolveDyldOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        uint32_t (**pCount)(void) = (uint32_t (**)(void))dlsym(RTLD_DEFAULT, "orig_dyld_image_count");
        const char *(**pName)(uint32_t) = (const char *(**)(uint32_t))dlsym(RTLD_DEFAULT, "orig_dyld_get_image_name");
        const struct mach_header *(**pHdr)(uint32_t) = (const struct mach_header *(**)(uint32_t))dlsym(RTLD_DEFAULT, "orig_dyld_get_image_header");
        intptr_t (**pSlide)(uint32_t) = (intptr_t (**)(uint32_t))dlsym(RTLD_DEFAULT, "orig_dyld_get_image_vmaddr_slide");
        if (pCount && *pCount) gLCMPOrigImageCount = *pCount;
        if (pName && *pName) gLCMPOrigImageName = *pName;
        if (pHdr && *pHdr) gLCMPOrigImageHeader = *pHdr;
        if (pSlide && *pSlide) gLCMPOrigImageSlide = *pSlide;
    });
}

static uint32_t LCMPDyldImageCount(void) {
    LCMPResolveDyldOnce();
    return gLCMPOrigImageCount ? gLCMPOrigImageCount() : _dyld_image_count();
}

static const char *LCMPDyldImageName(uint32_t idx) {
    LCMPResolveDyldOnce();
    return gLCMPOrigImageName ? gLCMPOrigImageName(idx) : _dyld_get_image_name(idx);
}

static const struct mach_header *LCMPDyldImageHeader(uint32_t idx) {
    LCMPResolveDyldOnce();
    return gLCMPOrigImageHeader ? gLCMPOrigImageHeader(idx) : _dyld_get_image_header(idx);
}

static intptr_t LCMPDyldImageSlide(uint32_t idx) {
    LCMPResolveDyldOnce();
    return gLCMPOrigImageSlide ? gLCMPOrigImageSlide(idx) : _dyld_get_image_vmaddr_slide(idx);
}

// MARK: - Helpers

static BOOL LCMPParseUInt64(NSString * _Nullable raw, uint64_t *outValue) {
    if (!raw || !outValue) return NO;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) return NO;
    const char *cstr = trimmed.UTF8String;
    if (!cstr || cstr[0] == '-' || cstr[0] == '+') return NO;
    errno = 0;
    char *endPtr = NULL;
    int base = (trimmed.length >= 2 && (cstr[0] == '0' && (cstr[1] == 'x' || cstr[1] == 'X'))) ? 16 : 0;
    unsigned long long parsed = strtoull(cstr, &endPtr, base);
    if (errno != 0 || endPtr == cstr || *endPtr != '\0') {
        return NO;
    }
    *outValue = (uint64_t)parsed;
    return YES;
}

static NSString *LCMPFormatSlideHex(intptr_t slide) {
    if (slide < 0) {
        unsigned long long mag = (unsigned long long)(-(slide + 1)) + 1ULL;
        return [NSString stringWithFormat:@"-0x%llx", mag];
    }
    return [NSString stringWithFormat:@"0x%llx", (unsigned long long)slide];
}

static BOOL LCMPFindImageByName(NSString *query,
                                const struct mach_header **outHeader,
                                intptr_t *outSlide,
                                NSString **outPath) {
    NSString *trimmed = [query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) return NO;
    NSString *lower = trimmed.lowercaseString;

    uint32_t count = LCMPDyldImageCount();
    int bestIndex = -1;
    for (uint32_t i = 0; i < count; i++) {
        const char *name = LCMPDyldImageName(i);
        const struct mach_header *hdr = LCMPDyldImageHeader(i);
        if (!name || !hdr) continue;
        NSString *path = @(name);
        NSString *baseName = path.lastPathComponent ?: path;
        if ([baseName.lowercaseString isEqualToString:lower] || [path.lowercaseString isEqualToString:lower]) {
            bestIndex = (int)i;
            break;
        }
        if (bestIndex < 0 && [path.lowercaseString containsString:lower]) {
            bestIndex = (int)i;
        }
    }
    if (bestIndex < 0) {
        return NO;
    }
    uint32_t idx = (uint32_t)bestIndex;
    if (outHeader) *outHeader = LCMPDyldImageHeader(idx);
    if (outSlide) *outSlide = LCMPDyldImageSlide(idx);
    if (outPath) {
        const char *n = LCMPDyldImageName(idx);
        *outPath = n ? @(n) : @"";
    }
    return YES;
}

static BOOL LCMPFindSlideForImageBase(const void *imageBase, intptr_t *outSlide) {
    if (!imageBase || !outSlide) return NO;
    uint32_t count = LCMPDyldImageCount();
    for (uint32_t i = 0; i < count; i++) {
        if ((const void *)LCMPDyldImageHeader(i) == imageBase) {
            *outSlide = LCMPDyldImageSlide(i);
            return YES;
        }
    }
    return NO;
}

static void LCMPFormatBytes(const uint8_t *bytes,
                            size_t len,
                            uint64_t baseAddr,
                            NSString **outHex,
                            NSString **outAscii,
                            NSString **outHexdump) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:len * 3];
    NSMutableString *ascii = [NSMutableString stringWithCapacity:len];
    NSMutableString *dump = [NSMutableString stringWithCapacity:(len / 16 + 1) * 76];

    for (size_t i = 0; i < len; i++) {
        uint8_t b = bytes[i];
        if (i > 0) [hex appendString:@" "];
        [hex appendFormat:@"%02x", b];
        [ascii appendFormat:@"%c", (b >= 0x20 && b <= 0x7E) ? (char)b : '.'];
    }

    for (size_t row = 0; row < len; row += 16) {
        if (row > 0) [dump appendString:@"\n"];
        [dump appendFormat:@"0x%012llx: ", (unsigned long long)(baseAddr + row)];
        NSMutableString *rowAscii = [NSMutableString stringWithCapacity:16];
        for (size_t col = 0; col < 16; col++) {
            size_t idx = row + col;
            if (idx < len) {
                uint8_t b = bytes[idx];
                [dump appendFormat:@"%02x ", b];
                [rowAscii appendFormat:@"%c", (b >= 0x20 && b <= 0x7E) ? (char)b : '.'];
            } else {
                [dump appendString:@"   "];
                [rowAscii appendString:@" "];
            }
            if (col == 7) {
                [dump appendString:@" "];
            }
        }
        [dump appendFormat:@" |%@|", rowAscii];
    }

    if (outHex) *outHex = hex;
    if (outAscii) *outAscii = ascii;
    if (outHexdump) *outHexdump = dump;
}

// MARK: - LCDebugMemoryPeek

@implementation LCDebugMemoryPeek

+ (NSDictionary<NSString *, id> *)peekWithAddressString:(nullable NSString *)addressString
                                              imageName:(nullable NSString *)imageName
                                     unslidOffsetString:(nullable NSString *)unslidOffsetString
                                                 length:(NSInteger)length {
    NSUInteger reqLen = kLCDebugMemPeekDefaultBytes;
    if (length > 0) {
        reqLen = (NSUInteger)length;
    }
    if (reqLen < kLCDebugMemPeekMinBytes) reqLen = kLCDebugMemPeekMinBytes;
    if (reqLen > kLCDebugMemPeekMaxBytes) reqLen = kLCDebugMemPeekMaxBytes;

    uint64_t targetAddr = 0;
    BOOL hasSlide = NO;
    intptr_t resolvedSlide = 0;
    NSString *matchedImagePath = @"";

    NSString *trimmedAddr = [addressString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *trimmedImage = [imageName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];

    if (trimmedAddr.length > 0) {
        if (!LCMPParseUInt64(trimmedAddr, &targetAddr) || targetAddr == 0) {
            return @{
                @"ok": @NO,
                @"error": [NSString stringWithFormat:@"Invalid address '%@'. Expected non-zero hex (0x...) or decimal integer.", trimmedAddr]
            };
        }
    } else if (trimmedImage.length > 0) {
        const struct mach_header *hdr = NULL;
        if (!LCMPFindImageByName(trimmedImage, &hdr, &resolvedSlide, &matchedImagePath) || !hdr) {
            return @{
                @"ok": @NO,
                @"error": [NSString stringWithFormat:@"Loaded image matching '%@' was not found.", trimmedImage]
            };
        }
        hasSlide = YES;
        uint64_t offsetVal = 0;
        NSString *trimmedOff = [unslidOffsetString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmedOff.length > 0) {
            if (!LCMPParseUInt64(trimmedOff, &offsetVal)) {
                return @{
                    @"ok": @NO,
                    @"error": [NSString stringWithFormat:@"Invalid unslid_offset '%@'. Expected hex (0x...) or decimal integer.", trimmedOff]
                };
            }
        }
        uint64_t hdrAddr = (uint64_t)(uintptr_t)hdr;
        uint64_t preferredBase = (uint64_t)((int64_t)hdrAddr - (int64_t)resolvedSlide);
        if (preferredBase > 0 && offsetVal >= preferredBase) {
            // Treat as an unslid virtual address (e.g. 0x100004200) -> add ASLR slide.
            if (resolvedSlide >= 0) {
                if (__builtin_add_overflow(offsetVal, (uint64_t)resolvedSlide, &targetAddr)) {
                    return @{ @"ok": @NO, @"error": @"Address arithmetic overflow." };
                }
            } else {
                uint64_t negSlide = (uint64_t)(-(resolvedSlide + 1)) + 1ULL;
                if (negSlide > offsetVal) {
                    return @{ @"ok": @NO, @"error": @"Address arithmetic underflow." };
                }
                targetAddr = offsetVal - negSlide;
            }
        } else {
            // Treat as an offset relative to the loaded Mach-O header base.
            if (__builtin_add_overflow(hdrAddr, offsetVal, &targetAddr)) {
                return @{ @"ok": @NO, @"error": @"Address arithmetic overflow." };
            }
        }
    } else {
        return @{
            @"ok": @NO,
            @"error": @"Provide either 'addr' (absolute hex/decimal address) or 'image' (with optional 'unslid_offset')."
        };
    }

    uint8_t *buffer = (uint8_t *)calloc(reqLen, 1);
    if (!buffer) {
        return @{ @"ok": @NO, @"error": @"Failed to allocate temporary peek buffer." };
    }

    mach_vm_size_t bytesRead = 0;
    kern_return_t kr = mach_vm_read_overwrite(
        mach_task_self(),
        (mach_vm_address_t)targetAddr,
        (mach_vm_size_t)reqLen,
        (mach_vm_address_t)(uintptr_t)buffer,
        &bytesRead
    );

    if (kr != KERN_SUCCESS || bytesRead == 0) {
        free(buffer);
        return @{
            @"ok": @NO,
            @"address": [NSString stringWithFormat:@"0x%llx", (unsigned long long)targetAddr],
            @"length": @(reqLen),
            @"slide": hasSlide ? LCMPFormatSlideHex(resolvedSlide) : @"",
            @"image": matchedImagePath ?: @"",
            @"machError": @(kr),
            @"error": [NSString stringWithFormat:@"Unreadable or unmapped address 0x%llx (mach_vm_read_overwrite kr=%d: %s).",
                       (unsigned long long)targetAddr, kr, mach_error_string(kr) ?: "error"]
        };
    }

    size_t safeRead = (size_t)MIN((uint64_t)bytesRead, (uint64_t)reqLen);
    NSString *hexStr = @"";
    NSString *asciiStr = @"";
    NSString *hexdumpStr = @"";
    LCMPFormatBytes(buffer, safeRead, targetAddr, &hexStr, &asciiStr, &hexdumpStr);
    free(buffer);

    void *lookupPtr = (void *)(uintptr_t)targetAddr;
#if __has_feature(ptrauth_calls)
    lookupPtr = ptrauth_strip(lookupPtr, ptrauth_key_function_pointer);
#endif
    Dl_info dlInfo;
    memset(&dlInfo, 0, sizeof(dlInfo));
    NSString *symbol = @"";
    NSString *symbolAddr = @"";
    NSString *symbolOffset = @"";
    NSString *image = matchedImagePath ?: @"";
    NSString *imageBase = @"";
    NSString *imageOffset = @"";

    if (dladdr(lookupPtr, &dlInfo) != 0) {
        if (dlInfo.dli_sname) {
            symbol = @(dlInfo.dli_sname);
        }
        if (dlInfo.dli_saddr) {
            uintptr_t saddr = (uintptr_t)dlInfo.dli_saddr;
            symbolAddr = [NSString stringWithFormat:@"0x%llx", (unsigned long long)saddr];
            if ((uintptr_t)lookupPtr >= saddr) {
                symbolOffset = [NSString stringWithFormat:@"0x%llx", (unsigned long long)((uintptr_t)lookupPtr - saddr)];
            }
        }
        if (dlInfo.dli_fname) {
            image = @(dlInfo.dli_fname);
        }
        if (dlInfo.dli_fbase) {
            uintptr_t fbase = (uintptr_t)dlInfo.dli_fbase;
            imageBase = [NSString stringWithFormat:@"0x%llx", (unsigned long long)fbase];
            if ((uintptr_t)lookupPtr >= fbase) {
                imageOffset = [NSString stringWithFormat:@"0x%llx", (unsigned long long)((uintptr_t)lookupPtr - fbase)];
            }
            if (!hasSlide) {
                hasSlide = LCMPFindSlideForImageBase(dlInfo.dli_fbase, &resolvedSlide);
            }
        }
    }

    return @{
        @"ok": @YES,
        @"address": [NSString stringWithFormat:@"0x%llx", (unsigned long long)targetAddr],
        @"length": @(reqLen),
        @"bytesRead": @(safeRead),
        @"hex": hexStr ?: @"",
        @"ascii": asciiStr ?: @"",
        @"hexdump": hexdumpStr ?: @"",
        @"symbol": symbol,
        @"symbolAddress": symbolAddr,
        @"symbolOffset": symbolOffset,
        @"image": image,
        @"imageBase": imageBase,
        @"imageOffset": imageOffset,
        @"slide": hasSlide ? LCMPFormatSlideHex(resolvedSlide) : @""
    };
}

@end
