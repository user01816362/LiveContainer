//
//  LCDebugObjectRegistry.m
//  ModuleLoader
//
//  Clean-room AGPL-3.0 runtime object validation, bounded handle registry,
//  live ivar/property inspection, and safe read-only KVC traversal.
//

@import Foundation;
@import UIKit;
@import QuartzCore;

#import "LCDebugObjectRegistry.h"

#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <malloc/malloc.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include <TargetConditionals.h>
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

extern const uintptr_t objc_debug_isa_class_mask __attribute__((weak_import));

static const NSUInteger kLCDebugRegistryLRUCapacity = 256;
static const NSUInteger kLCDebugMaxDescriptionLength = 200;
static const NSUInteger kLCDebugMaxIvarsPerInspect = 128;
static const NSUInteger kLCDebugMaxPropertiesPerInspect = 64;
static const NSUInteger kLCDebugMaxKVCPathDepth = 16;

// MARK: - Runtime Class Cache & Pointer Validation

static os_unfair_lock gLCClassCacheLock = OS_UNFAIR_LOCK_INIT;
static CFSetRef gLCKnownClassSet = NULL;
static int gLCKnownClassCount = 0;

static uintptr_t LCDebugResolvedIsaMask(void) {
    if (&objc_debug_isa_class_mask != NULL && objc_debug_isa_class_mask != 0) {
        return objc_debug_isa_class_mask;
    }
    return (uintptr_t)0x0000000ffffffff8ULL;
}

static BOOL LCDebugIsDenylistedClassName(const char * _Nullable name) {
    if (!name || name[0] == '\0') {
        return YES;
    }
    if (strncmp(name, "_NSZombie_", 10) == 0 ||
        strncmp(name, "_CNZombie_", 10) == 0 ||
        strncmp(name, "__NSCFCalendar", 14) == 0 ||
        strcmp(name, "NSAutoreleasePool") == 0 ||
        strncmp(name, "OS_object", 9) == 0 ||
        strncmp(name, "OS_dispatch_", 12) == 0 ||
        strncmp(name, "OS_xpc_", 7) == 0 ||
        strncmp(name, "OS_os_", 6) == 0 ||
        strncmp(name, "__ARCLite__", 11) == 0 ||
        strncmp(name, "__NSGenericDeallocHandler", 25) == 0 ||
        strncmp(name, "NSPlaceholder", 13) == 0 ||
        strncmp(name, "__NSPlaceholder", 15) == 0 ||
        strncmp(name, "__NSMessageBuilder", 18) == 0 ||
        strncmp(name, "JSExport", 8) == 0 ||
        strncmp(name, "VMUArchitecture", 15) == 0) {
        return YES;
    }
    return NO;
}

static BOOL LCDebugIsDenylistedRuntimeClass(Class _Nullable cls) {
    if (!cls || class_isMetaClass(cls)) {
        return YES;
    }
    Class cursor = cls;
    int depth = 0;
    while (cursor && depth < 64) {
        const char *name = class_getName(cursor);
        if (LCDebugIsDenylistedClassName(name)) {
            return YES;
        }
        cursor = class_getSuperclass(cursor);
        depth++;
    }
    return NO;
}

static BOOL LCDebugClassIsInKnownSet(Class _Nullable cls) {
    if (!cls) {
        return NO;
    }
    int currentCount = objc_getClassList(NULL, 0);
    os_unfair_lock_lock(&gLCClassCacheLock);
    if (gLCKnownClassSet == NULL || currentCount != gLCKnownClassCount) {
        unsigned int count = 0;
        Class *list = objc_copyClassList(&count);
        if (list) {
            CFSetRef freshSet = CFSetCreate(kCFAllocatorDefault,
                                            (const void **)(void *)list,
                                            (CFIndex)count,
                                            NULL);
            free(list);
            if (freshSet) {
                if (gLCKnownClassSet) {
                    CFRelease(gLCKnownClassSet);
                }
                gLCKnownClassSet = freshSet;
                gLCKnownClassCount = currentCount;
            }
        }
    }
    BOOL found = (gLCKnownClassSet != NULL) && CFSetContainsValue(gLCKnownClassSet, (__bridge const void *)cls);
    os_unfair_lock_unlock(&gLCClassCacheLock);
    return found;
}

static BOOL LCDebugIsTaggedPointer(uintptr_t raw) {
#if defined(__arm64__) || defined(__aarch64__)
    return (raw & 0x8000000000000000ULL) != 0;
#else
    return (raw & 0x1ULL) != 0;
#endif
}

BOOL LCDebugIsValidObjCObject(const void * _Nullable ptr) {
    if (ptr == NULL) {
        return NO;
    }
    uintptr_t raw = (uintptr_t)ptr;

    // Check tagged pointer bits (ARM64 bit 63 / x86_64 bit 0, matching mask 0x8000000000000001ULL).
    if ((raw & 0x8000000000000001ULL) != 0) {
        if (!LCDebugIsTaggedPointer(raw)) {
            return NO;
        }
        if (raw == UINTPTR_MAX) {
            return NO;
        }
        // object_getClass() decodes tagged pointers purely via bit/table lookup without dereferencing ptr.
        Class tagCls = object_getClass((__bridge id)(void *)raw);
        if (!tagCls || !LCDebugClassIsInKnownSet(tagCls) || LCDebugIsDenylistedRuntimeClass(tagCls)) {
            return NO;
        }
        return YES;
    }

    // Heap/static ObjC objects on 64-bit Darwin must be 8-byte aligned and above low unmapped guard page.
    if ((raw & 0x7ULL) != 0 || raw < 0x10000ULL) {
        return NO;
    }

    // Safely read the ISA word without risking EXC_BAD_ACCESS.
    uintptr_t rawIsa = 0;
    mach_vm_size_t outSize = 0;
    kern_return_t kr = mach_vm_read_overwrite(
        mach_task_self(),
        (mach_vm_address_t)raw,
        sizeof(uintptr_t),
        (mach_vm_address_t)&rawIsa,
        &outSize
    );
    if (kr != KERN_SUCCESS || outSize != sizeof(uintptr_t) || rawIsa == 0) {
        return NO;
    }

    uintptr_t maskedIsa = rawIsa & LCDebugResolvedIsaMask();
    Class cls = maskedIsa ? (__bridge Class)(void *)maskedIsa : Nil;
    if (!cls || !LCDebugClassIsInKnownSet(cls)) {
#if __has_feature(ptrauth_calls)
        if ((rawIsa & 0x1ULL) == 0) {
            void *stripped = ptrauth_strip((void *)rawIsa, ptrauth_key_asda);
            Class altCls = (__bridge Class)stripped;
            if (altCls && LCDebugClassIsInKnownSet(altCls)) {
                cls = altCls;
            } else {
                return NO;
            }
        } else {
            return NO;
        }
#else
        return NO;
#endif
    }

    if (LCDebugIsDenylistedRuntimeClass(cls)) {
        return NO;
    }

    size_t msize = malloc_size(ptr);
    if (msize > 0) {
        size_t instanceSize = class_getInstanceSize(cls);
        if (msize < instanceSize) {
            return NO;
        }
    }

    return YES;
}

// MARK: - Weak Reference & Main-Thread Safety Helpers

static BOOL LCDebugClassIsNSObjectSubclass(Class _Nullable cls) {
    Class cursor = cls;
    int depth = 0;
    while (cursor && depth < 64) {
        if (cursor == NSObject.class) {
            return YES;
        }
        cursor = class_getSuperclass(cursor);
        depth++;
    }
    return NO;
}

static id _Nullable LCDebugSafeRetainObjectAtAddress(uintptr_t rawAddr) {
    // Reject fabricated tagged pointers and unaligned raw addresses from user input.
    if (rawAddr == 0 || LCDebugIsTaggedPointer(rawAddr) || (rawAddr & 0x7ULL) != 0) {
        return nil;
    }
    if (!LCDebugIsValidObjCObject((const void *)rawAddr)) {
        return nil;
    }
    __unsafe_unretained id rawObj = (__bridge id)(void *)rawAddr;
    if (!rawObj) {
        return nil;
    }
    Class cls = object_getClass(rawObj);
    if (!cls || LCDebugIsDenylistedRuntimeClass(cls) || !LCDebugClassIsNSObjectSubclass(cls)) {
        return nil;
    }
    SEL allowSel = sel_registerName("allowsWeakReference");
    if (!class_respondsToSelector(cls, allowSel)) {
        return nil;
    }
    BOOL allowsWeak = NO;
    @try {
        allowsWeak = ((BOOL (*)(id, SEL))objc_msgSend)(rawObj, allowSel);
    } @catch (__unused NSException *ex) {
        return nil;
    }
    if (!allowsWeak) {
        return nil;
    }
    // Load strong ref via weak reference: if rawObj is mid-dealloc, objc_loadWeakRetained
    // returns nil safely without resurrecting or crashing.
    __weak id weakRef = rawObj;
    id strongObj = weakRef;
    return strongObj;
}

static BOOL LCDebugObjectSupportsWeakRef(id _Nullable obj) {
    if (!obj) return NO;
    uintptr_t raw = (uintptr_t)(__bridge void *)obj;
    if ((raw & 0x8000000000000001ULL) != 0) {
        return NO;
    }
    Class cls = object_getClass(obj);
    if (!cls || LCDebugIsDenylistedRuntimeClass(cls) || !LCDebugClassIsNSObjectSubclass(cls)) {
        return NO;
    }
    SEL sel = sel_registerName("allowsWeakReference");
    if (!class_respondsToSelector(cls, sel)) {
        return NO;
    }
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (__unused NSException *ex) {
        return NO;
    }
}

static BOOL LCDebugObjectRequiresMainThread(id _Nullable obj) {
    if (!obj) return NO;
    @try {
        return [obj isKindOfClass:UIResponder.class] || [obj isKindOfClass:CALayer.class];
    } @catch (__unused NSException *ex) {
        return NO;
    }
}

static id _Nullable LCDebugRunOnMainIfNeeded(BOOL needsMain, id _Nullable (^block)(void)) {
    if (!needsMain || NSThread.isMainThread) {
        return block();
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block id result = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            result = block();
        }
        dispatch_semaphore_signal(sem);
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC))) != 0) {
        return nil;
    }
    return result;
}

// MARK: - Safe Formatting & Type Decoding Helpers

static NSString *LCDebugTruncateText(NSString * _Nullable raw, NSUInteger maxLen) {
    if (!raw) return @"";
    NSString *cleaned = [[raw stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"]
                         stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    if (cleaned.length > maxLen) {
        return [[cleaned substringToIndex:maxLen] stringByAppendingString:@"…"];
    }
    return cleaned;
}

static NSString *LCDebugSafeISO8601(NSDate * _Nullable date) {
    if (![date isKindOfClass:NSDate.class]) return @"";
    static NSISO8601DateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSISO8601DateFormatter alloc] init];
    });
    @synchronized(fmt) {
        return [fmt stringFromDate:date] ?: @"";
    }
}

static NSNumber *LCDebugSafeDoubleNumber(double v) {
    if (isnan(v) || isinf(v)) {
        return @(0);
    }
    return @(v);
}

static NSString *LCDebugSafeObjectDescription(id _Nullable obj) {
    if (!obj) return @"nil";
    Class cls = object_getClass(obj);
    NSString *clsName = cls ? @(class_getName(cls)) : @"Object";
    @try {
        if ([obj isKindOfClass:NSString.class]) {
            return LCDebugTruncateText((NSString *)obj, kLCDebugMaxDescriptionLength);
        }
        if ([obj isKindOfClass:NSNumber.class]) {
            return LCDebugTruncateText([(NSNumber *)obj stringValue], kLCDebugMaxDescriptionLength);
        }
        if ([obj isKindOfClass:NSURL.class]) {
            return LCDebugTruncateText(((NSURL *)obj).absoluteString ?: @"", kLCDebugMaxDescriptionLength);
        }
        if ([obj isKindOfClass:NSDate.class]) {
            return LCDebugSafeISO8601((NSDate *)obj);
        }
        if ([obj isKindOfClass:NSData.class]) {
            return [NSString stringWithFormat:@"<NSData %lu bytes>", (unsigned long)((NSData *)obj).length];
        }
        if ([obj isKindOfClass:NSArray.class]) {
            return [NSString stringWithFormat:@"<%@ count=%lu>", clsName, (unsigned long)((NSArray *)obj).count];
        }
        if ([obj isKindOfClass:NSDictionary.class]) {
            return [NSString stringWithFormat:@"<%@ count=%lu>", clsName, (unsigned long)((NSDictionary *)obj).count];
        }
        if ([obj isKindOfClass:NSSet.class]) {
            return [NSString stringWithFormat:@"<%@ count=%lu>", clsName, (unsigned long)((NSSet *)obj).count];
        }
        if ([obj respondsToSelector:@selector(description)]) {
            NSString *desc = [obj description];
            if ([desc isKindOfClass:NSString.class]) {
                return LCDebugTruncateText(desc, kLCDebugMaxDescriptionLength);
            }
        }
    } @catch (__unused NSException *ex) {
        // Fall through to pointer summary.
    }
    return [NSString stringWithFormat:@"<%@: 0x%llx>", clsName, (unsigned long long)(uintptr_t)(__bridge void *)obj];
}

static const char *LCDebugSkipTypeQualifiers(const char * _Nullable p) {
    if (!p) return "";
    while (*p != '\0') {
        char c = *p;
        if (c == 'r' || c == 'n' || c == 'N' || c == 'o' || c == 'O' || c == 'R' || c == 'V' || c == 'A') {
            p++;
        } else {
            break;
        }
    }
    return p;
}

static BOOL LCDebugReadRemoteBytes(const void *addr, void *dst, size_t len) {
    if (!addr || !dst || len == 0) return NO;
    mach_vm_size_t outSize = 0;
    kern_return_t kr = mach_vm_read_overwrite(
        mach_task_self(),
        (mach_vm_address_t)(uintptr_t)addr,
        (mach_vm_size_t)len,
        (mach_vm_address_t)(uintptr_t)dst,
        &outSize
    );
    return (kr == KERN_SUCCESS && outSize == (mach_vm_size_t)len);
}

static NSString *LCDebugReadSafeCString(uintptr_t rawPtr) {
    if (rawPtr == 0) return @"NULL";
    char buf[161];
    memset(buf, 0, sizeof(buf));
    size_t copied = 0;
    while (copied < 160) {
        size_t chunk = MIN((size_t)32, 160 - copied);
        mach_vm_size_t outSize = 0;
        kern_return_t kr = mach_vm_read_overwrite(
            mach_task_self(),
            (mach_vm_address_t)(rawPtr + copied),
            (mach_vm_size_t)chunk,
            (mach_vm_address_t)(buf + copied),
            &outSize
        );
        if (kr != KERN_SUCCESS || outSize == 0) {
            if (copied == 0) {
                return [NSString stringWithFormat:@"<unreadable char* 0x%llx>", (unsigned long long)rawPtr];
            }
            break;
        }
        BOOL nulFound = NO;
        for (size_t i = 0; i < (size_t)outSize; i++) {
            if (buf[copied + i] == '\0') {
                nulFound = YES;
                break;
            }
        }
        copied += (size_t)outSize;
        if (nulFound) break;
    }
    buf[160] = '\0';
    NSString *s = [[NSString alloc] initWithBytes:buf length:strnlen(buf, 160) encoding:NSUTF8StringEncoding];
    return s ? LCDebugTruncateText(s, 160) : [NSString stringWithFormat:@"<char* 0x%llx>", (unsigned long long)rawPtr];
}

static BOOL LCDebugIsDenylistedIvar(Class cls, const char *ivarName) {
    if (!ivarName || ivarName[0] == '\0') return YES;
    if (strcmp(ivarName, "isa") == 0) return YES;
    // Denylist known unsafe NSURL ivars whose raw memory representation causes faults/bridging issues.
    if (strcmp(ivarName, "_urlString") == 0 || strcmp(ivarName, "_baseURL") == 0 || strcmp(ivarName, "_clients") == 0) {
        Class cursor = cls;
        int d = 0;
        while (cursor && d < 32) {
            const char *cn = class_getName(cursor);
            if (cn && (strcmp(cn, "NSURL") == 0 || strcmp(cn, "NSFileSecurity") == 0)) {
                return YES;
            }
            cursor = class_getSuperclass(cursor);
            d++;
        }
    }
    return NO;
}

static BOOL LCDebugIsDisallowedSelectorOrKey(NSString *key) {
    if (key.length == 0) return YES;
    if ([key rangeOfString:@":"].location != NSNotFound) return YES;
    if ([key rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].location != NSNotFound) return YES;

    static NSSet<NSString *> *exactDeny = nil;
    static NSArray<NSString *> *prefixDeny = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exactDeny = [NSSet setWithArray:@[
            @"dealloc", @"release", @"retain", @"autorelease", @"retainCount",
            @"copy", @"mutableCopy", @"finalize", @"invalidate", @"close",
            @"cancel", @"resume", @"suspend", @"start", @"stop", @"reset",
            @"clear", @"delete", @"remove", @"destroy", @"kill", @"exit",
            @"abort", @"flush", @"synchronize", @"commit", @"save", @"write",
            @"becomeFirstResponder", @"resignFirstResponder", @"removeFromSuperview",
            @"dismiss", @"pop", @"push", @"present", @"reload", @"reloadData",
            @"loadView", @"loadViewIfNeeded", @"layoutIfNeeded", @"setNeedsLayout",
            @"setNeedsDisplay", @"doesNotRecognizeSelector", @"forwardInvocation",
            @"methodSignatureForSelector", @"forwardingTargetForSelector",
            @"allowsWeakReference", @"retainWeakReference", @"zone", @"self",
            // UIPasteboard content getters trigger privacy disclosure banners.
            @"string", @"strings", @"URL", @"URLs", @"image", @"images", @"items"
        ]];
        prefixDeny = @[
            @"set", @"remove", @"delete", @"clear", @"reset", @"invalidate",
            @"cancel", @"close", @"destroy", @"dismiss", @"present", @"push",
            @"pop", @"post", @"send", @"write", @"save", @"commit", @"execute",
            @"perform", @"insert", @"append", @"add", @"create", @"open",
            @"update", @"replace", @"move", @"toggle", @"begin", @"end",
            @"start", @"stop", @"resume", @"suspend", @"trigger", @"fire",
            @"invoke", @"call", @"run", @"apply", @"commit", @"purge", @"drop"
        ];
    });

    if ([exactDeny containsObject:key]) {
        return YES;
    }

    NSString *effective = [key hasPrefix:@"_"] ? [key substringFromIndex:1] : key;
    if ([exactDeny containsObject:effective]) {
        return YES;
    }
    for (NSString *prefix in prefixDeny) {
        if ([effective hasPrefix:prefix] && effective.length > prefix.length) {
            unichar nextCh = [effective characterAtIndex:prefix.length];
            if (nextCh >= 'A' && nextCh <= 'Z') {
                return YES;
            }
        }
    }
    return NO;
}

static BOOL LCDebugParseUnsignedAddress(NSString *raw, uintptr_t *outAddr) {
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) return NO;
    const char *cstr = trimmed.UTF8String;
    if (!cstr || cstr[0] == '\0' || cstr[0] == '-') return NO;
    char *endPtr = NULL;
    unsigned long long parsed = 0;
    if ((cstr[0] == '0' && (cstr[1] == 'x' || cstr[1] == 'X'))) {
        parsed = strtoull(cstr, &endPtr, 16);
    } else {
        // Also accept bare hex strings containing a-f if length >= 6, else base 0.
        BOOL hasHexAlpha = NO;
        for (const char *p = cstr; *p; p++) {
            if ((*p >= 'a' && *p <= 'f') || (*p >= 'A' && *p <= 'F')) {
                hasHexAlpha = YES;
                break;
            }
        }
        parsed = strtoull(cstr, &endPtr, hasHexAlpha ? 16 : 0);
    }
    if (endPtr == cstr || (endPtr && *endPtr != '\0') || parsed == 0) {
        return NO;
    }
    if (outAddr) *outAddr = (uintptr_t)parsed;
    return YES;
}

// MARK: - LCDebugObjectRegistry

@interface LCDebugObjectRegistry () {
    os_unfair_lock _lock;
    uint64_t _nextId;
}
@property (nonatomic, strong) NSMapTable<NSString *, id> *handleToObject;
@property (nonatomic, strong) NSMapTable<id, NSString *> *objectToHandle;
@property (nonatomic, strong) NSMutableArray<NSString *> *lruHandles;
@property (nonatomic, strong) NSMutableDictionary<NSString *, id> *pinnedByHandle;
@end

@implementation LCDebugObjectRegistry

+ (instancetype)shared {
    static LCDebugObjectRegistry *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[LCDebugObjectRegistry alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _nextId = 0;
        _handleToObject = [NSMapTable strongToWeakObjectsMapTable];
        _objectToHandle = [[NSMapTable alloc] initWithKeyOptions:(NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality)
                                                    valueOptions:NSPointerFunctionsStrongMemory
                                                        capacity:kLCDebugRegistryLRUCapacity];
        _lruHandles = [NSMutableArray arrayWithCapacity:kLCDebugRegistryLRUCapacity + 1];
        _pinnedByHandle = [NSMutableDictionary dictionaryWithCapacity:kLCDebugRegistryLRUCapacity + 1];
    }
    return self;
}

- (void)touchLRULockedWithHandle:(NSString *)handle object:(id)obj {
    if (!handle || !obj) return;
    NSUInteger idx = [self.lruHandles indexOfObject:handle];
    if (idx != NSNotFound) {
        [self.lruHandles removeObjectAtIndex:idx];
    }
    [self.lruHandles addObject:handle];
    self.pinnedByHandle[handle] = obj;
    while (self.lruHandles.count > kLCDebugRegistryLRUCapacity) {
        NSString *evicted = self.lruHandles.firstObject;
        [self.lruHandles removeObjectAtIndex:0];
        if (evicted) {
            [self.pinnedByHandle removeObjectForKey:evicted];
        }
    }
}

- (NSString *)registerObject:(id)obj {
    if (!obj) {
        return @"";
    }
    uintptr_t rawPtr = (uintptr_t)(__bridge void *)obj;
    BOOL isTagged = LCDebugIsTaggedPointer(rawPtr);
    BOOL weakSafe = LCDebugObjectSupportsWeakRef(obj);
    if (!weakSafe && !isTagged) {
        // Never strongly retain non-weak-safe or deallocating heap objects in pinnedByHandle.
        return @"";
    }
    os_unfair_lock_lock(&_lock);
    NSString *existing = nil;
    if (weakSafe) {
        existing = [self.objectToHandle objectForKey:obj];
    } else {
        // Pointer identity search in bounded LRU pin ring for tagged pointer values.
        for (NSString *h in self.pinnedByHandle) {
            if (self.pinnedByHandle[h] == obj) {
                existing = h;
                break;
            }
        }
    }
    if (existing.length > 0) {
        [self touchLRULockedWithHandle:existing object:obj];
        os_unfair_lock_unlock(&_lock);
        return existing;
    }

    _nextId += 1;
    NSString *handle = [NSString stringWithFormat:@"obj_%llu", (unsigned long long)_nextId];
    if (weakSafe) {
        [self.handleToObject setObject:obj forKey:handle];
        [self.objectToHandle setObject:handle forKey:obj];
    }
    [self touchLRULockedWithHandle:handle object:obj];
    os_unfair_lock_unlock(&_lock);
    return handle;
}

- (nullable id)objectForHandle:(NSString *)handle {
    if (handle.length == 0) {
        return nil;
    }
    os_unfair_lock_lock(&_lock);
    id found = self.pinnedByHandle[handle];
    if (!found) {
        found = [self.handleToObject objectForKey:handle];
    }
    if (found) {
        [self touchLRULockedWithHandle:handle object:found];
    }
    os_unfair_lock_unlock(&_lock);
    return found;
}

- (nullable id)resolveHandleOrAddress:(NSString *)handleOrAddr {
    if (![handleOrAddr isKindOfClass:NSString.class]) {
        return nil;
    }
    NSString *trimmed = [handleOrAddr stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        return nil;
    }
    if ([trimmed hasPrefix:@"obj_"]) {
        return [self objectForHandle:trimmed];
    }

    uintptr_t addr = 0;
    if (!LCDebugParseUnsignedAddress(trimmed, &addr)) {
        return nil;
    }
    id obj = LCDebugSafeRetainObjectAtAddress(addr);
    if (obj) {
        [self registerObject:obj];
    }
    return obj;
}

// MARK: - Value Formatting (Nested Handles & Safe JSON Conversion)

- (NSDictionary<NSString *, id> *)describeNestedObject:(id _Nullable)val {
    if (!val || val == (id)kCFNull) {
        return @{ @"value": NSNull.null, @"type": @"nil" };
    }
    Class cls = object_getClass(val);
    NSString *clsName = cls ? @(class_getName(cls)) : @"Object";

    if ([val isKindOfClass:NSString.class]) {
        return @{
            @"type": clsName,
            @"value": LCDebugTruncateText((NSString *)val, kLCDebugMaxDescriptionLength)
        };
    }
    if ([val isKindOfClass:NSNumber.class]) {
        NSNumber *num = (NSNumber *)val;
        double d = num.doubleValue;
        id safeNum = (isnan(d) || isinf(d)) ? [num stringValue] : num;
        return @{
            @"type": clsName,
            @"value": safeNum ?: @(0)
        };
    }
    if ([val isKindOfClass:NSURL.class]) {
        NSString *handle = [self registerObject:val];
        return @{
            @"type": clsName,
            @"handle": handle,
            @"value": LCDebugTruncateText(((NSURL *)val).absoluteString ?: @"", kLCDebugMaxDescriptionLength)
        };
    }
    if ([val isKindOfClass:NSDate.class]) {
        return @{
            @"type": clsName,
            @"value": LCDebugSafeISO8601((NSDate *)val)
        };
    }
    if ([val isKindOfClass:NSData.class]) {
        NSString *handle = [self registerObject:val];
        return @{
            @"type": clsName,
            @"handle": handle,
            @"length": @(((NSData *)val).length),
            @"value": [NSString stringWithFormat:@"<NSData %lu bytes>", (unsigned long)((NSData *)val).length]
        };
    }
    if ([val isKindOfClass:NSValue.class]) {
        const char *objCType = ((NSValue *)val).objCType;
        if (objCType) {
            if (strncmp(objCType, "{CGRect=", 8) == 0) {
                CGRect r = ((NSValue *)val).CGRectValue;
                return @{
                    @"type": @"CGRect",
                    @"value": @{
                        @"x": LCDebugSafeDoubleNumber(r.origin.x),
                        @"y": LCDebugSafeDoubleNumber(r.origin.y),
                        @"width": LCDebugSafeDoubleNumber(r.size.width),
                        @"height": LCDebugSafeDoubleNumber(r.size.height)
                    }
                };
            }
            if (strncmp(objCType, "{CGPoint=", 9) == 0) {
                CGPoint p = ((NSValue *)val).CGPointValue;
                return @{
                    @"type": @"CGPoint",
                    @"value": @{
                        @"x": LCDebugSafeDoubleNumber(p.x),
                        @"y": LCDebugSafeDoubleNumber(p.y)
                    }
                };
            }
            if (strncmp(objCType, "{CGSize=", 8) == 0) {
                CGSize s = ((NSValue *)val).CGSizeValue;
                return @{
                    @"type": @"CGSize",
                    @"value": @{
                        @"width": LCDebugSafeDoubleNumber(s.width),
                        @"height": LCDebugSafeDoubleNumber(s.height)
                    }
                };
            }
            if (strncmp(objCType, "{UIEdgeInsets=", 14) == 0) {
                UIEdgeInsets e = ((NSValue *)val).UIEdgeInsetsValue;
                return @{
                    @"type": @"UIEdgeInsets",
                    @"value": @{
                        @"top": LCDebugSafeDoubleNumber(e.top),
                        @"left": LCDebugSafeDoubleNumber(e.left),
                        @"bottom": LCDebugSafeDoubleNumber(e.bottom),
                        @"right": LCDebugSafeDoubleNumber(e.right)
                    }
                };
            }
            if (strncmp(objCType, "{_NSRange=", 10) == 0 || strncmp(objCType, "{NSRange=", 9) == 0) {
                NSRange rng = ((NSValue *)val).rangeValue;
                return @{
                    @"type": @"NSRange",
                    @"value": @{
                        @"location": @(rng.location),
                        @"length": @(rng.length)
                    }
                };
            }
        }
        return @{
            @"type": clsName,
            @"value": LCDebugSafeObjectDescription(val)
        };
    }

    NSString *handle = [self registerObject:val];
    NSMutableDictionary<NSString *, id> *res = [@{
        @"type": clsName,
        @"handle": handle,
        @"ptr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)(__bridge void *)val],
        @"value": LCDebugSafeObjectDescription(val)
    } mutableCopy];

    if ([val isKindOfClass:NSArray.class]) {
        res[@"count"] = @(((NSArray *)val).count);
    } else if ([val isKindOfClass:NSDictionary.class]) {
        res[@"count"] = @(((NSDictionary *)val).count);
    } else if ([val isKindOfClass:NSSet.class]) {
        res[@"count"] = @(((NSSet *)val).count);
    }
    return res;
}

- (NSDictionary<NSString *, id> *)decodeIvar:(Ivar)ivar onObject:(id)obj ownerClass:(Class)ownerCls {
    const char *rawName = ivar_getName(ivar);
    const char *rawType = ivar_getTypeEncoding(ivar);
    ptrdiff_t offset = ivar_getOffset(ivar);
    NSString *name = rawName ? @(rawName) : @"";
    NSString *typeEnc = rawType ? @(rawType) : @"";
    NSString *ownerName = ownerCls ? @(class_getName(ownerCls)) : @"";

    NSMutableDictionary<NSString *, id> *entry = [@{
        @"name": name,
        @"ownerClass": ownerName,
        @"typeEncoding": typeEnc,
        @"offset": @(offset)
    } mutableCopy];

    uintptr_t baseAddr = (uintptr_t)(__bridge void *)obj;
    if ((baseAddr & 0x8000000000000001ULL) != 0 || offset < 0) {
        entry[@"value"] = @"<unavailable>";
        return entry;
    }

    const void *fieldAddr = (const void *)(baseAddr + (uintptr_t)offset);
    const char *p = LCDebugSkipTypeQualifiers(rawType);
    char code = p[0];

    switch (code) {
        case '@': {
            uintptr_t rawVal = 0;
            if (!LCDebugReadRemoteBytes(fieldAddr, &rawVal, sizeof(rawVal))) {
                entry[@"value"] = @"<unreadable>";
                return entry;
            }
            if (rawVal == 0) {
                entry[@"value"] = NSNull.null;
                return entry;
            }
            id child = nil;
            if (LCDebugIsTaggedPointer(rawVal)) {
                if (LCDebugIsValidObjCObject((const void *)rawVal)) {
                    child = (__bridge id)(void *)rawVal;
                }
            } else {
                child = LCDebugSafeRetainObjectAtAddress(rawVal);
            }
            if (!child) {
                entry[@"value"] = [NSString stringWithFormat:@"<unvalidated 0x%llx>", (unsigned long long)rawVal];
                return entry;
            }
            NSDictionary *nested = [self describeNestedObject:child];
            entry[@"value"] = nested[@"value"] ?: NSNull.null;
            if (nested[@"handle"]) entry[@"handle"] = nested[@"handle"];
            if (nested[@"type"]) entry[@"objectClass"] = nested[@"type"];
            if (nested[@"count"]) entry[@"count"] = nested[@"count"];
            return entry;
        }
        case '#': {
            uintptr_t rawCls = 0;
            if (LCDebugReadRemoteBytes(fieldAddr, &rawCls, sizeof(rawCls))) {
                if (rawCls == 0) {
                    entry[@"value"] = @"Nil";
                } else {
                    Class c = (__bridge Class)(void *)rawCls;
                    entry[@"value"] = LCDebugClassIsInKnownSet(c) ? @(class_getName(c)) : [NSString stringWithFormat:@"<Class 0x%llx>", (unsigned long long)rawCls];
                }
            } else {
                entry[@"value"] = @"<unreadable>";
            }
            return entry;
        }
        case ':': {
            uintptr_t rawSel = 0;
            if (LCDebugReadRemoteBytes(fieldAddr, &rawSel, sizeof(rawSel))) {
                if (rawSel == 0) {
                    entry[@"value"] = @"NULL";
                } else {
                    const char *sn = sel_getName((SEL)(void *)rawSel);
                    entry[@"value"] = sn ? [NSString stringWithFormat:@"@selector(%s)", sn] : @"<SEL>";
                }
            } else {
                entry[@"value"] = @"<unreadable>";
            }
            return entry;
        }
        case '*': {
            uintptr_t cstrPtr = 0;
            if (LCDebugReadRemoteBytes(fieldAddr, &cstrPtr, sizeof(cstrPtr))) {
                entry[@"value"] = LCDebugReadSafeCString(cstrPtr);
            } else {
                entry[@"value"] = @"<unreadable>";
            }
            return entry;
        }
        case 'B': {
            bool v = false;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @(v ? YES : NO) : @"<unreadable>";
            return entry;
        }
        case 'c': {
            signed char v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @((int)v) : @"<unreadable>";
            return entry;
        }
        case 'C': {
            unsigned char v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @((unsigned int)v) : @"<unreadable>";
            return entry;
        }
        case 's': {
            int16_t v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @(v) : @"<unreadable>";
            return entry;
        }
        case 'S': {
            uint16_t v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @(v) : @"<unreadable>";
            return entry;
        }
        case 'i': {
            int32_t v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @(v) : @"<unreadable>";
            return entry;
        }
        case 'I': {
            uint32_t v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @(v) : @"<unreadable>";
            return entry;
        }
        case 'l':
        case 'q': {
            int64_t v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @(v) : @"<unreadable>";
            return entry;
        }
        case 'L':
        case 'Q': {
            uint64_t v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? @(v) : @"<unreadable>";
            return entry;
        }
        case 'f': {
            float v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? LCDebugSafeDoubleNumber((double)v) : @"<unreadable>";
            return entry;
        }
        case 'd': {
            double v = 0;
            entry[@"value"] = LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v)) ? LCDebugSafeDoubleNumber(v) : @"<unreadable>";
            return entry;
        }
        case '^': {
            uintptr_t v = 0;
            if (LCDebugReadRemoteBytes(fieldAddr, &v, sizeof(v))) {
                entry[@"value"] = v ? [NSString stringWithFormat:@"0x%llx", (unsigned long long)v] : @"NULL";
            } else {
                entry[@"value"] = @"<unreadable>";
            }
            return entry;
        }
        case '{': {
            if (strncmp(p, "{CGRect=", 8) == 0) {
                CGRect r;
                if (LCDebugReadRemoteBytes(fieldAddr, &r, sizeof(r))) {
                    entry[@"value"] = @{
                        @"x": LCDebugSafeDoubleNumber(r.origin.x),
                        @"y": LCDebugSafeDoubleNumber(r.origin.y),
                        @"width": LCDebugSafeDoubleNumber(r.size.width),
                        @"height": LCDebugSafeDoubleNumber(r.size.height)
                    };
                    return entry;
                }
            } else if (strncmp(p, "{CGPoint=", 9) == 0) {
                CGPoint pt;
                if (LCDebugReadRemoteBytes(fieldAddr, &pt, sizeof(pt))) {
                    entry[@"value"] = @{
                        @"x": LCDebugSafeDoubleNumber(pt.x),
                        @"y": LCDebugSafeDoubleNumber(pt.y)
                    };
                    return entry;
                }
            } else if (strncmp(p, "{CGSize=", 8) == 0) {
                CGSize sz;
                if (LCDebugReadRemoteBytes(fieldAddr, &sz, sizeof(sz))) {
                    entry[@"value"] = @{
                        @"width": LCDebugSafeDoubleNumber(sz.width),
                        @"height": LCDebugSafeDoubleNumber(sz.height)
                    };
                    return entry;
                }
            } else if (strncmp(p, "{UIEdgeInsets=", 14) == 0) {
                UIEdgeInsets ins;
                if (LCDebugReadRemoteBytes(fieldAddr, &ins, sizeof(ins))) {
                    entry[@"value"] = @{
                        @"top": LCDebugSafeDoubleNumber(ins.top),
                        @"left": LCDebugSafeDoubleNumber(ins.left),
                        @"bottom": LCDebugSafeDoubleNumber(ins.bottom),
                        @"right": LCDebugSafeDoubleNumber(ins.right)
                    };
                    return entry;
                }
            } else if (strncmp(p, "{_NSRange=", 10) == 0 || strncmp(p, "{NSRange=", 9) == 0) {
                NSRange rng;
                if (LCDebugReadRemoteBytes(fieldAddr, &rng, sizeof(rng))) {
                    entry[@"value"] = @{
                        @"location": @(rng.location),
                        @"length": @(rng.length)
                    };
                    return entry;
                }
            }
            entry[@"value"] = [NSString stringWithFormat:@"<struct %@>", LCDebugTruncateText(typeEnc, 64)];
            return entry;
        }
        default:
            entry[@"value"] = [NSString stringWithFormat:@"<encoded %@>", LCDebugTruncateText(typeEnc, 48)];
            return entry;
    }
}

static BOOL LCDebugIsSafeGetterMethod(Class cls, SEL sel) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (method_getNumberOfArguments(m) != 2) return NO;
    char retBuf[64];
    memset(retBuf, 0, sizeof(retBuf));
    method_getReturnType(m, retBuf, sizeof(retBuf) - 1);
    const char *p = LCDebugSkipTypeQualifiers(retBuf);
    char c = p[0];
    if (c == 'v' || c == '\0' || c == '?' || c == '(' || c == '[' || c == 'b') {
        return NO;
    }
    if (c == '{') {
        return (strncmp(p, "{CGRect=", 8) == 0 ||
                strncmp(p, "{CGPoint=", 9) == 0 ||
                strncmp(p, "{CGSize=", 8) == 0 ||
                strncmp(p, "{UIEdgeInsets=", 14) == 0 ||
                strncmp(p, "{_NSRange=", 10) == 0 ||
                strncmp(p, "{NSRange=", 9) == 0);
    }
    return YES;
}

static NSString * _Nullable LCDebugPropertyGetterName(objc_property_t prop) {
    char *customGetter = property_copyAttributeValue(prop, "G");
    if (customGetter) {
        NSString *g = @(customGetter);
        free(customGetter);
        return g;
    }
    const char *pname = property_getName(prop);
    return pname ? @(pname) : nil;
}

// MARK: - Live Object Inspection

- (NSDictionary *)inspectObjectForHandleOrAddress:(NSString *)handleOrAddr {
    id obj = [self resolveHandleOrAddress:handleOrAddr];
    if (!obj) {
        return @{
            @"ok": @NO,
            @"error": @"Object handle or address could not be resolved or is no longer valid."
        };
    }

    NSString *handle = [self registerObject:obj];
    BOOL needsMain = LCDebugObjectRequiresMainThread(obj);

    NSDictionary *result = LCDebugRunOnMainIfNeeded(needsMain, ^id{
        Class cls = object_getClass(obj);
        NSString *className = cls ? @(class_getName(cls)) : @"unknown";
        NSString *ptrStr = [NSString stringWithFormat:@"0x%llx", (unsigned long long)(uintptr_t)(__bridge void *)obj];

        // Superclass chain
        NSMutableArray<NSString *> *superclasses = [NSMutableArray array];
        Class cursor = class_getSuperclass(cls);
        int depth = 0;
        while (cursor && depth < 32) {
            const char *sname = class_getName(cursor);
            if (sname) [superclasses addObject:@(sname)];
            cursor = class_getSuperclass(cursor);
            depth++;
        }

        // Protocols across hierarchy
        NSMutableArray<NSString *> *protocols = [NSMutableArray array];
        NSMutableSet<NSString *> *seenProtocols = [NSMutableSet set];
        cursor = cls;
        depth = 0;
        while (cursor && depth < 16 && protocols.count < 64) {
            unsigned int pCount = 0;
            Protocol * __unsafe_unretained *plist = class_copyProtocolList(cursor, &pCount);
            if (plist) {
                for (unsigned int i = 0; i < pCount && protocols.count < 64; i++) {
                    const char *pn = protocol_getName(plist[i]);
                    if (pn) {
                        NSString *ps = @(pn);
                        if (![seenProtocols containsObject:ps]) {
                            [seenProtocols addObject:ps];
                            [protocols addObject:ps];
                        }
                    }
                }
                free(plist);
            }
            cursor = class_getSuperclass(cursor);
            depth++;
        }

        // Live ivars across hierarchy (skipping denylisted ivars)
        NSMutableArray<NSDictionary<NSString *, id> *> *ivarsOut = [NSMutableArray array];
        NSMutableSet<NSString *> *seenIvars = [NSMutableSet set];
        cursor = cls;
        depth = 0;
        while (cursor && cursor != NSObject.class && depth < 16 && ivarsOut.count < kLCDebugMaxIvarsPerInspect) {
            unsigned int iCount = 0;
            Ivar *ilist = class_copyIvarList(cursor, &iCount);
            if (ilist) {
                for (unsigned int i = 0; i < iCount && ivarsOut.count < kLCDebugMaxIvarsPerInspect; i++) {
                    const char *iname = ivar_getName(ilist[i]);
                    if (!iname || LCDebugIsDenylistedIvar(cursor, iname)) continue;
                    NSString *key = @(iname);
                    if ([seenIvars containsObject:key]) continue;
                    [seenIvars addObject:key];
                    [ivarsOut addObject:[self decodeIvar:ilist[i] onObject:obj ownerClass:cursor]];
                }
                free(ilist);
            }
            cursor = class_getSuperclass(cursor);
            depth++;
        }

        // Safe read-only properties (walking cls + immediate superclasses up to NSObject)
        NSMutableArray<NSDictionary<NSString *, id> *> *propsOut = [NSMutableArray array];
        NSMutableSet<NSString *> *seenProps = [NSMutableSet set];
        BOOL isPasteboard = [obj isKindOfClass:UIPasteboard.class];
        cursor = cls;
        depth = 0;
        while (cursor && cursor != NSObject.class && depth < 6 && propsOut.count < kLCDebugMaxPropertiesPerInspect) {
            unsigned int propCount = 0;
            objc_property_t *plist = class_copyPropertyList(cursor, &propCount);
            if (plist) {
                for (unsigned int i = 0; i < propCount && propsOut.count < kLCDebugMaxPropertiesPerInspect; i++) {
                    const char *pname = property_getName(plist[i]);
                    if (!pname) continue;
                    NSString *propName = @(pname);
                    if ([seenProps containsObject:propName]) continue;
                    [seenProps addObject:propName];

                    if (isPasteboard || LCDebugIsDisallowedSelectorOrKey(propName)) continue;
                    NSString *getterName = LCDebugPropertyGetterName(plist[i]);
                    if (!getterName || LCDebugIsDisallowedSelectorOrKey(getterName)) continue;

                    SEL getterSel = sel_registerName(getterName.UTF8String);
                    if (!LCDebugIsSafeGetterMethod(cls, getterSel)) continue;

                    // Only use valueForKey: when the property name itself resolves safely via getter.
                    id propVal = nil;
                    BOOL readOK = NO;
                    @try {
                        if ([obj respondsToSelector:getterSel]) {
                            propVal = [obj valueForKey:propName];
                            readOK = YES;
                        }
                    } @catch (__unused NSException *ex) {
                        readOK = NO;
                    }
                    if (!readOK) continue;

                    NSDictionary *formatted = [self describeNestedObject:propVal];
                    NSMutableDictionary<NSString *, id> *pEntry = [@{
                        @"name": propName,
                        @"ownerClass": @(class_getName(cursor)),
                        @"type": formatted[@"type"] ?: @"id",
                        @"value": formatted[@"value"] ?: NSNull.null
                    } mutableCopy];
                    if (formatted[@"handle"]) pEntry[@"handle"] = formatted[@"handle"];
                    if (formatted[@"count"]) pEntry[@"count"] = formatted[@"count"];
                    [propsOut addObject:pEntry];
                }
                free(plist);
            }
            cursor = class_getSuperclass(cursor);
            depth++;
        }

        return @{
            @"ok": @YES,
            @"handle": handle,
            @"ptr": ptrStr,
            @"className": className,
            @"superclasses": superclasses,
            @"protocols": protocols,
            @"description": LCDebugSafeObjectDescription(obj),
            @"instanceSize": @(class_getInstanceSize(cls)),
            @"ivars": ivarsOut,
            @"properties": propsOut
        };
    });

    if (!result) {
        return @{
            @"ok": @NO,
            @"error": @"Timed out inspecting object on main thread."
        };
    }
    return result;
}

// MARK: - Safe Read-Only KVC Evaluation

static BOOL LCDebugParseArrayIndex(NSString *seg, NSUInteger *outIndex) {
    if (seg.length == 0 || seg.length > 10) return NO;
    for (NSUInteger i = 0; i < seg.length; i++) {
        unichar ch = [seg characterAtIndex:i];
        if (ch < '0' || ch > '9') return NO;
    }
    unsigned long long val = strtoull(seg.UTF8String, NULL, 10);
    if (outIndex) *outIndex = (NSUInteger)val;
    return YES;
}

static BOOL LCDebugClassHasSafeKeyAccess(Class cls, id obj, NSString *segment) {
    if (!cls || !obj || segment.length == 0) return NO;
    if (LCDebugIsDisallowedSelectorOrKey(segment)) return NO;

    // 1. Check declared property (or custom getter)
    objc_property_t prop = class_getProperty(cls, segment.UTF8String);
    if (prop) {
        NSString *getterName = LCDebugPropertyGetterName(prop);
        if (getterName && !LCDebugIsDisallowedSelectorOrKey(getterName)) {
            SEL gSel = sel_registerName(getterName.UTF8String);
            if ([obj respondsToSelector:gSel] && LCDebugIsSafeGetterMethod(cls, gSel)) {
                return YES;
            }
        }
    }

    // 2. Check direct 0-arg non-void getter selector
    SEL sel = sel_registerName(segment.UTF8String);
    if ([obj respondsToSelector:sel] && LCDebugIsSafeGetterMethod(cls, sel)) {
        return YES;
    }

    // 3. Check backing ivar (key or _key) while honoring denylisted ivars
    const char *rawKey = segment.UTF8String;
    if (!LCDebugIsDenylistedIvar(cls, rawKey)) {
        Ivar iv = class_getInstanceVariable(cls, rawKey);
        if (iv) return YES;
    }
    NSString *underscored = [@"_" stringByAppendingString:segment];
    if (!LCDebugIsDenylistedIvar(cls, underscored.UTF8String)) {
        Ivar iv2 = class_getInstanceVariable(cls, underscored.UTF8String);
        if (iv2) return YES;
    }
    return NO;
}

- (NSDictionary *)formatKVCResultObject:(id)current trimmedPath:(NSString *)trimmedPath {
    if (!NSThread.isMainThread) {
        BOOL needsMainForResult = LCDebugObjectRequiresMainThread(current);
        if (!needsMainForResult && [current isKindOfClass:NSArray.class]) {
            NSArray *arr = (NSArray *)current;
            NSUInteger cap = MIN(arr.count, (NSUInteger)50);
            for (NSUInteger i = 0; i < cap; i++) {
                if (LCDebugObjectRequiresMainThread(arr[i])) {
                    needsMainForResult = YES;
                    break;
                }
            }
        } else if (!needsMainForResult && [current isKindOfClass:NSSet.class]) {
            NSArray *all = ((NSSet *)current).allObjects;
            NSUInteger cap = MIN(all.count, (NSUInteger)50);
            for (NSUInteger i = 0; i < cap; i++) {
                if (LCDebugObjectRequiresMainThread(all[i])) {
                    needsMainForResult = YES;
                    break;
                }
            }
        }
        if (needsMainForResult) {
            NSDictionary *mainResult = LCDebugRunOnMainIfNeeded(YES, ^id {
                return [self formatKVCResultObject:current trimmedPath:trimmedPath];
            });
            return mainResult ?: @{
                @"ok": @NO,
                @"error": @"Timed out evaluating KVC path on main thread."
            };
        }
    }

    NSDictionary *formatted = [self describeNestedObject:current];
    NSMutableDictionary<NSString *, id> *outDict = [@{
        @"ok": @YES,
        @"keyPath": trimmedPath,
        @"isNil": @NO,
        @"type": formatted[@"type"] ?: @"id",
        @"value": formatted[@"value"] ?: NSNull.null
    } mutableCopy];

    if (formatted[@"handle"]) {
        outDict[@"handle"] = formatted[@"handle"];
    } else {
        // Always register non-nil returned ObjC objects so callers can chain KVC/inspection.
        NSString *regHandle = [self registerObject:current];
        if (regHandle.length > 0) {
            outDict[@"handle"] = regHandle;
        }
    }
    if (formatted[@"ptr"]) outDict[@"ptr"] = formatted[@"ptr"];
    if (formatted[@"count"]) outDict[@"count"] = formatted[@"count"];

    if ([current isKindOfClass:NSArray.class]) {
        NSArray *arr = (NSArray *)current;
        NSUInteger cap = MIN(arr.count, (NSUInteger)50);
        NSMutableArray<NSDictionary<NSString *, id> *> *items = [NSMutableArray arrayWithCapacity:cap];
        for (NSUInteger i = 0; i < cap; i++) {
            [items addObject:[self describeNestedObject:arr[i]]];
        }
        outDict[@"items"] = items;
        outDict[@"truncated"] = @(arr.count > cap);
    } else if ([current isKindOfClass:NSSet.class]) {
        NSArray *all = ((NSSet *)current).allObjects;
        NSUInteger cap = MIN(all.count, (NSUInteger)50);
        NSMutableArray<NSDictionary<NSString *, id> *> *items = [NSMutableArray arrayWithCapacity:cap];
        for (NSUInteger i = 0; i < cap; i++) {
            [items addObject:[self describeNestedObject:all[i]]];
        }
        outDict[@"items"] = items;
        outDict[@"truncated"] = @(all.count > cap);
    }
    return outDict;
}

- (NSDictionary *)evaluateKVCSegments:(NSArray<NSString *> *)segments
                           startIndex:(NSUInteger)startIndex
                        currentObject:(id _Nullable)startObj
                          trimmedPath:(NSString *)trimmedPath {
    id current = startObj;
    for (NSUInteger i = startIndex; i < segments.count; i++) {
        NSString *seg = segments[i];
        if (!current || current == (id)kCFNull) {
            return @{
                @"ok": @YES,
                @"keyPath": trimmedPath,
                @"stoppedAtSegment": @(i),
                @"isNil": @YES,
                @"value": NSNull.null
            };
        }

        // Hop to main thread whenever any step reaches a UIView/UIViewController/CALayer.
        if (!NSThread.isMainThread && LCDebugObjectRequiresMainThread(current)) {
            id capturedCurrent = current;
            NSDictionary *mainResult = LCDebugRunOnMainIfNeeded(YES, ^id {
                return [self evaluateKVCSegments:segments
                                      startIndex:i
                                   currentObject:capturedCurrent
                                     trimmedPath:trimmedPath];
            });
            return mainResult ?: @{
                @"ok": @NO,
                @"error": @"Timed out evaluating KVC path on main thread."
            };
        }

        if ([current isKindOfClass:UIPasteboard.class]) {
            return @{
                @"ok": @NO,
                @"error": @"KVC traversal on UIPasteboard is disallowed."
            };
        }

        if ([current isKindOfClass:NSArray.class]) {
            NSUInteger idx = 0;
            if (LCDebugParseArrayIndex(seg, &idx)) {
                NSArray *arr = (NSArray *)current;
                if (idx >= arr.count) {
                    return @{
                        @"ok": @NO,
                        @"error": [NSString stringWithFormat:@"Array index %lu out of bounds (count=%lu) at segment '%@'.",
                                   (unsigned long)idx, (unsigned long)arr.count, seg]
                    };
                }
                current = arr[idx];
                continue;
            }
            if ([seg isEqualToString:@"count"]) {
                current = @(((NSArray *)current).count);
                continue;
            }
            if ([seg isEqualToString:@"firstObject"]) {
                current = ((NSArray *)current).firstObject;
                continue;
            }
            if ([seg isEqualToString:@"lastObject"]) {
                current = ((NSArray *)current).lastObject;
                continue;
            }
            return @{
                @"ok": @NO,
                @"error": [NSString stringWithFormat:@"Unsupported key '%@' on NSArray (use numeric index, count, firstObject, or lastObject).", seg]
            };
        }

        if ([current isKindOfClass:NSDictionary.class]) {
            NSDictionary *dict = (NSDictionary *)current;
            if ([seg isEqualToString:@"count"] && dict[@"count"] == nil) {
                current = @(dict.count);
                continue;
            }
            if ([seg isEqualToString:@"allKeys"] && dict[@"allKeys"] == nil) {
                current = dict.allKeys;
                continue;
            }
            current = dict[seg];
            continue;
        }

        Class curCls = object_getClass(current);
        if (!curCls || LCDebugIsDenylistedRuntimeClass(curCls)) {
            return @{
                @"ok": @NO,
                @"error": @"Encountered unsafe object class during KVC traversal."
            };
        }
        if (!LCDebugClassHasSafeKeyAccess(curCls, current, seg)) {
            return @{
                @"ok": @NO,
                @"error": [NSString stringWithFormat:@"Key '%@' has no safe getter, property, or ivar on %@.", seg, @(class_getName(curCls))]
            };
        }

        @try {
            current = [current valueForKey:seg];
        } @catch (NSException *ex) {
            return @{
                @"ok": @NO,
                @"error": [NSString stringWithFormat:@"KVC exception at '%@': %@", seg, ex.reason ?: ex.name]
            };
        }
    }

    if (!current || current == (id)kCFNull) {
        return @{
            @"ok": @YES,
            @"keyPath": trimmedPath,
            @"isNil": @YES,
            @"value": NSNull.null
        };
    }

    return [self formatKVCResultObject:current trimmedPath:trimmedPath];
}

- (NSDictionary *)evaluateKVCPath:(NSString *)keyPath onHandleOrAddress:(NSString *)handleOrAddr {
    id rootObj = [self resolveHandleOrAddress:handleOrAddr];
    if (!rootObj) {
        return @{
            @"ok": @NO,
            @"error": @"Object handle or address could not be resolved or is no longer valid."
        };
    }

    NSString *trimmedPath = [keyPath stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmedPath.length == 0) {
        return @{
            @"ok": @NO,
            @"error": @"Key path cannot be empty."
        };
    }

    NSArray<NSString *> *segments = [trimmedPath componentsSeparatedByString:@"."];
    if (segments.count > kLCDebugMaxKVCPathDepth) {
        return @{
            @"ok": @NO,
            @"error": [NSString stringWithFormat:@"Key path exceeds maximum depth (%lu).", (unsigned long)kLCDebugMaxKVCPathDepth]
        };
    }

    for (NSString *seg in segments) {
        if (seg.length == 0) {
            return @{ @"ok": @NO, @"error": @"Key path contains an empty segment." };
        }
        if ([seg hasPrefix:@"@"]) {
            return @{ @"ok": @NO, @"error": @"KVC collection operators (@...) are disallowed for safety." };
        }
        if (LCDebugIsDisallowedSelectorOrKey(seg)) {
            return @{
                @"ok": @NO,
                @"error": [NSString stringWithFormat:@"Key '%@' is rejected because it is mutating or unsafe.", seg]
            };
        }
    }

    return [self evaluateKVCSegments:segments startIndex:0 currentObject:rootObj trimmedPath:trimmedPath];
}

@end
