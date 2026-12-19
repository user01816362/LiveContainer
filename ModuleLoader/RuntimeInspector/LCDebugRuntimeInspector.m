//
//  LCDebugRuntimeInspector.m
//  ModuleLoader
//
//  100% JIT-less read-only runtime, dyld, Objective-C metadata, and sandbox/keychain
//  diagnostics inspector for LiveContainer Debug Agent.
//

@import Foundation;
@import UIKit;
@import QuartzCore;
@import Security;

#import "LCDebugRuntimeInspector.h"
#import "LCDebugObjectRegistry.h"
#import "../NetworkEngine/LCDebugNetworkTypes.h"

#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// MARK: - Unhooked dyld Accessors

static uint32_t (*gLCRIOrigImageCount)(void) = NULL;
static const char *(*gLCRIOrigImageName)(uint32_t) = NULL;
static const struct mach_header *(*gLCRIOrigImageHeader)(uint32_t) = NULL;
static intptr_t (*gLCRIOrigImageSlide)(uint32_t) = NULL;

static void LCRIResolveDyldPointersOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        uint32_t (**pCount)(void) = (uint32_t (**)(void))dlsym(RTLD_DEFAULT, "orig_dyld_image_count");
        const char *(**pName)(uint32_t) = (const char *(**)(uint32_t))dlsym(RTLD_DEFAULT, "orig_dyld_get_image_name");
        const struct mach_header *(**pHdr)(uint32_t) = (const struct mach_header *(**)(uint32_t))dlsym(RTLD_DEFAULT, "orig_dyld_get_image_header");
        intptr_t (**pSlide)(uint32_t) = (intptr_t (**)(uint32_t))dlsym(RTLD_DEFAULT, "orig_dyld_get_image_vmaddr_slide");
        if (pCount && *pCount) gLCRIOrigImageCount = *pCount;
        if (pName && *pName) gLCRIOrigImageName = *pName;
        if (pHdr && *pHdr) gLCRIOrigImageHeader = *pHdr;
        if (pSlide && *pSlide) gLCRIOrigImageSlide = *pSlide;
    });
}

static uint32_t LCRIDyldImageCount(void) {
    LCRIResolveDyldPointersOnce();
    return gLCRIOrigImageCount ? gLCRIOrigImageCount() : _dyld_image_count();
}

static const char *LCRIDyldImageName(uint32_t idx) {
    LCRIResolveDyldPointersOnce();
    return gLCRIOrigImageName ? gLCRIOrigImageName(idx) : _dyld_get_image_name(idx);
}

static const struct mach_header *LCRIDyldImageHeader(uint32_t idx) {
    LCRIResolveDyldPointersOnce();
    return gLCRIOrigImageHeader ? gLCRIOrigImageHeader(idx) : _dyld_get_image_header(idx);
}

static intptr_t LCRIDyldImageSlide(uint32_t idx) {
    LCRIResolveDyldPointersOnce();
    return gLCRIOrigImageSlide ? gLCRIOrigImageSlide(idx) : _dyld_get_image_vmaddr_slide(idx);
}

// MARK: - Formatting & Sanitization Helpers

static NSString *LCRIFormatISO8601Date(NSDate * _Nullable date) {
    if (![date isKindOfClass:NSDate.class]) {
        return @"";
    }
    static NSISO8601DateFormatter *formatter = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        formatter = [[NSISO8601DateFormatter alloc] init];
    });
    @synchronized(formatter) {
        return [formatter stringFromDate:date] ?: @"";
    }
}

static id LCRISanitizeJSONValue(id _Nullable obj, NSUInteger depth) {
    if (!obj || obj == (id)kCFNull) {
        return NSNull.null;
    }
    if (depth > 8) {
        return @"<MaxDepth>";
    }
    if ([obj isKindOfClass:NSString.class]) {
        return obj;
    }
    if ([obj isKindOfClass:NSNumber.class]) {
        double v = ((NSNumber *)obj).doubleValue;
        if (isnan(v) || isinf(v)) {
            return @(0);
        }
        return obj;
    }
    if ([obj isKindOfClass:NSDate.class]) {
        return LCRIFormatISO8601Date((NSDate *)obj);
    }
    if ([obj isKindOfClass:NSData.class]) {
        NSData *d = (NSData *)obj;
        return [NSString stringWithFormat:@"<Data %lu bytes>", (unsigned long)d.length];
    }
    if ([obj isKindOfClass:NSURL.class]) {
        return ((NSURL *)obj).absoluteString ?: @"";
    }
    if ([obj isKindOfClass:NSArray.class]) {
        NSArray *src = (NSArray *)obj;
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:MIN(src.count, (NSUInteger)200)];
        NSUInteger count = 0;
        for (id item in src) {
            if (count >= 200) break;
            [arr addObject:LCRISanitizeJSONValue(item, depth + 1)];
            count++;
        }
        return arr;
    }
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *src = (NSDictionary *)obj;
        NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithCapacity:MIN(src.count, (NSUInteger)200)];
        __block NSUInteger count = 0;
        [src enumerateKeysAndObjectsUsingBlock:^(id key, id val, BOOL *stop) {
            if (count >= 200) {
                *stop = YES;
                return;
            }
            NSString *keyStr = [key isKindOfClass:NSString.class] ? (NSString *)key : [key description];
            if (keyStr) {
                dict[keyStr] = LCRISanitizeJSONValue(val, depth + 1);
                count++;
            }
        }];
        return dict;
    }
    return [obj description] ?: @"";
}

static NSString *LCRIStringValue(id _Nullable value) {
    if (!value || value == (id)kCFNull) {
        return @"";
    }
    if ([value isKindOfClass:NSString.class]) {
        return (NSString *)value;
    }
    if ([value isKindOfClass:NSData.class]) {
        NSData *d = (NSData *)value;
        NSString *utf8 = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        if (utf8 && [utf8 rangeOfString:@"\0"].location == NSNotFound) {
            return utf8;
        }
        return LCDebugFormatHexPreview(d, 64);
    }
    return [value description] ?: @"";
}

static NSString *LCRIFormatSlideHex(intptr_t slide) {
    if (slide < 0) {
        unsigned long long mag = (unsigned long long)(-(slide + 1)) + 1ULL;
        return [NSString stringWithFormat:@"-0x%llx", mag];
    }
    return [NSString stringWithFormat:@"0x%llx", (unsigned long long)slide];
}

static NSString *LCRIExtractMachOUUID(const struct mach_header * _Nullable hdr) {
    if (!hdr) {
        return @"";
    }
    const uint8_t *cmdStart = NULL;
    uint32_t ncmds = 0;
    uint32_t sizeofcmds = 0;

    if (hdr->magic == MH_MAGIC_64) {
        const struct mach_header_64 *hdr64 = (const struct mach_header_64 *)hdr;
        ncmds = hdr64->ncmds;
        sizeofcmds = hdr64->sizeofcmds;
        cmdStart = (const uint8_t *)hdr64 + sizeof(struct mach_header_64);
    } else if (hdr->magic == MH_MAGIC) {
        ncmds = hdr->ncmds;
        sizeofcmds = hdr->sizeofcmds;
        cmdStart = (const uint8_t *)hdr + sizeof(struct mach_header);
    } else {
        return @"";
    }

    if (ncmds == 0 || ncmds > 8192 || sizeofcmds == 0 || sizeofcmds > (4U * 1024U * 1024U)) {
        return @"";
    }

    const uint8_t *cursor = cmdStart;
    const uint8_t *end = cmdStart + sizeofcmds;
    for (uint32_t i = 0; i < ncmds; i++) {
        if ((size_t)(end - cursor) < sizeof(struct load_command)) {
            break;
        }
        const struct load_command *lc = (const struct load_command *)cursor;
        if (lc->cmdsize < sizeof(struct load_command) || (size_t)(end - cursor) < (size_t)lc->cmdsize) {
            break;
        }
        if (lc->cmd == LC_UUID && lc->cmdsize >= sizeof(struct uuid_command)) {
            const struct uuid_command *uc = (const struct uuid_command *)lc;
            const uint8_t *u = uc->uuid;
            return [NSString stringWithFormat:
                    @"%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
                    u[0], u[1], u[2], u[3],
                    u[4], u[5],
                    u[6], u[7],
                    u[8], u[9],
                    u[10], u[11], u[12], u[13], u[14], u[15]];
        }
        cursor += lc->cmdsize;
    }
    return @"";
}

static NSDictionary<NSString *, id> *LCRIMethodDescriptor(Method method, BOOL isClassMethod) {
    SEL sel = method_getName(method);
    NSString *selName = sel ? @(sel_getName(sel)) : @"";
    const char *rawEnc = method_getTypeEncoding(method);
    NSString *typeEncoding = rawEnc ? @(rawEnc) : @"";
    IMP imp = method_getImplementation(method);
    void *impPtr = (void *)imp;
#if __has_feature(ptrauth_calls)
    if (impPtr) {
        impPtr = ptrauth_strip(impPtr, ptrauth_key_function_pointer);
    }
#endif
    NSString *impHex = impPtr
        ? [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)impPtr]
        : @"0x0";

    NSString *image = @"";
    NSString *offsetHex = @"";
    NSString *symbol = @"";
    if (impPtr) {
        Dl_info dlInfo;
        memset(&dlInfo, 0, sizeof(dlInfo));
        if (dladdr(impPtr, &dlInfo) != 0) {
            if (dlInfo.dli_fname) {
                image = @(dlInfo.dli_fname);
            }
            if (dlInfo.dli_fbase && (uintptr_t)impPtr >= (uintptr_t)dlInfo.dli_fbase) {
                uintptr_t off = (uintptr_t)impPtr - (uintptr_t)dlInfo.dli_fbase;
                offsetHex = [NSString stringWithFormat:@"0x%llx", (unsigned long long)off];
            }
            if (dlInfo.dli_sname) {
                symbol = @(dlInfo.dli_sname);
            }
        }
    }

    NSString *prefix = isClassMethod ? @"+" : @"-";
    return @{
        @"selector": selName,
        @"kind": isClassMethod ? @"class" : @"instance",
        @"signature": [NSString stringWithFormat:@"%@%@", prefix, selName],
        @"typeEncoding": typeEncoding,
        @"imp": impHex,
        @"image": image,
        @"offset": offsetHex,
        @"symbol": symbol
    };
}

static NSString *LCRIReadableAccessible(id _Nullable accessibleObj) {
    if (![accessibleObj isKindOfClass:NSString.class]) {
        return @"";
    }
    NSString *raw = (NSString *)accessibleObj;
    if ([raw isEqualToString:(__bridge NSString *)kSecAttrAccessibleWhenUnlocked]) return @"WhenUnlocked";
    if ([raw isEqualToString:(__bridge NSString *)kSecAttrAccessibleAfterFirstUnlock]) return @"AfterFirstUnlock";
    if ([raw isEqualToString:(__bridge NSString *)kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly]) return @"WhenPasscodeSetThisDeviceOnly";
    if ([raw isEqualToString:(__bridge NSString *)kSecAttrAccessibleWhenUnlockedThisDeviceOnly]) return @"WhenUnlockedThisDeviceOnly";
    if ([raw isEqualToString:(__bridge NSString *)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) return @"AfterFirstUnlockThisDeviceOnly";
    return raw;
}

static NSArray<NSDictionary<NSString *, id> *> *LCRICaptureKeychainItems(BOOL redact, NSMutableDictionary<NSString *, NSNumber *> * _Nullable outCountsByClass) {
    NSArray<NSArray *> *secClasses = @[
        @[(__bridge id)kSecClassGenericPassword, @"genericPassword"],
        @[(__bridge id)kSecClassInternetPassword, @"internetPassword"],
        @[(__bridge id)kSecClassCertificate, @"certificate"],
        @[(__bridge id)kSecClassKey, @"key"],
        @[(__bridge id)kSecClassIdentity, @"identity"]
    ];

    NSMutableArray<NSDictionary<NSString *, id> *> *results = [NSMutableArray array];
    const NSUInteger kMaxTotalItems = 150;

    for (NSArray *spec in secClasses) {
        id secClass = spec[0];
        NSString *classLabel = spec[1];
        NSUInteger classCount = 0;

        NSMutableDictionary *query = [@{
            (__bridge id)kSecClass: secClass,
            (__bridge id)kSecReturnAttributes: @YES,
            (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitAll,
            (__bridge id)kSecUseAuthenticationUI: (__bridge id)kSecUseAuthenticationUISkip
        } mutableCopy];

        BOOL canRequestData = !redact &&
            (secClass == (__bridge id)kSecClassGenericPassword ||
             secClass == (__bridge id)kSecClassInternetPassword ||
             secClass == (__bridge id)kSecClassCertificate ||
             secClass == (__bridge id)kSecClassKey);
        if (canRequestData) {
            query[(__bridge id)kSecReturnData] = @YES;
        }

        CFTypeRef resultRef = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &resultRef);
        if (st != errSecSuccess && canRequestData) {
            [query removeObjectForKey:(__bridge id)kSecReturnData];
            resultRef = NULL;
            st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &resultRef);
        }

        if (st == errSecSuccess && resultRef) {
            id bridged = CFBridgingRelease(resultRef);
            NSArray *items = [bridged isKindOfClass:NSArray.class]
                ? (NSArray *)bridged
                : ([bridged isKindOfClass:NSDictionary.class] ? @[bridged] : nil);
            for (id rawItem in items) {
                if (![rawItem isKindOfClass:NSDictionary.class]) continue;
                classCount++;
                if (results.count >= kMaxTotalItems) continue;
                NSDictionary *item = (NSDictionary *)rawItem;

                NSString *account = LCRIStringValue(item[(__bridge id)kSecAttrAccount]);
                NSString *service = LCRIStringValue(item[(__bridge id)kSecAttrService]);
                if (service.length == 0) {
                    service = LCRIStringValue(item[(__bridge id)kSecAttrServer]);
                }
                if (service.length == 0) {
                    service = LCRIStringValue(item[(__bridge id)kSecAttrApplicationTag]);
                }
                NSString *accessGroup = LCRIStringValue(item[(__bridge id)kSecAttrAccessGroup]);
                NSString *label = LCRIStringValue(item[(__bridge id)kSecAttrLabel]);
                NSString *accessible = LCRIReadableAccessible(item[(__bridge id)kSecAttrAccessible]);
                NSString *creationDate = LCRIFormatISO8601Date(item[(__bridge id)kSecAttrCreationDate]);
                BOOL synchronizable = [item[(__bridge id)kSecAttrSynchronizable] boolValue];

                NSString *valStr = redact
                    ? @"<Redacted — disable Redact Sensitive Data to view>"
                    : @"";
                if (!redact) {
                    NSData *vData = [item[(__bridge id)kSecValueData] isKindOfClass:NSData.class]
                        ? (NSData *)item[(__bridge id)kSecValueData]
                        : nil;
                    if (vData.length > 0) {
                        NSString *utf8 = [[NSString alloc] initWithData:vData encoding:NSUTF8StringEncoding];
                        if (utf8 && [utf8 rangeOfString:@"\0"].location == NSNotFound) {
                            valStr = utf8.length > 512 ? [[utf8 substringToIndex:512] stringByAppendingString:@"…"] : utf8;
                        } else {
                            valStr = LCDebugFormatHexPreview(vData, 256);
                        }
                    } else if ([classLabel isEqualToString:@"certificate"] ||
                               [classLabel isEqualToString:@"key"] ||
                               [classLabel isEqualToString:@"identity"]) {
                        valStr = [NSString stringWithFormat:@"<%@ metadata only>", classLabel];
                    }
                }

                [results addObject:@{
                    @"secClass": classLabel,
                    @"account": account ?: @"",
                    @"service": service ?: @"",
                    @"accessGroup": accessGroup ?: @"",
                    @"accessible": accessible ?: @"",
                    @"label": label ?: @"",
                    @"creationDate": creationDate ?: @"",
                    @"synchronizable": @(synchronizable),
                    @"value": valStr ?: @""
                }];
            }
        }
        if (outCountsByClass) {
            outCountsByClass[classLabel] = @(classCount);
        }
    }

    return results;
}

static NSArray<NSDictionary<NSString *, id> *> *LCRICaptureCookies(BOOL redact) {
    NSArray<NSHTTPCookie *> *cookies = NSHTTPCookieStorage.sharedHTTPCookieStorage.cookies ?: @[];
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray arrayWithCapacity:MIN(cookies.count, (NSUInteger)200)];
    for (NSHTTPCookie *cookie in cookies) {
        if (out.count >= 200) break;
        NSString *val = redact ? @"<Redacted>" : (cookie.value ?: @"");
        if (!redact && val.length > 256) {
            val = [[val substringToIndex:256] stringByAppendingString:@"…"];
        }
        [out addObject:@{
            @"domain": cookie.domain ?: @"",
            @"name": cookie.name ?: @"",
            @"path": cookie.path ?: @"/",
            @"isSecure": @(cookie.isSecure),
            @"isHTTPOnly": @(cookie.isHTTPOnly),
            @"isSessionOnly": @(cookie.isSessionOnly),
            @"expiresDate": LCRIFormatISO8601Date(cookie.expiresDate),
            @"value": val
        }];
    }
    return out;
}

static NSDictionary<NSString *, id> *LCRICaptureURLCacheSummary(void) {
    NSURLCache *cache = NSURLCache.sharedURLCache;
    return @{
        @"memoryUsage": @(cache.currentMemoryUsage),
        @"memoryCapacity": @(cache.memoryCapacity),
        @"diskUsage": @(cache.currentDiskUsage),
        @"diskCapacity": @(cache.diskCapacity)
    };
}

static NSDictionary<NSString *, id> *LCRICapturePasteboardMetadata(void) {
    // Metadata only (hasStrings/hasURLs/hasImages/numberOfItems/changeCount) — never reads
    // pasteboard item contents and does not trigger paste disclosure banners.
    @try {
        UIPasteboard *pb = UIPasteboard.generalPasteboard;
        return @{
            @"hasStrings": @(pb.hasStrings),
            @"hasURLs": @(pb.hasURLs),
            @"hasImages": @(pb.hasImages),
            @"numberOfItems": @(pb.numberOfItems),
            @"changeCount": @(pb.changeCount)
        };
    } @catch (__unused NSException *ex) {
        return @{
            @"hasStrings": @NO,
            @"hasURLs": @NO,
            @"hasImages": @NO,
            @"numberOfItems": @(0),
            @"changeCount": @(0)
        };
    }
}

static NSDictionary<NSString *, id> *LCRICaptureBundleInfoSummary(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSDictionary<NSString *, id> *info = bundle.infoDictionary ?: @{};

    NSMutableArray<NSString *> *urlSchemes = [NSMutableArray array];
    NSArray *urlTypes = [info[@"CFBundleURLTypes"] isKindOfClass:NSArray.class] ? info[@"CFBundleURLTypes"] : nil;
    for (id item in urlTypes) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSArray *schemes = [item[@"CFBundleURLSchemes"] isKindOfClass:NSArray.class] ? item[@"CFBundleURLSchemes"] : nil;
        for (id s in schemes) {
            if ([s isKindOfClass:NSString.class] && ((NSString *)s).length > 0) {
                [urlSchemes addObject:(NSString *)s];
            }
        }
    }

    NSArray<NSString *> *sortedKeys = [[info allKeys] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    if (sortedKeys.count > 100) {
        sortedKeys = [sortedKeys subarrayWithRange:NSMakeRange(0, 100)];
    }

    return @{
        @"bundleIdentifier": bundle.bundleIdentifier ?: @"",
        @"bundleName": LCRIStringValue(info[@"CFBundleName"]),
        @"displayName": LCRIStringValue(info[@"CFBundleDisplayName"]),
        @"shortVersion": LCRIStringValue(info[@"CFBundleShortVersionString"]),
        @"bundleVersion": LCRIStringValue(info[@"CFBundleVersion"]),
        @"executableName": LCRIStringValue(info[@"CFBundleExecutable"]),
        @"minimumOSVersion": LCRIStringValue(info[@"MinimumOSVersion"]),
        @"sdkName": LCRIStringValue(info[@"DTSDKName"]),
        @"urlSchemes": urlSchemes,
        @"totalKeyCount": @(info.count),
        @"keys": sortedKeys ?: @[]
    };
}

static NSDictionary<NSString *, id> *LCRICaptureProcessInfoSummary(void) {
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    NSString *thermal = @"unknown";
    switch (pi.thermalState) {
        case NSProcessInfoThermalStateNominal: thermal = @"nominal"; break;
        case NSProcessInfoThermalStateFair: thermal = @"fair"; break;
        case NSProcessInfoThermalStateSerious: thermal = @"serious"; break;
        case NSProcessInfoThermalStateCritical: thermal = @"critical"; break;
    }
    unsigned long long physBytes = pi.physicalMemory;
    double physMB = (double)physBytes / (1024.0 * 1024.0);
    return @{
        @"processName": pi.processName ?: @"",
        @"processIdentifier": @(pi.processIdentifier),
        @"operatingSystemVersionString": pi.operatingSystemVersionString ?: @"",
        @"thermalState": thermal,
        @"physicalMemory": @(physBytes),
        @"physicalMemoryMB": @(round(physMB * 10.0) / 10.0),
        @"processorCount": @(pi.processorCount),
        @"activeProcessorCount": @(pi.activeProcessorCount),
        @"lowPowerModeEnabled": @(pi.lowPowerModeEnabled),
        @"systemUptime": @(round(pi.systemUptime * 10.0) / 10.0)
    };
}

// MARK: - LCDebugRuntimeInspector

@implementation LCDebugRuntimeInspector

+ (NSArray<NSDictionary<NSString *, id> *> *)captureLoadedDylibs {
    uint32_t count = LCRIDyldImageCount();
    NSMutableArray<NSDictionary<NSString *, id> *> *arr = [NSMutableArray arrayWithCapacity:count];
    for (uint32_t i = 0; i < count; i++) {
        const char *name = LCRIDyldImageName(i);
        const struct mach_header *hdr = LCRIDyldImageHeader(i);
        if (!name || !hdr) continue;
        intptr_t slide = LCRIDyldImageSlide(i);
        NSString *path = @(name);
        BOOL isSystem = [path hasPrefix:@"/System/"] || [path hasPrefix:@"/usr/lib/"];
        NSString *uuid = LCRIExtractMachOUUID(hdr);
        [arr addObject:@{
            @"index": @(i),
            @"base": [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)hdr],
            @"slide": LCRIFormatSlideHex(slide),
            @"uuid": uuid ?: @"",
            @"path": path,
            @"name": path.lastPathComponent ?: path,
            @"isSystem": @(isSystem)
        }];
    }
    return arr;
}

+ (NSArray<NSString *> *)searchObjCClassesWithQuery:(nullable NSString *)query
                                        imageFilter:(nullable NSString *)imageFilter {
    return [self searchObjCClassesWithQuery:query imageFilter:imageFilter limit:250];
}

+ (NSArray<NSString *> *)searchObjCClassesWithQuery:(nullable NSString *)query
                                        imageFilter:(nullable NSString *)imageFilter
                                              limit:(NSUInteger)limit {
    NSUInteger cappedLimit = MAX((NSUInteger)1, MIN((NSUInteger)1000, limit));
    unsigned int total = 0;
    Class *classes = objc_copyClassList(&total);
    if (!classes) {
        return @[];
    }
    NSMutableArray<NSString *> *matches = [NSMutableArray array];
    NSString *trimmedQuery = [query stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *lowerQuery = trimmedQuery.lowercaseString;
    NSString *trimmedImage = [imageFilter stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *lowerImage = trimmedImage.lowercaseString;
    BOOL appOnlyShortcut = [lowerImage isEqualToString:@"@app"] || [lowerImage isEqualToString:@"__app__"];

    for (unsigned int i = 0; i < total; i++) {
        Class cls = classes[i];
        if (!LCDebugIsSafeObjCClass(cls)) continue;

        if (lowerImage.length > 0) {
            const char *img = class_getImageName(cls);
            if (!img || img[0] == '\0') continue;
            NSString *imgStr = @(img);
            if (appOnlyShortcut) {
                if ([imgStr hasPrefix:@"/System/"] || [imgStr hasPrefix:@"/usr/lib/"]) {
                    continue;
                }
            } else if (![imgStr.lowercaseString containsString:lowerImage]) {
                continue;
            }
        }

        const char *cname = class_getName(cls);
        if (!cname) continue;
        NSString *name = @(cname);
        if (lowerQuery.length == 0 || [name.lowercaseString containsString:lowerQuery]) {
            [matches addObject:name];
            if (matches.count >= cappedLimit) break;
        }
    }
    free(classes);
    return matches;
}

+ (NSDictionary<NSString *, id> *)inspectObjCClassWithName:(NSString *)className {
    if (className.length == 0) {
        return @{ @"error": @"Missing class name" };
    }
    Class cls = objc_lookUpClass(className.UTF8String);
    if (!cls || !LCDebugIsSafeObjCClass(cls)) {
        return @{ @"error": @"Class unavailable or unsafe for inspection" };
    }

    NSMutableArray<NSString *> *compatMethods = [NSMutableArray array];
    NSMutableArray<NSDictionary<NSString *, id> *> *instanceMethods = [NSMutableArray array];
    unsigned int mCount = 0;
    Method *methods = class_copyMethodList(cls, &mCount);
    if (methods) {
        for (unsigned int i = 0; i < mCount && i < 300; i++) {
            NSDictionary<NSString *, id> *desc = LCRIMethodDescriptor(methods[i], NO);
            [instanceMethods addObject:desc];
            NSString *sig = desc[@"signature"];
            if (sig.length > 0) {
                [compatMethods addObject:sig];
            }
        }
        free(methods);
    }

    NSMutableArray<NSDictionary<NSString *, id> *> *classMethods = [NSMutableArray array];
    Class metaCls = object_getClass((id)cls);
    if (metaCls && metaCls != cls) {
        unsigned int cmCount = 0;
        Method *cMethods = class_copyMethodList(metaCls, &cmCount);
        if (cMethods) {
            for (unsigned int i = 0; i < cmCount && i < 300; i++) {
                NSDictionary<NSString *, id> *desc = LCRIMethodDescriptor(cMethods[i], YES);
                [classMethods addObject:desc];
                NSString *sig = desc[@"signature"];
                if (sig.length > 0) {
                    [compatMethods addObject:sig];
                }
            }
            free(cMethods);
        }
    }

    NSMutableArray<NSString *> *protocolsArr = [NSMutableArray array];
    unsigned int protoCount = 0;
    Protocol * __unsafe_unretained *protocols = class_copyProtocolList(cls, &protoCount);
    if (protocols) {
        for (unsigned int i = 0; i < protoCount && i < 150; i++) {
            const char *pname = protocol_getName(protocols[i]);
            if (pname) {
                [protocolsArr addObject:@(pname)];
            }
        }
        free(protocols);
    }

    NSMutableArray<NSString *> *propsArr = [NSMutableArray array];
    NSMutableArray<NSDictionary<NSString *, id> *> *propDetails = [NSMutableArray array];
    unsigned int pCount = 0;
    objc_property_t *props = class_copyPropertyList(cls, &pCount);
    if (props) {
        for (unsigned int i = 0; i < pCount && i < 200; i++) {
            const char *pname = property_getName(props[i]);
            const char *pattrs = property_getAttributes(props[i]);
            if (pname) {
                NSString *nameStr = @(pname);
                [propsArr addObject:nameStr];
                [propDetails addObject:@{
                    @"name": nameStr,
                    @"attributes": pattrs ? @(pattrs) : @""
                }];
            }
        }
        free(props);
    }

    NSMutableArray<NSString *> *ivarsArr = [NSMutableArray array];
    NSMutableArray<NSDictionary<NSString *, id> *> *ivarDetails = [NSMutableArray array];
    unsigned int iCount = 0;
    Ivar *ivars = class_copyIvarList(cls, &iCount);
    if (ivars) {
        for (unsigned int i = 0; i < iCount && i < 200; i++) {
            const char *iname = ivar_getName(ivars[i]);
            const char *itype = ivar_getTypeEncoding(ivars[i]);
            ptrdiff_t offset = ivar_getOffset(ivars[i]);
            if (iname) {
                NSString *nameStr = @(iname);
                [ivarsArr addObject:nameStr];
                [ivarDetails addObject:@{
                    @"name": nameStr,
                    @"typeEncoding": itype ? @(itype) : @"",
                    @"offset": @(offset),
                    @"offsetHex": [NSString stringWithFormat:@"0x%tx", offset]
                }];
            }
        }
        free(ivars);
    }

    Class superCls = class_getSuperclass(cls);
    const char *img = class_getImageName(cls);

    return @{
        @"class": className,
        @"superclass": superCls ? @(class_getName(superCls)) : @"nil",
        @"image": img ? @(img) : @"",
        @"instanceSize": @(class_getInstanceSize(cls)),
        @"protocols": protocolsArr,
        @"methods": compatMethods,
        @"instanceMethods": instanceMethods,
        @"classMethods": classMethods,
        @"properties": propsArr,
        @"propertyDetails": propDetails,
        @"ivars": ivarsArr,
        @"ivarDetails": ivarDetails
    };
}

+ (NSDictionary<NSString *, id> *)captureRuntimeDiagnosticsRedacted:(BOOL)redact {
    const char *homeEnv = getenv("HOME");
    NSString *home = homeEnv ? @(homeEnv) : NSHomeDirectory();
    NSDictionary *defaultsDict = [NSUserDefaults.standardUserDefaults dictionaryRepresentation] ?: @{};

    NSMutableDictionary<NSString *, NSNumber *> *keychainCounts = [NSMutableDictionary dictionary];
    NSArray<NSDictionary<NSString *, id> *> *keychainItems = LCRICaptureKeychainItems(redact, keychainCounts);
    NSArray<NSDictionary<NSString *, id> *> *cookies = LCRICaptureCookies(redact);
    NSDictionary<NSString *, id> *urlCache = LCRICaptureURLCacheSummary();
    NSDictionary<NSString *, id> *pasteboard = LCRICapturePasteboardMetadata();
    NSDictionary<NSString *, id> *bundleInfo = LCRICaptureBundleInfoSummary();
    NSDictionary<NSString *, id> *processInfo = LCRICaptureProcessInfoSummary();

    return @{
        @"ok": @YES,
        @"redacted": @(redact),
        @"sandboxHome": home ?: @"",
        @"userDefaultsCount": @(defaultsDict.count),
        @"keychainCountsByClass": keychainCounts,
        @"keychainItems": keychainItems,
        @"cookies": cookies,
        @"urlCache": urlCache,
        @"pasteboard": pasteboard,
        @"bundleInfo": bundleInfo,
        @"processInfo": processInfo
    };
}

+ (NSDictionary<NSString *, id> *)captureSandboxSummaryRedacted:(BOOL)redact {
    const char *homeEnv = getenv("HOME");
    NSString *home = homeEnv ? @(homeEnv) : NSHomeDirectory();
    NSFileManager *fm = NSFileManager.defaultManager;

    NSMutableArray<NSDictionary<NSString *, id> *> *topFiles = [NSMutableArray array];
    for (NSString *sub in @[@"Documents", @"Library/Preferences", @"Library/Caches", @"tmp"]) {
        NSString *dir = [home stringByAppendingPathComponent:sub];
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *name in items) {
            if (topFiles.count >= 160) break;
            NSString *full = [dir stringByAppendingPathComponent:name];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
            [topFiles addObject:@{
                @"path": [sub stringByAppendingPathComponent:name],
                @"size": attrs[NSFileSize] ?: @(0),
                @"type": [attrs[NSFileType] isEqualToString:NSFileTypeDirectory] ? @"dir" : @"file"
            }];
        }
    }

    NSDictionary *defaultsDict = LCRISanitizeJSONValue([NSUserDefaults.standardUserDefaults dictionaryRepresentation] ?: @{}, 0);
    NSMutableDictionary<NSString *, NSNumber *> *keychainCounts = [NSMutableDictionary dictionary];
    NSArray<NSDictionary<NSString *, id> *> *keychainItems = LCRICaptureKeychainItems(redact, keychainCounts);

    return @{
        @"home": home ?: @"",
        @"files": topFiles,
        @"userDefaults": [defaultsDict isKindOfClass:NSDictionary.class] ? defaultsDict : @{},
        @"keychainItems": keychainItems,
        @"keychainCountsByClass": keychainCounts,
        @"cookies": LCRICaptureCookies(redact),
        @"urlCache": LCRICaptureURLCacheSummary(),
        @"pasteboard": LCRICapturePasteboardMetadata(),
        @"bundleInfo": LCRICaptureBundleInfoSummary(),
        @"processInfo": LCRICaptureProcessInfoSummary()
    };
}

// MARK: - Rich View Hierarchy Capture

static NSNumber *LCRISafeRound(double val) {
    if (isnan(val) || isinf(val)) return @(0);
    return @(round(val * 100.0) / 100.0);
}

static NSDictionary<NSString *, NSNumber *> *LCRIRectDictionary(CGRect r) {
    return @{
        @"x": LCRISafeRound(r.origin.x),
        @"y": LCRISafeRound(r.origin.y),
        @"width": LCRISafeRound(r.size.width),
        @"height": LCRISafeRound(r.size.height)
    };
}

static NSDictionary<NSString *, NSNumber *> *LCRIInsetsDictionary(UIEdgeInsets ins) {
    return @{
        @"top": LCRISafeRound(ins.top),
        @"left": LCRISafeRound(ins.left),
        @"bottom": LCRISafeRound(ins.bottom),
        @"right": LCRISafeRound(ins.right)
    };
}

static NSString *LCRITruncateViewText(NSString * _Nullable text, NSUInteger maxLen) {
    if (!text) return @"";
    NSString *clean = [[text stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"]
                       stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    if (clean.length > maxLen) {
        return [[clean substringToIndex:maxLen] stringByAppendingString:@"…"];
    }
    return clean;
}

static NSString *LCRIGestureStateName(UIGestureRecognizerState state) {
    switch (state) {
        case UIGestureRecognizerStatePossible: return @"possible";
        case UIGestureRecognizerStateBegan: return @"began";
        case UIGestureRecognizerStateChanged: return @"changed";
        case UIGestureRecognizerStateEnded: return @"ended";
        case UIGestureRecognizerStateCancelled: return @"cancelled";
        case UIGestureRecognizerStateFailed: return @"failed";
    }
    return @"unknown";
}

static BOOL LCRIIsInternalDebugWindow(UIWindow *win) {
    if (!win) return YES;
    const char *cname = class_getName(win.class);
    return (!cname || strncmp(cname, "LCDebug", 7) == 0);
}

static NSArray<UIWindow *> *LCRIVisibleGuestWindows(void) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *win in ws.windows) {
            if (LCRIIsInternalDebugWindow(win)) continue;
            if (!win.isHidden && win.alpha > 0.01) {
                [result addObject:win];
            }
        }
    }
    [result sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel != b.windowLevel) {
            return (a.windowLevel > b.windowLevel) ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.isKeyWindow != b.isKeyWindow) {
            return a.isKeyWindow ? NSOrderedAscending : NSOrderedDescending;
        }
        return NSOrderedSame;
    }];
    return result;
}

static NSArray<NSDictionary<NSString *, id> *> *LCRICollectControlActions(UIControl *control,
                                                                        LCDebugObjectRegistry *registry) {
    NSMutableArray<NSDictionary<NSString *, id> *> *out = [NSMutableArray array];
    NSSet *targets = control.allTargets;
    if (targets.count == 0) return out;

    typedef struct {
        UIControlEvents mask;
        const char *label;
    } LCRIControlEventSpec;

    static const LCRIControlEventSpec kSpecs[] = {
        { UIControlEventTouchUpInside, "touchUpInside" },
        { UIControlEventTouchDown, "touchDown" },
        { UIControlEventValueChanged, "valueChanged" },
        { UIControlEventPrimaryActionTriggered, "primaryActionTriggered" },
        { UIControlEventEditingDidBegin, "editingDidBegin" },
        { UIControlEventEditingChanged, "editingChanged" },
        { UIControlEventEditingDidEnd, "editingDidEnd" },
        { UIControlEventEditingDidEndOnExit, "editingDidEndOnExit" },
        { UIControlEventTouchUpOutside, "touchUpOutside" }
    };
    const size_t specCount = sizeof(kSpecs) / sizeof(kSpecs[0]);

    for (id target in targets) {
        if (out.count >= 24) break;
        if (!target || target == NSNull.null) continue;
        Class tCls = object_getClass(target);
        NSString *tClassName = tCls ? @(class_getName(tCls)) : @"Object";
        NSString *tHandle = [registry registerObject:target];
        for (size_t i = 0; i < specCount && out.count < 24; i++) {
            NSArray<NSString *> *actions = [control actionsForTarget:target forControlEvent:kSpecs[i].mask];
            if (actions.count > 0) {
                [out addObject:@{
                    @"targetHandle": tHandle,
                    @"targetClass": tClassName,
                    @"event": @(kSpecs[i].label),
                    @"actions": actions
                }];
            }
        }
    }
    return out;
}

static NSArray<NSString *> *LCRIResponderChainForView(UIView *view) {
    NSMutableArray<NSString *> *chain = [NSMutableArray arrayWithCapacity:8];
    UIResponder *cursor = view.nextResponder;
    int hops = 0;
    while (cursor && hops < 10) {
        NSString *cname = NSStringFromClass(cursor.class);
        if (cname) [chain addObject:cname];
        cursor = cursor.nextResponder;
        hops++;
    }
    return chain;
}

static NSDictionary<NSString *, id> *LCRISerializeRichViewNode(UIView *view,
                                                               UIWindow *window,
                                                               NSInteger depth,
                                                               NSInteger maxDepth,
                                                               NSInteger *budget,
                                                               NSInteger *nodesVisited,
                                                               NSString * _Nullable __autoreleasing *activeFirstResponderHandle,
                                                               LCDebugObjectRegistry *registry) {
    if (!view || *budget <= 0) {
        return @{};
    }
    (*budget)--;
    (*nodesVisited)++;

    NSString *viewHandle = [registry registerObject:view];
    BOOL isFirstResp = view.isFirstResponder;
    if (isFirstResp && activeFirstResponderHandle && *activeFirstResponderHandle == nil) {
        *activeFirstResponderHandle = viewHandle;
    }

    CGRect frameInWin = [view convertRect:view.bounds toView:window];
    NSArray<NSLayoutConstraint *> *constraints = view.constraints ?: @[];
    NSMutableArray<NSString *> *constraintDescs = [NSMutableArray arrayWithCapacity:MIN(constraints.count, (NSUInteger)12)];
    for (NSUInteger i = 0; i < constraints.count && i < 12; i++) {
        NSLayoutConstraint *c = constraints[i];
        NSString *desc = c.description ?: @"";
        [constraintDescs addObject:LCRITruncateViewText(desc, 120)];
    }

    NSArray<UIGestureRecognizer *> *gestures = view.gestureRecognizers ?: @[];
    NSMutableArray<NSDictionary<NSString *, id> *> *gestureList = [NSMutableArray arrayWithCapacity:gestures.count];
    for (UIGestureRecognizer *gr in gestures) {
        [gestureList addObject:@{
            @"handle": [registry registerObject:gr],
            @"className": NSStringFromClass(gr.class) ?: @"UIGestureRecognizer",
            @"enabled": @(gr.isEnabled),
            @"state": LCRIGestureStateName(gr.state)
        }];
    }

    CALayer *layer = view.layer;
    NSDictionary<NSString *, id> *layerInfo = @{
        @"cornerRadius": LCRISafeRound(layer ? layer.cornerRadius : 0.0),
        @"borderWidth": LCRISafeRound(layer ? layer.borderWidth : 0.0),
        @"shadowOpacity": LCRISafeRound(layer ? (double)layer.shadowOpacity : 0.0),
        @"zPosition": LCRISafeRound(layer ? layer.zPosition : 0.0)
    };

    NSMutableDictionary<NSString *, id> *node = [@{
        @"handle": viewHandle,
        @"ptr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)(__bridge void *)view],
        @"className": NSStringFromClass(view.class) ?: @"UIView",
        @"frame": LCRIRectDictionary(view.frame),
        @"frameInWindow": LCRIRectDictionary(frameInWin),
        @"safeAreaInsets": LCRIInsetsDictionary(view.safeAreaInsets),
        @"hidden": @(view.isHidden),
        @"alpha": LCRISafeRound(view.alpha),
        @"userInteractionEnabled": @(view.isUserInteractionEnabled),
        @"tag": @(view.tag),
        @"isFirstResponder": @(isFirstResp),
        @"hasAmbiguousLayout": @(view.hasAmbiguousLayout),
        @"constraintsCount": @(constraints.count),
        @"constraints": constraintDescs,
        @"gestureRecognizers": gestureList,
        @"layer": layerInfo,
        @"responderChain": LCRIResponderChainForView(view)
    } mutableCopy];

    // Owning UIViewController attribution
    if ([view.nextResponder isKindOfClass:UIViewController.class]) {
        UIViewController *vc = (UIViewController *)view.nextResponder;
        node[@"viewController"] = @{
            @"handle": [registry registerObject:vc],
            @"ptr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)(__bridge void *)vc],
            @"className": NSStringFromClass(vc.class) ?: @"UIViewController",
            @"title": vc.title ? LCRITruncateViewText(vc.title, 120) : @""
        };
    }

    // UIControl target-action mapping
    if ([view isKindOfClass:UIControl.class]) {
        node[@"controlActions"] = LCRICollectControlActions((UIControl *)view, registry);
    }

    // Text, placeholder, and font metadata
    NSString *textVal = nil;
    NSString *placeholderVal = nil;
    UIFont *fontVal = nil;
    if ([view isKindOfClass:UILabel.class]) {
        UILabel *lbl = (UILabel *)view;
        textVal = lbl.text;
        fontVal = lbl.font;
    } else if ([view isKindOfClass:UITextField.class]) {
        UITextField *tf = (UITextField *)view;
        textVal = tf.isSecureTextEntry ? @"<secure>" : tf.text;
        placeholderVal = tf.placeholder;
        fontVal = tf.font;
    } else if ([view isKindOfClass:UITextView.class]) {
        UITextView *tv = (UITextView *)view;
        textVal = tv.isSecureTextEntry ? @"<secure>" : tv.text;
        fontVal = tv.font;
    } else if ([view isKindOfClass:UIButton.class]) {
        UIButton *btn = (UIButton *)view;
        textVal = btn.currentTitle;
        fontVal = btn.titleLabel.font;
    }

    if (textVal.length > 0) {
        node[@"text"] = LCRITruncateViewText(textVal, 200);
    }
    if (placeholderVal.length > 0) {
        node[@"placeholder"] = LCRITruncateViewText(placeholderVal, 120);
    }
    if (fontVal) {
        node[@"font"] = @{
            @"name": fontVal.fontName ?: @"",
            @"size": LCRISafeRound(fontVal.pointSize)
        };
    }

    // Accessibility metadata
    if (view.accessibilityIdentifier.length > 0) {
        node[@"accessibilityIdentifier"] = LCRITruncateViewText(view.accessibilityIdentifier, 120);
    }
    if (view.accessibilityLabel.length > 0) {
        node[@"accessibilityLabel"] = LCRITruncateViewText(view.accessibilityLabel, 160);
    }
    if (view.accessibilityValue.length > 0) {
        node[@"accessibilityValue"] = LCRITruncateViewText(view.accessibilityValue, 160);
    }

    // Recurse into subviews within maxDepth and global node budget
    NSArray<UIView *> *subviews = view.subviews ?: @[];
    if (subviews.count > 0) {
        if (depth < maxDepth && *budget > 0) {
            NSMutableArray<NSDictionary<NSString *, id> *> *children = [NSMutableArray arrayWithCapacity:subviews.count];
            NSUInteger skipped = 0;
            for (UIView *sub in subviews) {
                if (*budget <= 0) {
                    skipped++;
                    continue;
                }
                [children addObject:LCRISerializeRichViewNode(sub,
                                                              window,
                                                              depth + 1,
                                                              maxDepth,
                                                              budget,
                                                              nodesVisited,
                                                              activeFirstResponderHandle,
                                                              registry)];
            }
            node[@"subviews"] = children;
            if (skipped > 0) {
                node[@"truncatedSubviewsCount"] = @(skipped);
            }
        } else {
            node[@"truncatedSubviewsCount"] = @(subviews.count);
        }
    }

    return node;
}

+ (NSDictionary *)captureRichViewHierarchyWithMaxDepth:(NSInteger)maxDepth {
    NSInteger effectiveDepth = (maxDepth <= 0) ? 24 : MIN(maxDepth, (NSInteger)64);

    NSDictionary *(^captureBlock)(void) = ^NSDictionary *{
        LCDebugObjectRegistry *registry = [LCDebugObjectRegistry shared];
        NSArray<UIWindow *> *guestWindows = LCRIVisibleGuestWindows();
        NSMutableArray<NSDictionary<NSString *, id> *> *serializedWindows = [NSMutableArray arrayWithCapacity:guestWindows.count];
        NSInteger budget = 2000;
        NSInteger nodesVisited = 0;
        NSString *activeFirstResponderHandle = nil;

        for (UIWindow *win in guestWindows) {
            if (budget <= 0) break;
            NSString *winHandle = [registry registerObject:win];
            NSDictionary *rootVCInfo = nil;
            if (win.rootViewController) {
                UIViewController *rvc = win.rootViewController;
                rootVCInfo = @{
                    @"handle": [registry registerObject:rvc],
                    @"ptr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)(__bridge void *)rvc],
                    @"className": NSStringFromClass(rvc.class) ?: @"UIViewController",
                    @"title": rvc.title ? LCRITruncateViewText(rvc.title, 120) : @""
                };
            }
            NSDictionary *tree = LCRISerializeRichViewNode(win,
                                                           win,
                                                           0,
                                                           effectiveDepth,
                                                           &budget,
                                                           &nodesVisited,
                                                           &activeFirstResponderHandle,
                                                           registry);
            NSMutableDictionary<NSString *, id> *winEntry = [@{
                @"handle": winHandle,
                @"ptr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)(__bridge void *)win],
                @"windowClass": NSStringFromClass(win.class) ?: @"UIWindow",
                @"windowLevel": @(win.windowLevel),
                @"isKeyWindow": @(win.isKeyWindow),
                @"frame": LCRIRectDictionary(win.frame),
                @"safeAreaInsets": LCRIInsetsDictionary(win.safeAreaInsets),
                @"rootViewController": rootVCInfo ?: NSNull.null,
                @"tree": tree ?: @{}
            } mutableCopy];
            [serializedWindows addObject:winEntry];
        }

        return @{
            @"ok": @YES,
            @"maxDepth": @(effectiveDepth),
            @"windowCount": @(serializedWindows.count),
            @"nodeCount": @(nodesVisited),
            @"budgetExhausted": @(budget <= 0),
            @"activeFirstResponderHandle": activeFirstResponderHandle ?: NSNull.null,
            @"windows": serializedWindows
        };
    };

    if (NSThread.isMainThread) {
        return captureBlock();
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSDictionary *captured = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            captured = captureBlock();
        }
        dispatch_semaphore_signal(sem);
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC))) != 0) {
        return @{
            @"ok": @NO,
            @"error": @"Timed out waiting for guest main thread (2.5s).",
            @"windowCount": @(0),
            @"windows": @[]
        };
    }
    return captured ?: @{ @"ok": @NO, @"error": @"Empty view hierarchy capture." };
}

@end
