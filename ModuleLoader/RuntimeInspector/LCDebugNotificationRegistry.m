//
//  LCDebugNotificationRegistry.m
//  ModuleLoader
//
//  Clean-room AGPL-3.0 NSNotificationCenter observer tracker with weak-reference
//  leak detection and backtrace/dladdr caller attribution.
//

@import Foundation;

#import "LCDebugNotificationRegistry.h"
#import "LCDebugObjectRegistry.h"
#import "../NetworkEngine/LCDebugNetworkTypes.h"

#include <dlfcn.h>
#include <execinfo.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

static const NSUInteger kLCDebugMaxTrackedNotifObservers = 2000;

static _Thread_local BOOL gLCNotifReentryGuard = NO;
static _Atomic BOOL gLCNotifInstalled = NO;

static os_unfair_lock gLCNotifLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray *gLCNotifEntries = nil;
static const void *gLCSelfImageBase = NULL;

// MARK: - Internal Model

@interface LCDebugNotifObserverRecord : NSObject
@property (nonatomic, assign) uintptr_t centerAddress;
@property (nonatomic, assign) BOOL isDefaultCenter;
@property (nonatomic, assign) uintptr_t observerAddress;
@property (nonatomic, copy) NSString *observerClassName;
@property (nonatomic, weak, nullable) id weakObserver;
@property (nonatomic, assign) BOOL tracksWeakReference;
@property (nonatomic, assign) BOOL isBlockObserver;
@property (nonatomic, copy) NSString *notificationName;
@property (nonatomic, copy) NSString *selectorName;
@property (nonatomic, assign) uintptr_t objectAddress;
@property (nonatomic, copy) NSString *objectClassName;
@property (nonatomic, copy) NSString *callerImage;
@property (nonatomic, copy) NSString *callerSymbol;
@property (nonatomic, copy) NSString *callerOffset;
@property (nonatomic, assign) BOOL isAppBundle;
@property (nonatomic, assign) CFAbsoluteTime registeredAt;
@end

@implementation LCDebugNotifObserverRecord
@end

// MARK: - Safety & Caller Attribution Helpers

static BOOL LCNotifIsInternalObserver(id _Nullable observer) {
    if (!observer) return YES;
    Class cls = object_getClass(observer);
    if (!cls) return YES;
    const char *name = class_getName(cls);
    if (!name) return YES;
    return (strncmp(name, "LCDebug", 7) == 0);
}

static BOOL LCNotifSupportsWeakReference(id _Nullable obj) {
    if (!obj) return NO;
    uintptr_t raw = (uintptr_t)(__bridge void *)obj;
    if ((raw & 0x8000000000000001ULL) != 0) {
        return NO;
    }
    Class cls = object_getClass(obj);
    if (!cls || class_isMetaClass(cls)) {
        return NO;
    }
    const char *name = class_getName(cls);
    if (!name ||
        strncmp(name, "_NSZombie_", 10) == 0 ||
        strncmp(name, "_CNZombie_", 10) == 0 ||
        strcmp(name, "NSAutoreleasePool") == 0 ||
        strncmp(name, "OS_object", 9) == 0 ||
        strncmp(name, "OS_dispatch_", 12) == 0) {
        return NO;
    }
    SEL allowSel = sel_registerName("allowsWeakReference");
    if (!class_respondsToSelector(cls, allowSel)) {
        return NO;
    }
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(obj, allowSel);
    } @catch (__unused NSException *ex) {
        return NO;
    }
}

static void LCNotifInitSelfImageBaseOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Dl_info info;
        memset(&info, 0, sizeof(info));
        if (dladdr((const void *)&LCNotifInitSelfImageBaseOnce, &info) != 0) {
            gLCSelfImageBase = info.dli_fbase;
        }
    });
}

static BOOL LCNotifIsSystemPath(const char * _Nullable path) {
    if (!path || path[0] == '\0') return YES;
    return (strncmp(path, "/System/", 8) == 0 || strncmp(path, "/usr/lib/", 9) == 0);
}

static BOOL LCNotifIsNotificationPlumbingImage(const char * _Nullable path) {
    if (!path || path[0] == '\0') return YES;
    if (strstr(path, "/Foundation.framework/") != NULL ||
        strstr(path, "/CoreFoundation.framework/") != NULL ||
        strstr(path, "/libobjc.") != NULL ||
        strstr(path, "/ModuleLoader.dylib") != NULL) {
        return YES;
    }
    return NO;
}

static void LCNotifCaptureCaller(NSString * _Nonnull __autoreleasing *outImage,
                                 NSString * _Nonnull __autoreleasing *outSymbol,
                                 NSString * _Nonnull __autoreleasing *outOffset,
                                 BOOL *outIsAppBundle) {
    LCNotifInitSelfImageBaseOnce();
    *outImage = @"";
    *outSymbol = @"";
    *outOffset = @"";
    *outIsAppBundle = NO;

    void *frames[16];
    int count = backtrace(frames, 16);
    if (count <= 0) {
        return;
    }

    Dl_info fallbackInfo;
    void *fallbackFrame = NULL;
    BOOL hasFallback = NO;

    for (int i = 2; i < count; i++) {
        void *addr = frames[i];
        if (!addr) continue;
        Dl_info info;
        memset(&info, 0, sizeof(info));
        if (dladdr(addr, &info) == 0) continue;
        if (gLCSelfImageBase != NULL && info.dli_fbase == gLCSelfImageBase) {
            continue;
        }
        if (!hasFallback) {
            fallbackInfo = info;
            fallbackFrame = addr;
            hasFallback = YES;
        }
        if (LCNotifIsNotificationPlumbingImage(info.dli_fname)) {
            continue;
        }
        // Prefer the first app-bundle frame if present, or first non-Foundation frame.
        NSString *imgPath = info.dli_fname ? @(info.dli_fname) : @"";
        *outImage = imgPath.lastPathComponent ?: imgPath;
        *outSymbol = info.dli_sname ? @(info.dli_sname) : @"";
        if (info.dli_fbase && (uintptr_t)addr >= (uintptr_t)info.dli_fbase) {
            uintptr_t off = (uintptr_t)addr - (uintptr_t)info.dli_fbase;
            *outOffset = [NSString stringWithFormat:@"0x%llx", (unsigned long long)off];
        }
        *outIsAppBundle = !LCNotifIsSystemPath(info.dli_fname);
        return;
    }

    if (hasFallback) {
        NSString *imgPath = fallbackInfo.dli_fname ? @(fallbackInfo.dli_fname) : @"";
        *outImage = imgPath.lastPathComponent ?: imgPath;
        *outSymbol = fallbackInfo.dli_sname ? @(fallbackInfo.dli_sname) : @"";
        if (fallbackInfo.dli_fbase && (uintptr_t)fallbackFrame >= (uintptr_t)fallbackInfo.dli_fbase) {
            uintptr_t off = (uintptr_t)fallbackFrame - (uintptr_t)fallbackInfo.dli_fbase;
            *outOffset = [NSString stringWithFormat:@"0x%llx", (unsigned long long)off];
        }
        *outIsAppBundle = !LCNotifIsSystemPath(fallbackInfo.dli_fname);
    }
}

static void LCNotifRecordObserver(NSNotificationCenter *center,
                                  id observer,
                                  SEL _Nullable selector,
                                  NSNotificationName _Nullable name,
                                  id _Nullable anObject,
                                  BOOL isBlockObserver) {
    if (!center || !observer || LCNotifIsInternalObserver(observer)) {
        return;
    }

    Class obsCls = object_getClass(observer);
    NSString *obsClsName = obsCls ? @(class_getName(obsCls)) : @"Object";
    BOOL supportsWeak = LCNotifSupportsWeakReference(observer);

    NSString *callerImg = @"";
    NSString *callerSym = @"";
    NSString *callerOff = @"";
    BOOL isApp = NO;
    LCNotifCaptureCaller(&callerImg, &callerSym, &callerOff, &isApp);

    LCDebugNotifObserverRecord *rec = [[LCDebugNotifObserverRecord alloc] init];
    rec.centerAddress = (uintptr_t)(__bridge void *)center;
    rec.isDefaultCenter = (center == NSNotificationCenter.defaultCenter);
    rec.observerAddress = (uintptr_t)(__bridge void *)observer;
    rec.observerClassName = obsClsName;
    if (supportsWeak) {
        rec.weakObserver = observer;
        rec.tracksWeakReference = YES;
    } else {
        rec.tracksWeakReference = NO;
    }
    rec.isBlockObserver = isBlockObserver;
    rec.notificationName = name ?: @"*";
    rec.selectorName = isBlockObserver ? @"<block>" : (selector ? @(sel_getName(selector)) : @"");
    rec.objectAddress = anObject ? (uintptr_t)(__bridge void *)anObject : 0;
    if (anObject) {
        Class objCls = object_getClass(anObject);
        rec.objectClassName = objCls ? @(class_getName(objCls)) : @"Object";
    } else {
        rec.objectClassName = @"";
    }
    rec.callerImage = callerImg;
    rec.callerSymbol = callerSym;
    rec.callerOffset = callerOff;
    rec.isAppBundle = isApp;
    rec.registeredAt = CFAbsoluteTimeGetCurrent();

    os_unfair_lock_lock(&gLCNotifLock);
    if (!gLCNotifEntries) {
        gLCNotifEntries = [NSMutableArray arrayWithCapacity:256];
    }
    [gLCNotifEntries addObject:rec];
    if (gLCNotifEntries.count > kLCDebugMaxTrackedNotifObservers) {
        // Evict oldest entry to keep memory strictly bounded.
        [gLCNotifEntries removeObjectAtIndex:0];
    }
    os_unfair_lock_unlock(&gLCNotifLock);
}

static void LCNotifRemoveObserverRecords(NSNotificationCenter *center,
                                         id _Nullable observer,
                                         NSNotificationName _Nullable name,
                                         id _Nullable anObject) {
    if (!center || !observer) {
        return;
    }
    uintptr_t centerAddr = (uintptr_t)(__bridge void *)center;
    uintptr_t obsAddr = (uintptr_t)(__bridge void *)observer;
    uintptr_t objAddr = anObject ? (uintptr_t)(__bridge void *)anObject : 0;

    os_unfair_lock_lock(&gLCNotifLock);
    if (gLCNotifEntries.count > 0) {
        NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
        NSUInteger count = gLCNotifEntries.count;
        for (NSUInteger i = 0; i < count; i++) {
            LCDebugNotifObserverRecord *rec = gLCNotifEntries[i];
            if (rec.centerAddress != centerAddr || rec.observerAddress != obsAddr) {
                continue;
            }
            if (name != nil && ![rec.notificationName isEqualToString:name]) {
                continue;
            }
            if (anObject != nil && rec.objectAddress != objAddr) {
                continue;
            }
            [toRemove addIndex:i];
        }
        if (toRemove.count > 0) {
            [gLCNotifEntries removeObjectsAtIndexes:toRemove];
        }
    }
    os_unfair_lock_unlock(&gLCNotifLock);
}

// MARK: - NSNotificationCenter Swizzles

@implementation NSNotificationCenter (LCDebugNotificationRegistryHooks)

- (void)lcdebug_addObserver:(id)observer
                   selector:(SEL)aSelector
                       name:(nullable NSNotificationName)aName
                     object:(nullable id)anObject {
    [self lcdebug_addObserver:observer selector:aSelector name:aName object:anObject];
    if (gLCNotifReentryGuard) return;
    gLCNotifReentryGuard = YES;
    @autoreleasepool {
        LCNotifRecordObserver(self, observer, aSelector, aName, anObject, NO);
    }
    gLCNotifReentryGuard = NO;
}

- (id<NSObject>)lcdebug_addObserverForName:(nullable NSNotificationName)name
                                    object:(nullable id)obj
                                     queue:(nullable NSOperationQueue *)queue
                                usingBlock:(void (^)(NSNotification *note))block {
    id<NSObject> token = [self lcdebug_addObserverForName:name object:obj queue:queue usingBlock:block];
    if (gLCNotifReentryGuard || !token) return token;
    gLCNotifReentryGuard = YES;
    @autoreleasepool {
        LCNotifRecordObserver(self, token, NULL, name, obj, YES);
    }
    gLCNotifReentryGuard = NO;
    return token;
}

- (void)lcdebug_removeObserver:(id)observer {
    [self lcdebug_removeObserver:observer];
    if (gLCNotifReentryGuard) return;
    gLCNotifReentryGuard = YES;
    LCNotifRemoveObserverRecords(self, observer, nil, nil);
    gLCNotifReentryGuard = NO;
}

- (void)lcdebug_removeObserver:(id)observer
                          name:(nullable NSNotificationName)aName
                        object:(nullable id)anObject {
    [self lcdebug_removeObserver:observer name:aName object:anObject];
    if (gLCNotifReentryGuard) return;
    gLCNotifReentryGuard = YES;
    LCNotifRemoveObserverRecords(self, observer, aName, anObject);
    gLCNotifReentryGuard = NO;
}

@end

// MARK: - LCDebugNotificationRegistry

@implementation LCDebugNotificationRegistry

+ (void)installIfNeeded {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LCNotifInitSelfImageBaseOnce();
        Class ncClass = NSNotificationCenter.class;
        BOOL ok1 = LCDebugSafeSwizzleInstanceMethod(ncClass,
                                                    @selector(addObserver:selector:name:object:),
                                                    @selector(lcdebug_addObserver:selector:name:object:));
        BOOL ok2 = LCDebugSafeSwizzleInstanceMethod(ncClass,
                                                    @selector(addObserverForName:object:queue:usingBlock:),
                                                    @selector(lcdebug_addObserverForName:object:queue:usingBlock:));
        BOOL ok3 = LCDebugSafeSwizzleInstanceMethod(ncClass,
                                                    @selector(removeObserver:),
                                                    @selector(lcdebug_removeObserver:));
        BOOL ok4 = LCDebugSafeSwizzleInstanceMethod(ncClass,
                                                    @selector(removeObserver:name:object:),
                                                    @selector(lcdebug_removeObserver:name:object:));
        if (ok1 || ok2 || ok3 || ok4) {
            atomic_store(&gLCNotifInstalled, YES);
        }
    });
}

+ (NSDictionary *)captureObserversAppOnly:(BOOL)appOnly
                               leakedOnly:(BOOL)leakedOnly
                                    limit:(NSUInteger)limit {
    [self installIfNeeded];
    NSUInteger cappedLimit = (limit == 0) ? 200 : MIN(limit, (NSUInteger)1000);

    NSArray<LCDebugNotifObserverRecord *> *snapshot = nil;
    os_unfair_lock_lock(&gLCNotifLock);
    snapshot = gLCNotifEntries ? [gLCNotifEntries copy] : @[];
    os_unfair_lock_unlock(&gLCNotifLock);

    LCDebugObjectRegistry *registry = [LCDebugObjectRegistry shared];
    NSMutableArray<NSDictionary<NSString *, id> *> *results = [NSMutableArray arrayWithCapacity:MIN(snapshot.count, cappedLimit)];
    NSUInteger leakedTotal = 0;
    NSUInteger appTotal = 0;

    for (LCDebugNotifObserverRecord *rec in snapshot) {
        id liveObserver = rec.tracksWeakReference ? rec.weakObserver : nil;
        BOOL isDeallocated = (rec.tracksWeakReference && liveObserver == nil);
        if (isDeallocated) leakedTotal++;
        if (rec.isAppBundle) appTotal++;

        if (appOnly && !rec.isAppBundle) continue;
        if (leakedOnly && !isDeallocated) continue;
        if (results.count >= cappedLimit) continue;

        NSMutableDictionary<NSString *, id> *item = [@{
            @"name": rec.notificationName ?: @"*",
            @"observerClass": rec.observerClassName ?: @"Object",
            @"observerPtr": [NSString stringWithFormat:@"0x%llx", (unsigned long long)rec.observerAddress],
            @"selector": rec.selectorName ?: @"",
            @"isBlockObserver": @(rec.isBlockObserver),
            @"isDeallocated": @(isDeallocated),
            @"isLeaked": @(isDeallocated),
            @"isDefaultCenter": @(rec.isDefaultCenter),
            @"objectClass": rec.objectClassName ?: @"",
            @"objectPtr": rec.objectAddress ? [NSString stringWithFormat:@"0x%llx", (unsigned long long)rec.objectAddress] : @"",
            @"callerImage": rec.callerImage ?: @"",
            @"callerSymbol": rec.callerSymbol ?: @"",
            @"callerOffset": rec.callerOffset ?: @"",
            @"isAppBundle": @(rec.isAppBundle),
            @"registeredAt": @(rec.registeredAt)
        } mutableCopy];

        if (liveObserver != nil) {
            item[@"observerHandle"] = [registry registerObject:liveObserver];
        }
        [results addObject:item];
    }

    return @{
        @"ok": @YES,
        @"installed": @(atomic_load(&gLCNotifInstalled)),
        @"appOnly": @(appOnly),
        @"leakedOnly": @(leakedOnly),
        @"totalTracked": @(snapshot.count),
        @"appObserverCount": @(appTotal),
        @"leakedCount": @(leakedTotal),
        @"count": @(results.count),
        @"observers": results
    };
}

@end
