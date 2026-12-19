//
//  LCDebugAgent.m
//  ModuleLoader
//
//  100% JIT-less in-process live developer instrumentation agent for LiveContainer.
//  Provides unified logging (stdout/stderr with line buffering, NSLog/NSLogv GOT hook,
//  OSLogStore incremental capture, crash/exception/signal capture), non-invasive
//  NSURLSession + WKWebView network inspection, UI/Window/Tab/Navigation/Touch/Notification
//  event hooks, multi-scene view hierarchy + dynamic X-Ray + Tap-to-Inspect, Mach telemetry,
//  a full in-app Liquid Glass floating debugger overlay, and a non-blocking HTTP/SSE
//  local + LAN Web Console server.
//

@import Foundation;
@import UIKit;
@import QuartzCore;
@import Security;
@import OSLog;
@import WebKit;

#include <arpa/inet.h>
#include <dlfcn.h>
#include <dns_sd.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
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
#include <net/if.h>
#include <netinet/in.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <poll.h>
#if __has_feature(ptrauth_calls)
#include <ptrauth.h>
#endif
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/ucontext.h>
#include <unistd.h>

#import "../LiveContainer/utils.h"
#import "NetworkEngine/LCDebugNetworkEngine.h"
#import "RuntimeInspector/LCDebugDatabaseInspector.h"
#import "RuntimeInspector/LCDebugHeapScanner.h"
#import "RuntimeInspector/LCDebugMemoryPeek.h"
#import "RuntimeInspector/LCDebugMethodTracer.h"
#import "RuntimeInspector/LCDebugNotificationRegistry.h"
#import "RuntimeInspector/LCDebugObjectRegistry.h"
#import "RuntimeInspector/LCDebugRuntimeInspector.h"
#import "RuntimeInspector/LCDebugScriptEngine.h"

extern NSDictionary *LCProfileGetTelemetrySnapshot(void);

#ifndef CS_OPS_STATUS
#define CS_OPS_STATUS 0
#endif

static _Atomic BOOL gLCDebugXRayAtomic = NO;
static _Atomic BOOL gLCDebugNotifMonitorAtomic = NO;
static _Atomic BOOL gLCDebugAgentActive = NO;

static uint32_t (*g_orig_dyld_image_count)(void) = NULL;
static const char *(*g_orig_dyld_get_image_name)(uint32_t) = NULL;
static const struct mach_header *(*g_orig_dyld_get_image_header)(uint32_t) = NULL;

static void (*g_orig_NSLogv)(NSString *format, va_list args) = NULL;
static _Thread_local BOOL gLCInNSLogHook = NO;
static _Thread_local BOOL gLCInNotifHook = NO;
static _Thread_local BOOL gLCInTabSelectHook = NO;
static os_unfair_lock gLCSendActionDedupLock = OS_UNFAIR_LOCK_INIT;
static CFAbsoluteTime gLCLastSendActionTime = 0;
static NSString *gLCLastSendActionKey = nil;

static char gLCCrashLogPath[PATH_MAX] = {0};

static os_unfair_lock gLCRecentNSLogLock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<NSString *> *gLCRecentNSLogMessages = nil;

static void LCRecordRecentNSLogMessage(NSString *msg) {
    if (msg.length == 0) return;
    os_unfair_lock_lock(&gLCRecentNSLogLock);
    if (!gLCRecentNSLogMessages) {
        gLCRecentNSLogMessages = [NSMutableArray arrayWithCapacity:24];
    }
    [gLCRecentNSLogMessages addObject:msg];
    if (gLCRecentNSLogMessages.count > 24) {
        [gLCRecentNSLogMessages removeObjectAtIndex:0];
    }
    os_unfair_lock_unlock(&gLCRecentNSLogLock);
}

static BOOL LCMatchesRecentNSLogMessage(NSString *msg) {
    if (msg.length == 0) return NO;
    os_unfair_lock_lock(&gLCRecentNSLogLock);
    BOOL found = NO;
    for (NSString *recent in gLCRecentNSLogMessages) {
        if ([msg isEqualToString:recent] || [msg hasSuffix:recent]) {
            found = YES;
            break;
        }
    }
    os_unfair_lock_unlock(&gLCRecentNSLogLock);
    return found;
}

static uint32_t LCDebugImageCount(void) {
    return g_orig_dyld_image_count ? g_orig_dyld_image_count() : _dyld_image_count();
}

static const char *LCDebugImageName(uint32_t idx) {
    return g_orig_dyld_get_image_name ? g_orig_dyld_get_image_name(idx) : _dyld_get_image_name(idx);
}

static __attribute__((unused)) const struct mach_header *LCDebugImageHeader(uint32_t idx) {
    return g_orig_dyld_get_image_header ? g_orig_dyld_get_image_header(idx) : _dyld_get_image_header(idx);
}

static BOOL LCDebugIsInternalDebugClass(Class cls) {
    if (!cls) return NO;
    const char *name = class_getName(cls);
    return name && strncmp(name, "LCDebug", 7) == 0;
}

// MARK: - JSON Safety Helper

static id LCSanitizeJSONValue(id obj) {
    if (!obj || obj == (id)kCFNull) {
        return NSNull.null;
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
        static NSISO8601DateFormatter *isoFmt = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            isoFmt = [[NSISO8601DateFormatter alloc] init];
        });
        @synchronized(isoFmt) {
            return [isoFmt stringFromDate:(NSDate *)obj] ?: @"";
        }
    }
    if ([obj isKindOfClass:NSData.class]) {
        NSData *d = (NSData *)obj;
        return [NSString stringWithFormat:@"<Data %lu bytes>", (unsigned long)d.length];
    }
    if ([obj isKindOfClass:NSURL.class]) {
        return ((NSURL *)obj).absoluteString ?: @"";
    }
    if ([obj isKindOfClass:NSArray.class]) {
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:((NSArray *)obj).count];
        for (id item in (NSArray *)obj) {
            [arr addObject:LCSanitizeJSONValue(item)];
        }
        return arr;
    }
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithCapacity:((NSDictionary *)obj).count];
        [(NSDictionary *)obj enumerateKeysAndObjectsUsingBlock:^(id key, id val, BOOL *stop) {
            NSString *keyStr = [key isKindOfClass:NSString.class] ? key : [key description];
            if (keyStr) {
                dict[keyStr] = LCSanitizeJSONValue(val);
            }
        }];
        return dict;
    }
    return [obj description] ?: @"";
}

static NSData *LCJSONDataFromObject(id obj) {
    id safeObj = LCSanitizeJSONValue(obj);
    if (![NSJSONSerialization isValidJSONObject:safeObj]) {
        safeObj = @{ @"value": [obj description] ?: @"" };
    }
    return [NSJSONSerialization dataWithJSONObject:safeObj options:0 error:nil] ?: [NSData dataWithBytes:"{}" length:2];
}

static NSString *LCJSONStringFromObject(id obj) {
    return [[NSString alloc] initWithData:LCJSONDataFromObject(obj) encoding:NSUTF8StringEncoding] ?: @"{}";
}

// MARK: - Networking & Window Helpers

static NSString *LCBestLANIPv4Address(void) {
    int (*real_getifaddrs)(struct ifaddrs **) = (int (*)(struct ifaddrs **))dlsym(RTLD_NEXT, "getifaddrs");
    void (*real_freeifaddrs)(struct ifaddrs *) = (void (*)(struct ifaddrs *))dlsym(RTLD_NEXT, "freeifaddrs");
    struct ifaddrs *interfaces = NULL;
    int rc = real_getifaddrs ? real_getifaddrs(&interfaces) : getifaddrs(&interfaces);
    if (rc != 0 || !interfaces) {
        return nil;
    }
    NSString *wifiIP = nil;
    NSString *fallbackIP = nil;
    for (struct ifaddrs *cursor = interfaces; cursor != NULL; cursor = cursor->ifa_next) {
        if (!cursor->ifa_addr || cursor->ifa_addr->sa_family != AF_INET) {
            continue;
        }
        if (!(cursor->ifa_flags & IFF_UP) || (cursor->ifa_flags & IFF_LOOPBACK)) {
            continue;
        }
        const struct sockaddr_in *addr = (const struct sockaddr_in *)cursor->ifa_addr;
        char ipBuf[INET_ADDRSTRLEN] = {0};
        if (!inet_ntop(AF_INET, &addr->sin_addr, ipBuf, sizeof(ipBuf))) {
            continue;
        }
        NSString *name = cursor->ifa_name ? @(cursor->ifa_name) : @"";
        NSString *ip = @(ipBuf);
        if ([name isEqualToString:@"en0"] || [name isEqualToString:@"en1"]) {
            wifiIP = ip;
            break;
        }
        if ([name hasPrefix:@"en"] || [name hasPrefix:@"bridge"]) {
            fallbackIP = fallbackIP ?: ip;
        }
    }
    if (real_freeifaddrs) {
        real_freeifaddrs(interfaces);
    } else {
        freeifaddrs(interfaces);
    }
    return wifiIP ?: fallbackIP;
}

static NSArray<UIWindow *> *LCVisibleGuestWindows(void) {
    NSMutableArray<UIWindow *> *result = [NSMutableArray array];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *win in ws.windows) {
            if (LCDebugIsInternalDebugClass(win.class)) continue;
            if (!win.isHidden && win.alpha > 0.01) {
                [result addObject:win];
            }
        }
    }
    [result sortUsingComparator:^NSComparisonResult(UIWindow *a, UIWindow *b) {
        if (a.windowLevel != b.windowLevel) {
            return a.windowLevel > b.windowLevel ? NSOrderedAscending : NSOrderedDescending;
        }
        if (a.isKeyWindow != b.isKeyWindow) {
            return a.isKeyWindow ? NSOrderedAscending : NSOrderedDescending;
        }
        return NSOrderedSame;
    }];
    return result;
}

static UIWindowScene *LCActiveForegroundWindowScene(void) {
    UIWindowScene *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState == UISceneActivationStateForegroundActive) {
            return ws;
        }
        if (!fallback && ws.activationState == UISceneActivationStateForegroundInactive) {
            fallback = ws;
        }
        if (!fallback) {
            fallback = ws;
        }
    }
    return fallback;
}

static UIWindow *LCActiveGuestWindow(void) {
    NSArray<UIWindow *> *wins = LCVisibleGuestWindows();
    for (UIWindow *win in wins) {
        if (win.isKeyWindow) return win;
    }
    return wins.firstObject;
}

// MARK: - Forward Declarations

@interface LCDebugServer : NSObject
+ (instancetype)shared;
- (void)start;
- (void)appendLogStream:(NSString *)stream
                  level:(NSString *)level
              subsystem:(NSString *)subsystem
               category:(NSString *)category
                   text:(NSString *)text;
- (void)appendLogStream:(NSString *)stream text:(NSString *)text;
- (void)recordUIEventKind:(NSString *)kind
                    title:(NSString *)title
                   detail:(NSString *)detail
                   target:(NSString *)target
           viewController:(NSString *)vcName
                   window:(NSString *)windowName;
- (NSDictionary *)currentStatusDictionary;
- (NSArray<NSDictionary *> *)logsSnapshot;
- (NSArray<NSDictionary *> *)networkSnapshot;
- (NSArray<NSDictionary *> *)uiEventsSnapshot;
- (void)clearLogs;
- (void)clearNetwork;
- (void)clearUIEvents;
- (void)setXRayEnabled:(BOOL)enabled;
- (void)setTapInspectEnabled:(BOOL)enabled;
- (void)setNotificationMonitorEnabled:(BOOL)enabled;
- (void)setLANEnabled:(BOOL)enabled;
- (void)simulateMemoryWarning;
- (NSDictionary *)captureViewHierarchy;
- (NSArray *)captureLoadedDylibs;
- (uint64_t)dataRevision;
- (NSDictionary *)captureScreenshotWithTree:(BOOL)includeTree
                                   maxWidth:(NSInteger)maxWidth
                               includeImage:(BOOL)includeImage
                                     format:(NSString *)format
                                    quality:(CGFloat)quality;
- (NSDictionary *)executeDriveSteps:(NSArray<NSDictionary *> *)steps;
- (NSDictionary *)captureTestEvents;
@end

// MARK: - NSLog / NSLogv Hook & Signal/Exception Crash Capture (100% JIT-less)

static void LCDebugHook_NSLogv(NSString *format, va_list args) {
    if (!gLCInNSLogHook && format && atomic_load(&gLCDebugAgentActive)) {
        gLCInNSLogHook = YES;
        va_list copyArgs;
        va_copy(copyArgs, args);
        @autoreleasepool {
            @try {
                NSString *formatted = [[NSString alloc] initWithFormat:format arguments:copyArgs];
                if (formatted.length > 0) {
                    LCRecordRecentNSLogMessage(formatted);
                    [LCDebugServer.shared appendLogStream:@"nslog" level:@"info" subsystem:nil category:nil text:formatted];
                }
            } @catch (__unused NSException *ex) {
                // Never crash a guest app while formatting a debug log
            } @finally {
                va_end(copyArgs);
                gLCInNSLogHook = NO;
            }
        }
    }
    if (g_orig_NSLogv) {
        g_orig_NSLogv(format, args);
    }
}

static void LCDebugHook_NSLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    LCDebugHook_NSLogv(format, args);
    va_end(args);
}

// Strictly async-signal-safe formatting & write helpers (stack-only, zero locks/malloc/ObjC).
static void LCAsyncWriteAll(int fd, const char *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);
        if (n > 0) {
            off += (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

static void LCAsyncWriteCStr(int fd, const char *s) {
    if (!s) return;
    size_t len = 0;
    while (s[len] != '\0') len++;
    LCAsyncWriteAll(fd, s, len);
}

static void LCAsyncWriteInt64(int fd, int64_t val) {
    char tmp[32];
    size_t pos = sizeof(tmp);
    uint64_t uval = 0;
    bool neg = (val < 0);
    if (neg) {
        uval = (uint64_t)(-(val + 1)) + 1ULL;
    } else {
        uval = (uint64_t)val;
    }
    if (uval == 0) {
        tmp[--pos] = '0';
    } else {
        while (uval > 0 && pos > 1) {
            tmp[--pos] = (char)('0' + (uval % 10ULL));
            uval /= 10ULL;
        }
    }
    if (neg && pos > 0) {
        tmp[--pos] = '-';
    }
    LCAsyncWriteAll(fd, tmp + pos, sizeof(tmp) - pos);
}

static void LCAsyncWriteHex64(int fd, uint64_t val) {
    static const char kHexDigits[] = "0123456789abcdef";
    char buf[18];
    buf[0] = '0';
    buf[1] = 'x';
    for (int i = 0; i < 16; i++) {
        unsigned shift = (unsigned)((15 - i) * 4);
        buf[2 + i] = kHexDigits[(val >> shift) & 0xFULL];
    }
    LCAsyncWriteAll(fd, buf, sizeof(buf));
}

static void LCDebugSignalHandler(int sig, siginfo_t *info, void *context) {
    if (gLCCrashLogPath[0] != '\0') {
        int fd = open(gLCCrashLogPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
        if (fd >= 0) {
            const char *sigName = "SIGNAL";
            switch (sig) {
                case SIGABRT: sigName = "SIGABRT"; break;
                case SIGSEGV: sigName = "SIGSEGV"; break;
                case SIGBUS:  sigName = "SIGBUS"; break;
                case SIGILL:  sigName = "SIGILL"; break;
                case SIGFPE:  sigName = "SIGFPE"; break;
                default: break;
            }
            LCAsyncWriteCStr(fd, "=== Crash Signal Caught: ");
            LCAsyncWriteCStr(fd, sigName);
            LCAsyncWriteCStr(fd, " (sig=");
            LCAsyncWriteInt64(fd, (int64_t)sig);
            LCAsyncWriteCStr(fd, ") ===\n");
            if (info) {
                LCAsyncWriteCStr(fd, "si_code=");
                LCAsyncWriteInt64(fd, (int64_t)info->si_code);
                LCAsyncWriteCStr(fd, "\nsi_addr=");
                LCAsyncWriteHex64(fd, (uint64_t)(uintptr_t)info->si_addr);
                LCAsyncWriteCStr(fd, "\n");
            }
#if defined(__arm64__) || defined(__aarch64__)
            if (context) {
                ucontext_t *uc = (ucontext_t *)context;
                if (uc->uc_mcontext) {
#if defined(__DARWIN_OPAQUE_ARM_THREAD_STATE64) && __DARWIN_OPAQUE_ARM_THREAD_STATE64
                    uintptr_t pc = (uintptr_t)uc->uc_mcontext->__ss.__opaque_pc;
                    uintptr_t lr = (uintptr_t)uc->uc_mcontext->__ss.__opaque_lr;
                    uintptr_t fp = (uintptr_t)uc->uc_mcontext->__ss.__opaque_fp;
#if __has_feature(ptrauth_calls)
                    pc = (uintptr_t)ptrauth_strip((void *)pc, ptrauth_key_process_independent_code);
                    lr = (uintptr_t)ptrauth_strip((void *)lr, ptrauth_key_process_independent_code);
                    fp = (uintptr_t)ptrauth_strip((void *)fp, ptrauth_key_process_independent_data);
#endif
#elif defined(__darwin_arm_thread_state64_get_pc)
                    uintptr_t pc = (uintptr_t)__darwin_arm_thread_state64_get_pc(uc->uc_mcontext->__ss);
                    uintptr_t lr = (uintptr_t)__darwin_arm_thread_state64_get_lr(uc->uc_mcontext->__ss);
                    uintptr_t fp = (uintptr_t)__darwin_arm_thread_state64_get_fp(uc->uc_mcontext->__ss);
#else
                    uintptr_t pc = (uintptr_t)uc->uc_mcontext->__ss.__pc;
                    uintptr_t lr = (uintptr_t)uc->uc_mcontext->__ss.__lr;
                    uintptr_t fp = (uintptr_t)uc->uc_mcontext->__ss.__fp;
#endif
                    LCAsyncWriteCStr(fd, "pc=");
                    LCAsyncWriteHex64(fd, (uint64_t)pc);
                    LCAsyncWriteCStr(fd, "\nlr=");
                    LCAsyncWriteHex64(fd, (uint64_t)lr);
                    LCAsyncWriteCStr(fd, "\nfp=");
                    LCAsyncWriteHex64(fd, (uint64_t)fp);
                    LCAsyncWriteCStr(fd, "\nbacktrace:\n");

                    int frameIdx = 0;
                    if (pc != 0) {
                        LCAsyncWriteCStr(fd, "  #");
                        LCAsyncWriteInt64(fd, frameIdx++);
                        LCAsyncWriteCStr(fd, " ");
                        LCAsyncWriteHex64(fd, (uint64_t)pc);
                        LCAsyncWriteCStr(fd, "\n");
                    }
                    if (lr != 0 && lr != pc) {
                        LCAsyncWriteCStr(fd, "  #");
                        LCAsyncWriteInt64(fd, frameIdx++);
                        LCAsyncWriteCStr(fd, " ");
                        LCAsyncWriteHex64(fd, (uint64_t)lr);
                        LCAsyncWriteCStr(fd, "\n");
                    }

                    uintptr_t curFP = fp;
                    mach_port_t selfTask = mach_task_self();
                    while (frameIdx < 16 && curFP != 0 && (curFP & 0x7U) == 0) {
                        uint64_t frameRecord[2] = { 0, 0 };
                        mach_vm_size_t outSize = 0;
                        kern_return_t kr = mach_vm_read_overwrite(selfTask,
                                                                  (mach_vm_address_t)curFP,
                                                                  (mach_vm_size_t)sizeof(frameRecord),
                                                                  (mach_vm_address_t)frameRecord,
                                                                  &outSize);
                        if (kr != KERN_SUCCESS || outSize != sizeof(frameRecord)) {
                            break;
                        }
                        uintptr_t nextFP = (uintptr_t)frameRecord[0];
                        uintptr_t savedLR = (uintptr_t)frameRecord[1];
#if __has_feature(ptrauth_calls)
                        nextFP = (uintptr_t)ptrauth_strip((void *)nextFP, ptrauth_key_process_independent_data);
                        savedLR = (uintptr_t)ptrauth_strip((void *)savedLR, ptrauth_key_process_independent_code);
#endif
                        if (savedLR == 0) {
                            break;
                        }
                        LCAsyncWriteCStr(fd, "  #");
                        LCAsyncWriteInt64(fd, frameIdx++);
                        LCAsyncWriteCStr(fd, " ");
                        LCAsyncWriteHex64(fd, (uint64_t)savedLR);
                        LCAsyncWriteCStr(fd, "\n");

                        if (nextFP <= curFP || (nextFP - curFP) > (16U * 1024U * 1024U)) {
                            break;
                        }
                        curFP = nextFP;
                    }
                }
            }
#else
            (void)context;
#endif
            close(fd);
        }
    }
    signal(sig, SIG_DFL);
    raise(sig);
}

__attribute__((visibility("default")))
void LCDebugAgentRecordUncaughtException(NSException *exception) {
    if (!exception) return;
    NSString *stack = [exception.callStackSymbols componentsJoinedByString:@"\n"] ?: @"";
    NSString *msg = [NSString stringWithFormat:@"Uncaught NSException %@: %@\n%@",
                     exception.name ?: @"Exception",
                     exception.reason ?: @"(no reason)",
                     stack];
    if (gLCCrashLogPath[0] != '\0') {
        NSString *path = @(gLCCrashLogPath);
        [msg writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    if (atomic_load(&gLCDebugAgentActive)) {
        [LCDebugServer.shared appendLogStream:@"crash" level:@"fault" subsystem:@"Exception" category:exception.name text:msg];
    }
}

// MARK: - UI / Window / Tab / Navigation / Touch / Notification Hooks (100% JIT-less)

static NSString *LCDebugOwningViewControllerName(UIView *view) {
    UIResponder *r = view.nextResponder;
    while (r) {
        if ([r isKindOfClass:UIViewController.class]) {
            return NSStringFromClass(r.class) ?: @"";
        }
        r = r.nextResponder;
    }
    return @"";
}

static NSArray<NSString *> *LCDebugResponderChain(UIResponder *responder) {
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    UIResponder *cursor = responder;
    int guard = 0;
    while (cursor && guard < 24) {
        [chain addObject:NSStringFromClass(cursor.class) ?: @"?"];
        cursor = cursor.nextResponder;
        guard++;
    }
    return chain;
}

static char kLCXRaySavedBorderKey;

static UIColor *LCDebugColorForClassName(NSString *name) {
    NSUInteger h = name.hash;
    CGFloat hue = ((h & 0xFF) / 255.0);
    return [UIColor colorWithHue:hue saturation:0.85 brightness:0.95 alpha:0.9];
}

static void LCApplyXRayToSingleView(UIView *view, BOOL enabled) {
    if (!view || LCDebugIsInternalDebugClass(view.class)) return;
    if (view.window && LCDebugIsInternalDebugClass(view.window.class)) return;
    CALayer *layer = view.layer;
    NSArray *saved = objc_getAssociatedObject(view, &kLCXRaySavedBorderKey);
    if (enabled) {
        if (saved && layer.borderWidth == 1.0) {
            return; // Already styled; avoid redundant layer churn on every layoutSubviews
        }
        if (!saved) {
            id savedColor = layer.borderColor ? [UIColor colorWithCGColor:layer.borderColor] : NSNull.null;
            objc_setAssociatedObject(view, &kLCXRaySavedBorderKey, @[@(layer.borderWidth), savedColor], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        layer.borderWidth = 1.0;
        layer.borderColor = LCDebugColorForClassName(NSStringFromClass(view.class)).CGColor;
    } else if (saved.count == 2) {
        layer.borderWidth = ((NSNumber *)saved[0]).doubleValue;
        id savedColor = saved[1];
        layer.borderColor = [savedColor isKindOfClass:UIColor.class] ? ((UIColor *)savedColor).CGColor : NULL;
        objc_setAssociatedObject(view, &kLCXRaySavedBorderKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void LCApplyXRayToView(UIView *view, BOOL enabled) {
    if (!view || LCDebugIsInternalDebugClass(view.class)) return;
    LCApplyXRayToSingleView(view, enabled);
    for (UIView *sub in view.subviews) {
        LCApplyXRayToView(sub, enabled);
    }
}

@implementation UIView (LCDebugXRayHook)
- (void)lcDebug_layoutSubviews {
    [self lcDebug_layoutSubviews];
    if (atomic_load(&gLCDebugXRayAtomic)) {
        LCApplyXRayToSingleView(self, YES);
    } else if (objc_getAssociatedObject(self, &kLCXRaySavedBorderKey) != nil) {
        // Restore recycled/previously-detached cells cleanly once X-Ray is disabled
        LCApplyXRayToSingleView(self, NO);
    }
}
@end

@implementation UIApplication (LCDebugEventHook)
- (void)lcDebug_sendEvent:(UIEvent *)event {
    if (atomic_load(&gLCDebugAgentActive) && event.type == UIEventTypeTouches) {
        for (UITouch *touch in event.allTouches) {
            if (touch.phase == UITouchPhaseBegan) {
                UIWindow *win = touch.window;
                UIView *target = touch.view;
                if (win && !LCDebugIsInternalDebugClass(win.class) && (!target || !LCDebugIsInternalDebugClass(target.class))) {
                    CGPoint pt = [touch locationInView:win];
                    NSString *targetName = target ? (NSStringFromClass(target.class) ?: @"UIView") : @"UIWindow";
                    NSString *accId = target.accessibilityIdentifier ?: @"";
                    NSString *vcName = target ? LCDebugOwningViewControllerName(target) : @"";
                    NSString *detail = accId.length > 0
                        ? [NSString stringWithFormat:@"(%.0f, %.0f) id=%@", pt.x, pt.y, accId]
                        : [NSString stringWithFormat:@"(%.0f, %.0f)", pt.x, pt.y];
                    [LCDebugServer.shared recordUIEventKind:@"touch"
                                                      title:[NSString stringWithFormat:@"Tap %@", targetName]
                                                     detail:detail
                                                     target:targetName
                                             viewController:vcName
                                                     window:NSStringFromClass(win.class) ?: @"UIWindow"];
                }
                break;
            }
        }
    }
    [self lcDebug_sendEvent:event];
}

- (BOOL)lcDebug_sendAction:(SEL)action to:(id)target from:(id)sender forEvent:(UIEvent *)event {
    BOOL handled = [self lcDebug_sendAction:action to:target from:sender forEvent:event];
    if (atomic_load(&gLCDebugAgentActive) && action && (!sender || !LCDebugIsInternalDebugClass([sender class])) && (!target || !LCDebugIsInternalDebugClass([target class]))) {
        NSString *selName = @(sel_getName(action));
        NSString *targetName = target ? (NSStringFromClass([target class]) ?: @"") : @"firstResponder";
        NSString *senderName = sender ? (NSStringFromClass([sender class]) ?: @"") : @"nil";
        NSString *key = [NSString stringWithFormat:@"%@->%@.%@", senderName, targetName, selName];
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL shouldRecord = NO;
        os_unfair_lock_lock(&gLCSendActionDedupLock);
        if (!(gLCLastSendActionKey && [gLCLastSendActionKey isEqualToString:key] && (now - gLCLastSendActionTime) < 0.04)) {
            gLCLastSendActionKey = key;
            gLCLastSendActionTime = now;
            shouldRecord = YES;
        }
        os_unfair_lock_unlock(&gLCSendActionDedupLock);
        if (shouldRecord) {
            NSString *vcName = [sender isKindOfClass:UIView.class] ? LCDebugOwningViewControllerName((UIView *)sender) : @"";
            NSString *winName = [sender isKindOfClass:UIView.class] && ((UIView *)sender).window
                ? (NSStringFromClass(((UIView *)sender).window.class) ?: @"")
                : @"";
            [LCDebugServer.shared recordUIEventKind:@"action"
                                              title:[NSString stringWithFormat:@"Action %@", selName]
                                             detail:[NSString stringWithFormat:@"%@ -> %@ (%@)", senderName, targetName, handled ? @"handled" : @"unhandled"]
                                             target:targetName
                                     viewController:vcName
                                             window:winName];
        }
    }
    return handled;
}
@end

@implementation UIViewController (LCDebugLifecycleHook)
- (void)lcDebug_viewDidAppear:(BOOL)animated {
    [self lcDebug_viewDidAppear:animated];
    if (!atomic_load(&gLCDebugAgentActive)) return;
    NSString *clsName = NSStringFromClass(self.class) ?: @"";
    if (LCDebugIsInternalDebugClass(self.class) || [clsName hasPrefix:@"UIInput"] || [clsName hasPrefix:@"_UISystem"]) {
        return;
    }
    NSString *title = self.title ?: self.navigationItem.title ?: @"";
    NSString *detail = title.length > 0 ? [NSString stringWithFormat:@"title=\"%@\"", title] : @"appeared";
    UIWindow *win = self.viewIfLoaded.window;
    [LCDebugServer.shared recordUIEventKind:@"vc"
                                      title:[NSString stringWithFormat:@"Appear %@", clsName]
                                     detail:detail
                                     target:clsName
                             viewController:clsName
                                     window:win ? NSStringFromClass(win.class) : @""];
}

- (void)lcDebug_presentViewController:(UIViewController *)vcToPresent animated:(BOOL)flag completion:(void (^)(void))completion {
    if (atomic_load(&gLCDebugAgentActive) && vcToPresent && !LCDebugIsInternalDebugClass(vcToPresent.class) && !LCDebugIsInternalDebugClass(self.class)) {
        NSString *fromName = NSStringFromClass(self.class) ?: @"";
        NSString *toName = NSStringFromClass(vcToPresent.class) ?: @"";
        UIWindow *win = self.viewIfLoaded.window;
        [LCDebugServer.shared recordUIEventKind:@"modal"
                                          title:[NSString stringWithFormat:@"Present %@", toName]
                                         detail:[NSString stringWithFormat:@"from %@", fromName]
                                         target:toName
                                 viewController:fromName
                                         window:win ? NSStringFromClass(win.class) : @""];
    }
    [self lcDebug_presentViewController:vcToPresent animated:flag completion:completion];
}
@end

@implementation UITabBarController (LCDebugTabHook)
- (void)lcDebug_setSelectedIndex:(NSUInteger)selectedIndex {
    if (gLCInTabSelectHook) {
        [self lcDebug_setSelectedIndex:selectedIndex];
        return;
    }
    gLCInTabSelectHook = YES;
    @try {
        NSUInteger prev = self.selectedIndex;
        [self lcDebug_setSelectedIndex:selectedIndex];
        if (atomic_load(&gLCDebugAgentActive) && prev != selectedIndex && !LCDebugIsInternalDebugClass(self.class)) {
            UIViewController *selVC = (selectedIndex < self.viewControllers.count) ? self.viewControllers[selectedIndex] : nil;
            NSString *vcName = selVC ? NSStringFromClass(selVC.class) : @"";
            UIWindow *win = self.viewIfLoaded.window;
            [LCDebugServer.shared recordUIEventKind:@"tab"
                                              title:[NSString stringWithFormat:@"Tab %lu → %lu", (unsigned long)prev, (unsigned long)selectedIndex]
                                             detail:vcName
                                             target:NSStringFromClass(self.class) ?: @"UITabBarController"
                                     viewController:vcName
                                             window:win ? NSStringFromClass(win.class) : @""];
        }
    } @finally {
        gLCInTabSelectHook = NO;
    }
}

- (void)lcDebug_setSelectedViewController:(UIViewController *)selectedViewController {
    if (gLCInTabSelectHook) {
        [self lcDebug_setSelectedViewController:selectedViewController];
        return;
    }
    gLCInTabSelectHook = YES;
    @try {
        UIViewController *prevVC = self.selectedViewController;
        [self lcDebug_setSelectedViewController:selectedViewController];
        if (atomic_load(&gLCDebugAgentActive) && prevVC != selectedViewController && selectedViewController && !LCDebugIsInternalDebugClass(self.class)) {
            NSString *toName = NSStringFromClass(selectedViewController.class) ?: @"";
            NSString *fromName = prevVC ? NSStringFromClass(prevVC.class) : @"none";
            UIWindow *win = self.viewIfLoaded.window;
            [LCDebugServer.shared recordUIEventKind:@"tab"
                                              title:[NSString stringWithFormat:@"Tab → %@", toName]
                                             detail:[NSString stringWithFormat:@"from %@", fromName]
                                             target:NSStringFromClass(self.class) ?: @"UITabBarController"
                                     viewController:toName
                                             window:win ? NSStringFromClass(win.class) : @""];
        }
    } @finally {
        gLCInTabSelectHook = NO;
    }
}
@end

@implementation UINavigationController (LCDebugNavHook)
- (void)lcDebug_pushViewController:(UIViewController *)viewController animated:(BOOL)animated {
    if (atomic_load(&gLCDebugAgentActive) && viewController && !LCDebugIsInternalDebugClass(viewController.class) && !LCDebugIsInternalDebugClass(self.class)) {
        NSString *vcName = NSStringFromClass(viewController.class) ?: @"";
        UIWindow *win = self.viewIfLoaded.window;
        [LCDebugServer.shared recordUIEventKind:@"nav"
                                          title:[NSString stringWithFormat:@"Push %@", vcName]
                                         detail:[NSString stringWithFormat:@"stack depth %lu", (unsigned long)(self.viewControllers.count + 1)]
                                         target:NSStringFromClass(self.class) ?: @"UINavigationController"
                                 viewController:vcName
                                         window:win ? NSStringFromClass(win.class) : @""];
    }
    [self lcDebug_pushViewController:viewController animated:animated];
}

- (UIViewController *)lcDebug_popViewControllerAnimated:(BOOL)animated {
    UIViewController *popped = [self lcDebug_popViewControllerAnimated:animated];
    if (atomic_load(&gLCDebugAgentActive) && popped && !LCDebugIsInternalDebugClass(popped.class) && !LCDebugIsInternalDebugClass(self.class)) {
        NSString *vcName = NSStringFromClass(popped.class) ?: @"";
        UIWindow *win = self.viewIfLoaded.window;
        [LCDebugServer.shared recordUIEventKind:@"nav"
                                          title:[NSString stringWithFormat:@"Pop %@", vcName]
                                         detail:[NSString stringWithFormat:@"stack depth %lu", (unsigned long)self.viewControllers.count]
                                         target:NSStringFromClass(self.class) ?: @"UINavigationController"
                                 viewController:vcName
                                         window:win ? NSStringFromClass(win.class) : @""];
    }
    return popped;
}
@end

@implementation UIWindow (LCDebugWindowHook)
- (void)lcDebug_makeKeyAndVisible {
    [self lcDebug_makeKeyAndVisible];
    if (atomic_load(&gLCDebugAgentActive) && !LCDebugIsInternalDebugClass(self.class)) {
        NSString *winName = NSStringFromClass(self.class) ?: @"UIWindow";
        NSString *rootVC = self.rootViewController ? NSStringFromClass(self.rootViewController.class) : @"";
        [LCDebugServer.shared recordUIEventKind:@"window"
                                          title:[NSString stringWithFormat:@"Key Window %@", winName]
                                         detail:[NSString stringWithFormat:@"level=%.0f root=%@", self.windowLevel, rootVC]
                                         target:winName
                                 viewController:rootVC
                                         window:winName];
    }
}
@end

@implementation NSNotificationCenter (LCDebugNotifHook)
- (void)lcDebug_postNotificationName:(NSNotificationName)aName object:(id)anObject userInfo:(NSDictionary *)aUserInfo {
    [self lcDebug_postNotificationName:aName object:anObject userInfo:aUserInfo];
    if (atomic_load(&gLCDebugNotifMonitorAtomic) && !gLCInNotifHook && aName.length > 0) {
        if (![aName hasPrefix:@"_UI"] && ![aName hasPrefix:@"NSWillBecomeMultiThreaded"]) {
            gLCInNotifHook = YES;
            @try {
                NSString *objCls = anObject ? NSStringFromClass([anObject class]) : @"nil";
                [LCDebugServer.shared recordUIEventKind:@"notification"
                                                  title:aName
                                                 detail:[NSString stringWithFormat:@"object=%@ keys=%lu", objCls, (unsigned long)aUserInfo.count]
                                                 target:objCls
                                         viewController:@""
                                                 window:@""];
            } @finally {
                gLCInNotifHook = NO;
            }
        }
    }
}
@end

// MARK: - Multi-Window Tap-to-Inspect Overlay

@interface LCDebugInspectOverlayView : UIView
@property (nonatomic, strong) UIView *highlightBox;
@property (nonatomic, copy) void (^onInspectView)(NSDictionary *info);
- (void)handleTap:(UITapGestureRecognizer *)tap;
@end

@implementation LCDebugInspectOverlayView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.02];
        self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _highlightBox = [[UIView alloc] initWithFrame:CGRectZero];
        _highlightBox.layer.borderColor = UIColor.systemCyanColor.CGColor;
        _highlightBox.layer.borderWidth = 2.0;
        _highlightBox.backgroundColor = [UIColor.systemCyanColor colorWithAlphaComponent:0.18];
        _highlightBox.hidden = YES;
        _highlightBox.userInteractionEnabled = NO;
        [self addSubview:_highlightBox];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleTap:)];
        [self addGestureRecognizer:tap];
    }
    return self;
}

- (void)handleTap:(UITapGestureRecognizer *)tap {
    UIWindow *overlayWin = self.window;
    if (!overlayWin) return;
    CGPoint ptInOverlay = [tap locationInView:overlayWin];
    self.hidden = YES;

    UIView *hit = nil;
    UIWindow *hitWindow = nil;
    for (UIWindow *win in LCVisibleGuestWindows()) {
        CGPoint ptInWin = [overlayWin convertPoint:ptInOverlay toWindow:win];
        UIView *candidate = [win hitTest:ptInWin withEvent:nil];
        if (candidate && !LCDebugIsInternalDebugClass(candidate.class)) {
            hit = candidate;
            hitWindow = win;
            break;
        }
    }
    self.hidden = NO;
    if (!hit || !hitWindow) return;

    CGRect rectInWindow = [hit convertRect:hit.bounds toView:hitWindow];
    CGRect rectInSelf = [overlayWin convertRect:rectInWindow fromWindow:hitWindow];
    self.highlightBox.frame = rectInSelf;
    self.highlightBox.hidden = NO;

    NSString *clsName = NSStringFromClass(hit.class) ?: @"";
    NSString *vcName = LCDebugOwningViewControllerName(hit);
    NSArray<NSString *> *chain = LCDebugResponderChain(hit);
    BOOL isSwiftUI = [clsName containsString:@"Hosting"] || [clsName containsString:@"SwiftUI"];

    NSDictionary *info = @{
        @"class": clsName,
        @"viewController": vcName ?: @"",
        @"windowClass": NSStringFromClass(hitWindow.class) ?: @"UIWindow",
        @"frame": NSStringFromCGRect(hit.frame) ?: @"",
        @"bounds": NSStringFromCGRect(hit.bounds) ?: @"",
        @"accessibilityIdentifier": hit.accessibilityIdentifier ?: @"",
        @"accessibilityLabel": hit.accessibilityLabel ?: @"",
        @"alpha": @(hit.alpha),
        @"hidden": @(hit.isHidden),
        @"tag": @(hit.tag),
        @"backgroundColor": hit.backgroundColor ? [hit.backgroundColor description] : @"",
        @"subviewCount": @(hit.subviews.count),
        @"constraintsCount": @(hit.constraints.count),
        @"isSwiftUI": @(isSwiftUI),
        @"responderChain": chain
    };
    if (self.onInspectView) {
        self.onInspectView(info);
    }
}

@end

// MARK: - In-App Floating Liquid Glass Debug Overlay (Classic & Multitask)

@interface LCDebugInAppDrawerViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UISegmentedControl *tabControl;
@property (nonatomic, strong) UISegmentedControl *logFilterControl;
@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *metricsLabel;
@property (nonatomic, strong) UIStackView *headerStack;
@property (nonatomic, strong) UIButton *xrayBtn;
@property (nonatomic, strong) UIButton *notifBtn;
@property (nonatomic, strong) UIButton *lanBtn;
@property (nonatomic, strong) UIButton *netPauseBtn;
@property (nonatomic, strong) NSTimer *refreshTimer;
@property (nonatomic, strong) NSArray<NSDictionary *> *displayRows;
@property (nonatomic, strong) NSArray<NSDictionary *> *cachedRuntimeRows;
@property (nonatomic, assign) uint64_t lastLoadedRevision;
@property (nonatomic, assign) NSInteger lastLoadedTab;
@property (nonatomic, assign) NSInteger lastLoadedLogFilter;
@property (nonatomic, assign) BOOL forceTableReload;
- (void)reloadDataNow;
- (void)handleTabOrFilterChanged;
- (void)handleCopy;
- (void)handleClear;
- (void)handleClose;
- (void)toggleXRay;
- (void)toggleNotifs;
- (void)toggleLAN;
- (void)toggleNetPause;
- (void)triggerMemWarn;
@end

@implementation LCDebugInAppDrawerViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.06 green:0.08 blue:0.12 alpha:0.96];
    self.title = @"LiveContainer Debug";

    UIBarButtonItem *copyBtn = [[UIBarButtonItem alloc] initWithTitle:@"Copy" style:UIBarButtonItemStylePlain target:self action:@selector(handleCopy)];
    UIBarButtonItem *clearBtn = [[UIBarButtonItem alloc] initWithTitle:@"Clear" style:UIBarButtonItemStylePlain target:self action:@selector(handleClear)];
    UIBarButtonItem *closeBtn = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(handleClose)];
    self.navigationItem.leftBarButtonItems = @[copyBtn, clearBtn];
    self.navigationItem.rightBarButtonItem = closeBtn;

    self.metricsLabel = [[UILabel alloc] init];
    self.metricsLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption2] scaledFontForFont:[UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightSemibold]];
    self.metricsLabel.adjustsFontForContentSizeCategory = YES;
    self.metricsLabel.adjustsFontSizeToFitWidth = YES;
    self.metricsLabel.minimumScaleFactor = 0.75;
    self.metricsLabel.textColor = UIColor.systemCyanColor;
    self.metricsLabel.textAlignment = NSTextAlignmentCenter;

    self.tabControl = [[UISegmentedControl alloc] initWithItems:@[@"Console", @"Network", @"UI/Events", @"Runtime"]];
    self.tabControl.selectedSegmentIndex = 0;
    [self.tabControl addTarget:self action:@selector(handleTabOrFilterChanged) forControlEvents:UIControlEventValueChanged];

    self.logFilterControl = [[UISegmentedControl alloc] initWithItems:@[@"All", @"Logs", @"OSLog", @"Web", @"Err"]];
    self.logFilterControl.selectedSegmentIndex = 0;
    [self.logFilterControl addTarget:self action:@selector(handleTabOrFilterChanged) forControlEvents:UIControlEventValueChanged];

    self.xrayBtn = [self makeActionButton:@"X-Ray" action:@selector(toggleXRay)];
    self.notifBtn = [self makeActionButton:@"Notifs" action:@selector(toggleNotifs)];
    self.lanBtn = [self makeActionButton:@"LAN" action:@selector(toggleLAN)];
    self.netPauseBtn = [self makeActionButton:@"Net Cap" action:@selector(toggleNetPause)];
    UIButton *memBtn = [self makeActionButton:@"MemWarn" action:@selector(triggerMemWarn)];

    UIStackView *actionBar = [[UIStackView alloc] initWithArrangedSubviews:@[self.xrayBtn, self.netPauseBtn, self.notifBtn, self.lanBtn, memBtn]];
    actionBar.axis = UILayoutConstraintAxisHorizontal;
    actionBar.distribution = UIStackViewDistributionFillEqually;
    actionBar.spacing = 6;
    [actionBar.heightAnchor constraintGreaterThanOrEqualToConstant:30].active = YES;

    // Vertical stack collapses logFilterControl cleanly when hidden (no blank gap on other tabs)
    self.headerStack = [[UIStackView alloc] initWithArrangedSubviews:@[self.metricsLabel, self.tabControl, self.logFilterControl, actionBar]];
    self.headerStack.axis = UILayoutConstraintAxisVertical;
    self.headerStack.spacing = 6;
    self.headerStack.translatesAutoresizingMaskIntoConstraints = NO;

    self.tableView = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    self.tableView.translatesAutoresizingMaskIntoConstraints = NO;
    self.tableView.backgroundColor = UIColor.clearColor;
    self.tableView.separatorColor = [UIColor colorWithWhite:1 alpha:0.08];
    self.tableView.dataSource = self;
    self.tableView.delegate = self;
    self.tableView.estimatedRowHeight = 44;
    self.tableView.rowHeight = UITableViewAutomaticDimension;

    [self.view addSubview:self.headerStack];
    [self.view addSubview:self.tableView];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.headerStack.topAnchor constraintEqualToAnchor:safe.topAnchor constant:6],
        [self.headerStack.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:12],
        [self.headerStack.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-12],

        [self.tableView.topAnchor constraintEqualToAnchor:self.headerStack.bottomAnchor constant:8],
        [self.tableView.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [self.tableView.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [self.tableView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    self.lastLoadedTab = -1;
    self.lastLoadedLogFilter = -1;
    self.forceTableReload = YES;
    [self reloadDataNow];
    __weak typeof(self) weakSelf = self;
    self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            [timer invalidate];
            return;
        }
        [strongSelf reloadDataNow];
    }];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.forceTableReload = YES;
    [self reloadDataNow];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        [self.refreshTimer invalidate];
        self.refreshTimer = nil;
    }
}

- (void)dealloc {
    [self.refreshTimer invalidate];
}

- (UIButton *)makeActionButton:(NSString *)title action:(SEL)sel {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
    [btn setTitle:title forState:UIControlStateNormal];
    btn.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption2] scaledFontForFont:[UIFont systemFontOfSize:11 weight:UIFontWeightBold]];
    btn.titleLabel.adjustsFontForContentSizeCategory = YES;
    btn.titleLabel.adjustsFontSizeToFitWidth = YES;
    btn.titleLabel.minimumScaleFactor = 0.7;
    btn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
    [btn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    btn.layer.cornerRadius = 10;
    [btn addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    return btn;
}

- (void)handleTabOrFilterChanged {
    if (self.tabControl.selectedSegmentIndex == 3) {
        self.cachedRuntimeRows = nil; // Refresh runtime snapshot on explicit switch to Runtime tab
    }
    self.forceTableReload = YES;
    [self reloadDataNow];
}

- (NSArray<NSDictionary *> *)buildRuntimeRowsFromStatus:(NSDictionary *)st {
    BOOL jit = [st[@"isJIT"] boolValue];
    BOOL lan = [st[@"lanEnabled"] boolValue];
    NSMutableArray *rows = [NSMutableArray array];
    [rows addObject:@{ @"k": @"Bundle ID", @"v": st[@"bundleId"] ?: @"" }];
    [rows addObject:@{ @"k": @"Mode", @"v": jit ? @"JIT Attached (CS_DEBUGGED)" : @"JIT-Less (100% Native Runtime Hooks)" }];
    [rows addObject:@{ @"k": @"Local Port", @"v": [NSString stringWithFormat:@"127.0.0.1:%@", st[@"localPort"]] }];
    if (lan && [st[@"lanIP"] length] > 0) {
        NSString *url = [NSString stringWithFormat:@"http://%@:%@?token=%@", st[@"lanIP"], st[@"lanPort"], st[@"authToken"] ?: @""];
        [rows addObject:@{ @"k": @"Mac LAN Console (Tap to Copy)", @"v": url, @"copy": url }];
    } else {
        [rows addObject:@{ @"k": @"Mac LAN Console", @"v": @"Off (tap LAN button above to enable)" }];
    }
    NSArray *dylibs = [LCDebugServer.shared captureLoadedDylibs];
    NSUInteger appImages = 0;
    for (NSDictionary *d in dylibs) {
        if (![d[@"isSystem"] boolValue]) appImages++;
    }
    [rows addObject:@{ @"k": @"Loaded Images", @"v": [NSString stringWithFormat:@"%lu total (%lu app/modules)", (unsigned long)dylibs.count, (unsigned long)appImages] }];
    [rows addObject:@{ @"k": @"Active Windows", @"v": [NSString stringWithFormat:@"%lu visible guest windows", (unsigned long)LCVisibleGuestWindows().count] }];
    for (NSDictionary *d in dylibs) {
        if (![d[@"isSystem"] boolValue]) {
            [rows addObject:@{ @"k": d[@"name"] ?: @"image", @"v": [NSString stringWithFormat:@"%@ · %@", d[@"base"] ?: @"", d[@"path"] ?: @""] }];
        }
    }
    return rows;
}

- (void)reloadDataNow {
    if (!self.isViewLoaded || self.view.window == nil) {
        return;
    }

    NSDictionary *st = [LCDebugServer.shared currentStatusDictionary];
    BOOL jit = [st[@"isJIT"] boolValue];
    self.metricsLabel.text = [NSString stringWithFormat:@"PID %@ · %.0f%% CPU · %.0f MB · %@ FPS · %@",
                              st[@"pid"], [st[@"cpuPercent"] doubleValue], [st[@"memoryMB"] doubleValue],
                              st[@"fps"], jit ? @"JIT ON" : @"JIT-Less"];
    BOOL xr = [st[@"xrayEnabled"] boolValue];
    BOOL nm = [st[@"notificationMonitorEnabled"] boolValue];
    BOOL lan = [st[@"lanEnabled"] boolValue];
    BOOL netPaused = [st[@"networkPaused"] boolValue];
    self.xrayBtn.backgroundColor = xr ? [UIColor.systemOrangeColor colorWithAlphaComponent:0.75] : [UIColor colorWithWhite:1 alpha:0.10];
    self.notifBtn.backgroundColor = nm ? [UIColor.systemBlueColor colorWithAlphaComponent:0.75] : [UIColor colorWithWhite:1 alpha:0.10];
    self.lanBtn.backgroundColor = lan ? [UIColor.systemGreenColor colorWithAlphaComponent:0.75] : [UIColor colorWithWhite:1 alpha:0.10];
    [self.netPauseBtn setTitle:(netPaused ? @"Net Off" : @"Net On") forState:UIControlStateNormal];
    self.netPauseBtn.backgroundColor = netPaused ? [UIColor.systemRedColor colorWithAlphaComponent:0.65] : [UIColor.systemTealColor colorWithAlphaComponent:0.45];

    NSInteger tab = self.tabControl.selectedSegmentIndex;
    NSInteger filter = self.logFilterControl.selectedSegmentIndex;
    self.logFilterControl.hidden = (tab != 0);

    uint64_t currentRev = [LCDebugServer.shared dataRevision];
    BOOL needsTableReload = self.forceTableReload ||
                            (currentRev != self.lastLoadedRevision) ||
                            (tab != self.lastLoadedTab) ||
                            (tab == 0 && filter != self.lastLoadedLogFilter) ||
                            (tab == 3 && !self.cachedRuntimeRows);
    if (!needsTableReload) {
        return;
    }

    // Avoid interrupting active user scrolling; retry on next tick once idle
    if (self.tableView.isDragging || self.tableView.isDecelerating) {
        return;
    }

    NSArray<NSDictionary *> *nextRows = nil;
    if (tab == 0) {
        NSArray<NSDictionary *> *allLogs = [LCDebugServer.shared logsSnapshot];
        NSMutableArray *filtered = [NSMutableArray array];
        for (NSInteger i = (NSInteger)allLogs.count - 1; i >= 0; i--) {
            NSDictionary *entry = allLogs[(NSUInteger)i];
            NSString *stream = entry[@"stream"] ?: @"";
            NSString *level = entry[@"level"] ?: @"";
            if (filter == 1 && !([stream isEqualToString:@"stdout"] || [stream isEqualToString:@"stderr"] || [stream isEqualToString:@"nslog"])) continue;
            if (filter == 2 && ![stream isEqualToString:@"oslog"]) continue;
            if (filter == 3 && ![stream isEqualToString:@"webview"]) continue;
            if (filter == 4 && !([stream isEqualToString:@"stderr"] || [stream isEqualToString:@"crash"] || [level isEqualToString:@"error"] || [level isEqualToString:@"fault"])) continue;
            [filtered addObject:entry];
            if (filtered.count >= 400) break;
        }
        nextRows = filtered;
    } else if (tab == 1) {
        nextRows = [LCDebugServer.shared networkSnapshot];
    } else if (tab == 2) {
        nextRows = [LCDebugServer.shared uiEventsSnapshot];
    } else {
        if (!self.cachedRuntimeRows) {
            self.cachedRuntimeRows = [self buildRuntimeRowsFromStatus:st];
        }
        nextRows = self.cachedRuntimeRows;
    }

    self.displayRows = nextRows;
    self.lastLoadedRevision = currentRev;
    self.lastLoadedTab = tab;
    self.lastLoadedLogFilter = filter;
    self.forceTableReload = NO;
    [self.tableView reloadData];
}

- (void)toggleXRay {
    NSDictionary *st = [LCDebugServer.shared currentStatusDictionary];
    [LCDebugServer.shared setXRayEnabled:![st[@"xrayEnabled"] boolValue]];
    [self reloadDataNow];
}

- (void)toggleNotifs {
    NSDictionary *st = [LCDebugServer.shared currentStatusDictionary];
    [LCDebugServer.shared setNotificationMonitorEnabled:![st[@"notificationMonitorEnabled"] boolValue]];
    [self reloadDataNow];
}

- (void)toggleLAN {
    NSDictionary *st = [LCDebugServer.shared currentStatusDictionary];
    [LCDebugServer.shared setLANEnabled:![st[@"lanEnabled"] boolValue]];
    self.cachedRuntimeRows = nil;
    self.forceTableReload = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        weakSelf.cachedRuntimeRows = nil;
        weakSelf.forceTableReload = YES;
        [weakSelf reloadDataNow];
    });
}

- (void)toggleNetPause {
    LCDebugNetworkEngine.shared.recordingPaused = !LCDebugNetworkEngine.shared.isRecordingPaused;
    [self reloadDataNow];
}

- (void)triggerMemWarn {
    [LCDebugServer.shared simulateMemoryWarning];
    [self reloadDataNow];
}

- (void)handleCopy {
    NSInteger tab = self.tabControl.selectedSegmentIndex;
    NSMutableString *out = [NSMutableString string];
    if (tab == 0) {
        for (NSDictionary *e in [LCDebugServer.shared logsSnapshot]) {
            [out appendFormat:@"[%@] %@\n", e[@"stream"] ?: @"log", e[@"text"] ?: @""];
        }
    } else if (tab == 1) {
        for (NSDictionary *n in [LCDebugServer.shared networkSnapshot]) {
            [out appendFormat:@"%@ [%@] %@ (%@ms)\n", n[@"method"], n[@"statusCode"], n[@"url"], n[@"durationMs"]];
        }
    } else if (tab == 2) {
        for (NSDictionary *ev in [LCDebugServer.shared uiEventsSnapshot]) {
            [out appendFormat:@"[%@] %@ — %@\n", ev[@"kind"], ev[@"title"], ev[@"detail"]];
        }
    } else {
        out = [LCJSONStringFromObject([LCDebugServer.shared currentStatusDictionary]) mutableCopy];
    }
    UIPasteboard.generalPasteboard.string = out;
}

- (void)handleClear {
    NSInteger tab = self.tabControl.selectedSegmentIndex;
    if (tab == 0) [LCDebugServer.shared clearLogs];
    else if (tab == 1) [LCDebugServer.shared clearNetwork];
    else if (tab == 2) [LCDebugServer.shared clearUIEvents];
    else self.cachedRuntimeRows = nil;
    self.forceTableReload = YES;
    [self reloadDataNow];
}

- (void)handleClose {
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.displayRows.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellID = @"LCDebugCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellID];
        cell.backgroundColor = UIColor.clearColor;
    }

    NSDictionary *row = self.displayRows[(NSUInteger)indexPath.row];
    NSInteger tab = self.tabControl.selectedSegmentIndex;

    UIListContentConfiguration *cfg = [UIListContentConfiguration subtitleCellConfiguration];
    cfg.textProperties.numberOfLines = 3;
    cfg.textProperties.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleFootnote] scaledFontForFont:[UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium]];
    cfg.secondaryTextProperties.numberOfLines = 2;
    cfg.secondaryTextProperties.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption2] scaledFontForFont:[UIFont monospacedSystemFontOfSize:10 weight:UIFontWeightRegular]];
    cfg.secondaryTextProperties.color = [UIColor colorWithWhite:0.72 alpha:1.0];

    if (tab == 0) {
        NSString *stream = row[@"stream"] ?: @"log";
        NSString *level = row[@"level"] ?: @"info";
        NSString *sub = row[@"subsystem"] ?: @"";
        cfg.text = [NSString stringWithFormat:@"[%@%@] %@", stream.uppercaseString, sub.length > 0 ? [@":" stringByAppendingString:sub] : @"", row[@"text"] ?: @""];
        if ([stream isEqualToString:@"crash"] || [stream isEqualToString:@"stderr"] || [level isEqualToString:@"error"] || [level isEqualToString:@"fault"]) {
            cfg.textProperties.color = UIColor.systemRedColor;
        } else if ([level isEqualToString:@"warn"] || [stream isEqualToString:@"nslog"]) {
            cfg.textProperties.color = UIColor.systemYellowColor;
        } else if ([stream isEqualToString:@"oslog"]) {
            cfg.textProperties.color = UIColor.systemMintColor;
        } else {
            cfg.textProperties.color = UIColor.whiteColor;
        }
        cfg.secondaryText = nil;
    } else if (tab == 1) {
        NSInteger code = [row[@"statusCode"] integerValue];
        NSString *state = row[@"state"] ?: @"finished";
        BOOL inFlight = [state isEqualToString:@"pending"] || [state isEqualToString:@"receiving"];
        NSString *badge = inFlight ? @"LIVE" : [NSString stringWithFormat:@"%ld", (long)code];
        cfg.text = [NSString stringWithFormat:@"%@ [%@] %@ms · %@", row[@"method"] ?: @"GET", badge, row[@"durationMs"] ?: @0, row[@"url"] ?: @""];
        if (inFlight) {
            cfg.textProperties.color = UIColor.systemYellowColor;
        } else if (code >= 200 && code < 300) {
            cfg.textProperties.color = UIColor.systemGreenColor;
        } else if (code == 101 || (code >= 300 && code < 400)) {
            cfg.textProperties.color = UIColor.systemCyanColor;
        } else {
            cfg.textProperties.color = UIColor.systemRedColor;
        }
        cfg.secondaryText = [NSString stringWithFormat:@"%@ · %@ B · %@", row[@"mechanism"] ?: row[@"source"] ?: @"urlsession", row[@"bytes"] ?: @0, row[@"mimeType"] ?: @""];
    } else if (tab == 2) {
        cfg.text = [NSString stringWithFormat:@"[%@] %@", [row[@"kind"] uppercaseString] ?: @"UI", row[@"title"] ?: @""];
        cfg.textProperties.color = UIColor.systemCyanColor;
        cfg.secondaryText = [NSString stringWithFormat:@"%@ · VC: %@", row[@"detail"] ?: @"", row[@"viewController"] ?: @"-"];
    } else {
        cfg.text = row[@"k"] ?: @"";
        cfg.textProperties.color = UIColor.whiteColor;
        cfg.secondaryText = row[@"v"] ?: @"";
    }

    cell.contentConfiguration = cfg;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSDictionary *row = self.displayRows[(NSUInteger)indexPath.row];
    NSInteger tab = self.tabControl.selectedSegmentIndex;
    if (tab == 3 && [row[@"copy"] length] > 0) {
        UIPasteboard.generalPasteboard.string = row[@"copy"];
        return;
    }
    NSString *detailText = nil;
    if (tab == 1) {
        NSString *txId = row[@"id"] ?: @"";
        BOOL redact = LCDebugNetworkEngine.shared.redactSensitive;
        NSDictionary *reqFull = txId.length > 0 ? [LCDebugNetworkEngine.shared bodyPayloadForTransactionId:txId part:@"request" redact:redact] : nil;
        NSDictionary *respFull = txId.length > 0 ? [LCDebugNetworkEngine.shared bodyPayloadForTransactionId:txId part:@"response" redact:redact] : nil;
        NSString *reqText = ([reqFull[@"text"] length] > 0) ? reqFull[@"text"] : (row[@"requestBodyPreview"] ?: @"");
        NSString *respText = ([respFull[@"text"] length] > 0) ? respFull[@"text"] : (([respFull[@"hexPreview"] length] > 0) ? respFull[@"hexPreview"] : (row[@"responseBodyPreview"] ?: @""));
        if (respText.length > 4000) {
            respText = [[respText substringToIndex:4000] stringByAppendingString:@"\n… (use Debug Studio for full viewer)"];
        }
        detailText = [NSString stringWithFormat:@"cURL:\n%@\n\nRequest Headers:\n%@\n\nResponse Headers:\n%@\n\nRequest Body:\n%@\n\nResponse:\n%@",
                      row[@"curl"] ?: @"",
                      LCJSONStringFromObject(row[@"requestHeaders"] ?: @{}),
                      LCJSONStringFromObject(row[@"responseHeaders"] ?: @{}),
                      reqText,
                      respText];
    } else {
        detailText = LCJSONStringFromObject(row);
    }
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Entry Details" message:detailText preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Copy" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        UIPasteboard.generalPasteboard.string = detailText;
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Close" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end

@interface LCDebugOverlayRootViewController : UIViewController
@property (nonatomic, weak) UIView *pillContainer;
- (void)clampPillToSafeArea;
@end

@implementation LCDebugOverlayRootViewController

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self clampPillToSafeArea];
}

- (void)clampPillToSafeArea {
    UIView *pill = self.pillContainer;
    if (!pill) return;
    CGRect bounds = self.view.bounds;
    if (CGRectIsEmpty(bounds)) return;
    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGFloat halfW = pill.bounds.size.width * 0.5 + 8;
    CGFloat halfH = pill.bounds.size.height * 0.5 + 8;
    CGFloat minX = MAX(halfW, insets.left + halfW);
    CGFloat maxX = MAX(minX, bounds.size.width - MAX(halfW, insets.right + halfW));
    CGFloat minY = MAX(halfH, insets.top + halfH);
    CGFloat maxY = MAX(minY, bounds.size.height - MAX(halfH, insets.bottom + halfH));
    CGPoint c = pill.center;
    c.x = MAX(minX, MIN(maxX, c.x));
    c.y = MAX(minY, MIN(maxY, c.y));
    pill.center = c;
}

@end

@interface LCDebugOverlayWindow : UIWindow
@property (nonatomic, strong) UIView *pillContainer;
@property (nonatomic, strong) UILabel *statusLabel;
@end

@implementation LCDebugOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.rootViewController.presentedViewController != nil) {
        return [super hitTest:point withEvent:event];
    }
    UIView *hit = [super hitTest:point withEvent:event];
    if (!hit || hit == self || hit == self.rootViewController.view) {
        return nil;
    }
    return hit;
}

@end

// MARK: - Mac Web Console HTML

static NSString *LCDebugWebConsoleHTML(void) {
    return @
    "<!DOCTYPE html><html lang='en'><head><meta charset='utf-8'/>"
    "<meta name='viewport' content='width=device-width,initial-scale=1'/>"
    "<title>LiveContainer Debug Studio</title>"
    "<style>"
    ":root{--bg:#0b0f17;--card:rgba(255,255,255,.06);--b:rgba(255,255,255,.12);--acc:#38bdf8;--txt:#f8fafc;--sub:#94a3b8}"
    "*{box-sizing:border-box}body{margin:0;font-family:-apple-system,BlinkMacSystemFont,'SF Pro Text',sans-serif;background:radial-gradient(circle at 20% 0%,#13223a,#0b0f17 65%);color:var(--txt);min-height:100vh;display:flex;flex-direction:column}"
    "header{padding:12px 18px;border-bottom:1px solid var(--b);backdrop-filter:blur(18px);display:flex;flex-wrap:wrap;gap:10px;align-items:center;justify-content:space-between;background:rgba(15,23,42,.72);position:sticky;top:0;z-index:10}"
    ".pills{display:flex;flex-wrap:wrap;gap:8px;align-items:center}.pill{padding:5px 10px;border-radius:999px;background:var(--card);border:1px solid var(--b);font-size:12px;font-weight:600}"
    ".btn{cursor:pointer;padding:6px 12px;border-radius:999px;border:1px solid var(--b);background:rgba(56,189,248,.16);color:var(--txt);font-size:12px;font-weight:600}.btn.on{background:#0284c7;border-color:#38bdf8}.btn:hover{filter:brightness(1.15)}"
    ".tabs{display:flex;gap:6px;padding:10px 18px;border-bottom:1px solid var(--b);flex-wrap:wrap}.tab{cursor:pointer;padding:6px 12px;border-radius:10px;background:transparent;color:var(--sub);border:none;font-weight:600}.tab.active{background:var(--card);color:var(--txt);border:1px solid var(--b)}"
    "main{flex:1;padding:16px 18px;overflow:auto}.panel{display:none}.panel.active{display:block}"
    ".logbox{background:#05080f;border:1px solid var(--b);border-radius:12px;padding:12px;font:12px/1.45 ui-monospace,SFMono-Regular,Menlo,monospace;max-height:68vh;overflow:auto;white-space:pre-wrap;word-break:break-word}"
    ".row{padding:10px;border:1px solid var(--b);border-radius:12px;background:var(--card);margin-bottom:8px;font-size:12px}"
    ".search{width:100%;max-width:420px;padding:8px 12px;border-radius:10px;border:1px solid var(--b);background:rgba(0,0,0,.35);color:var(--txt);margin-bottom:10px}"
    "code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;color:#7dd3fc}"
    "</style></head><body>"
    "<header>"
    "<div class='pills'><strong id='title'>LiveContainer Debug</strong><span class='pill' id='p-pid'>PID -</span><span class='pill' id='p-cpu'>CPU -</span><span class='pill' id='p-ram'>RAM -</span><span class='pill' id='p-fps'>FPS -</span><span class='pill' id='p-jit'>JIT-Less</span></div>"
    "<div class='pills'><button class='btn' id='b-xray' onclick=\"act('toggle_xray')\">UI X-Ray</button><button class='btn' id='b-tap' onclick=\"act('toggle_tap_inspect')\">Tap Inspect</button><button class='btn' id='b-notif' onclick=\"act('toggle_notifications')\">Notifs</button><button class='btn' onclick=\"act('memory_warning')\">Mem Warning</button><button class='btn' onclick=\"act('clear_logs')\">Clear Logs</button></div>"
    "</header>"
    "<div class='tabs'>"
    "<button class='tab active' onclick=\"showTab('console',this)\">Console</button>"
    "<button class='tab' onclick=\"showTab('network',this)\">Network</button>"
    "<button class='tab' onclick=\"showTab('events',this)\">UI & Events</button>"
    "<button class='tab' onclick=\"showTab('hierarchy',this);loadHierarchy()\">Hierarchy</button>"
    "<button class='tab' onclick=\"showTab('dylibs',this);loadDylibs();searchClasses()\">Dylibs & ObjC</button>"
    "<button class='tab' onclick=\"showTab('sandbox',this);loadSandbox()\">Sandbox & Keys</button>"
    "<button class='tab' onclick=\"showTab('frida',this);loadFrida()\">Frida / LLDB</button>"
    "</div>"
    "<main>"
    "<div id='tapbanner' class='row' style='display:none'></div>"
    "<div id='console' class='panel active'><input class='search' id='logFilter' placeholder='Filter stdout / stderr / NSLog / OSLog / WebView...' oninput='renderLogs()'/><div class='logbox' id='logbox'></div></div>"
    "<div id='network' class='panel'>"
    "<div class='pills' style='margin-bottom:10px'>"
    "<input class='search' style='margin:0;flex:1' id='netFilter' placeholder='Filter URL, host, method, status, MIME...' oninput='renderNets()'/>"
    "<button class='btn on' id='b-net-pause' onclick='toggleNetPause()'>Capture ON</button>"
    "<button class='btn on' id='b-net-redact' onclick='toggleNetRedact()'>Real Data (No Redact)</button>"
    "<button class='btn' onclick=\"setNetScope('all',this)\">All</button>"
    "<button class='btn' onclick=\"setNetScope('err',this)\">Errors</button>"
    "<button class='btn' onclick=\"setNetScope('gql',this)\">GQL</button>"
    "<button class='btn' onclick=\"setNetScope('ws',this)\">WS</button>"
    "<button class='btn' id='a-net-har' onclick='exportHar()'>Export HAR</button>"
    "<button class='btn' onclick=\"act('clear_network')\">Clear</button>"
    "</div>"
    "<div class='pill' id='netStats' style='margin-bottom:10px;display:inline-block'>0 requests</div>"
    "<div id='netlist'></div>"
    "</div>"
    "<div id='events' class='panel'><div id='evlist'></div></div>"
    "<div id='hierarchy' class='panel'><div class='logbox' id='hierbox'>Loading...</div></div>"
    "<div id='dylibs' class='panel'><input class='search' id='clsQ' placeholder='Search Objective-C class...' oninput='searchClasses()'/><div id='dylibbox'></div><div id='clsbox'></div></div>"
    "<div id='sandbox' class='panel'><div class='logbox' id='sbox'>Loading...</div></div>"
    "<div id='frida' class='panel'><div class='logbox' id='fbox'>Loading...</div></div>"
    "</main>"
    "<script>"
    "let logs=[],nets=[],evs=[],netScope='all',netPaused=false,netRedact=false;"
    "const ALLOWED_IMG_MIMES=new Set(['image/png','image/jpeg','image/gif','image/webp']);"
    "let authToken=(new URLSearchParams(location.search).get('token')||'').trim()||(function(){try{return sessionStorage.getItem('lc_dbg_token')||'';}catch(e){return '';}})();"
    "if(authToken){try{sessionStorage.setItem('lc_dbg_token',authToken);}catch(e){}}"
    "function ensureToken(force){if(!authToken||force){const v=window.prompt('Enter LiveContainer Debug session token:');if(v&&v.trim()){authToken=v.trim();try{sessionStorage.setItem('lc_dbg_token',authToken);}catch(e){}}}return authToken;}"
    "async function apiFetch(url,opts){const o=Object.assign({},opts||{});const h=Object.assign({},o.headers||{});if(authToken)h['Authorization']='Bearer '+authToken;o.headers=h;let r=await fetch(url,o);if(r.status===401){authToken='';try{sessionStorage.removeItem('lc_dbg_token');}catch(e){}if(ensureToken(true)){h['Authorization']='Bearer '+authToken;r=await fetch(url,o);}}return r;}"
    "function showTab(id,el){document.querySelectorAll('.panel').forEach(p=>p.classList.remove('active'));document.querySelectorAll('.tab').forEach(t=>t.classList.remove('active'));document.getElementById(id).classList.add('active');el.classList.add('active');}"
    "function fmtBytes(b){b=Number(b||0);if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';return (b/1048576).toFixed(2)+' MB';}"
    "function setNetScope(s,btn){netScope=s;renderNets();}"
    "function upsertNet(n){const i=nets.findIndex(x=>x.id===n.id);if(i>=0){nets[i]=n;}else{nets.unshift(n);if(nets.length>1000)nets.pop();}renderNets();}"
    "function renderSelectedView(v){if(!v)return;const b=document.getElementById('tapbanner');b.style.display='block';const st=document.createElement('strong');st.textContent='Inspected View: ';const c1=document.createElement('code');c1.textContent=String(v.class||'');const c2=document.createElement('code');c2.textContent=String(v.viewController||'-');b.replaceChildren(st,c1,document.createTextNode(' | VC: '),c2,document.createTextNode(' | '+String(v.frame||'')));}"
    "function applyStatus(s){if(!s||s.error)return;document.getElementById('title').textContent=s.bundleId||'LiveContainer';document.getElementById('p-pid').textContent='PID '+s.pid;document.getElementById('p-cpu').textContent='CPU '+(s.cpuPercent||0).toFixed(1)+'%';document.getElementById('p-ram').textContent='RAM '+(s.memoryMB||0).toFixed(1)+' MB';document.getElementById('p-fps').textContent=(s.fps||0)+' FPS';document.getElementById('p-jit').textContent=s.isJIT?'JIT ON':'JIT-Less';document.getElementById('b-xray').classList.toggle('on',!!s.xrayEnabled);document.getElementById('b-tap').classList.toggle('on',!!s.tapInspectEnabled);document.getElementById('b-notif').classList.toggle('on',!!s.notificationMonitorEnabled);netPaused=!!s.networkPaused;const np=document.getElementById('b-net-pause');if(np){np.textContent=netPaused?'Capture Paused':'Capture ON';np.classList.toggle('on',!netPaused);}if(typeof s.networkRedactSensitive==='boolean'){netRedact=s.networkRedactSensitive;const nr=document.getElementById('b-net-redact');if(nr){nr.textContent=netRedact?'Redact ON':'Real Data (No Redact)';nr.classList.toggle('on',!netRedact);}}if(s.selectedView)renderSelectedView(s.selectedView);}"
    "async function exportHar(){const r=await apiFetch('/api/network/har?redact='+(netRedact?'1':'0'));if(!r.ok)return;const blob=await r.blob();const u=URL.createObjectURL(blob);const a=document.createElement('a');a.href=u;a.download='livecontainer-network.har';document.body.appendChild(a);a.click();a.remove();setTimeout(()=>URL.revokeObjectURL(u),1000);}"
    "async function toggleNetPause(){await apiFetch('/api/action',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:'set_network_paused',paused:!netPaused})});applyStatus(await(await apiFetch('/api/status')).json());}"
    "async function toggleNetRedact(){await apiFetch('/api/action',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:'set_network_settings',redactSensitive:!netRedact})});applyStatus(await(await apiFetch('/api/status')).json());nets=await(await apiFetch('/api/network')).json();renderNets();}"
    "async function loadFullNetBody(id,el){if(el.dataset.loaded)return;el.dataset.loaded='1';const rFlag=netRedact?'1':'0';const [rq,rs]=await Promise.all([apiFetch('/api/network/body?id='+encodeURIComponent(id)+'&part=request&redact='+rFlag).then(r=>r.json()),apiFetch('/api/network/body?id='+encodeURIComponent(id)+'&part=response&redact='+rFlag).then(r=>r.json())]);const n=nets.find(x=>x.id===id)||{};let rqTxt=rq.text||rq.hexPreview||n.requestBodyPreview||'';let rsTxt=rs.text||rs.hexPreview||n.responseBodyPreview||'';try{if(rqTxt.trim().startsWith('{')||rqTxt.trim().startsWith('['))rqTxt=JSON.stringify(JSON.parse(rqTxt),null,2);}catch(e){}try{if(rsTxt.trim().startsWith('{')||rsTxt.trim().startsWith('['))rsTxt=JSON.stringify(JSON.parse(rsTxt),null,2);}catch(e){}const m=n.metrics?('\\nMetrics: DNS '+n.metrics.dnsMs+'ms · TCP '+n.metrics.connectMs+'ms · TLS '+n.metrics.tlsMs+'ms · Wait '+n.metrics.waitMs+'ms · DL '+n.metrics.responseMs+'ms · '+(n.metrics.protocolName||'-')+' '+(n.metrics.remoteAddress||'')):'';const reqH=rq.requestHeaders||n.requestHeaders||{};const respH=rs.responseHeaders||n.responseHeaders||{};const curlStr=rq.curl||rs.curl||n.curl||'';el.querySelector('pre').textContent=curlStr+m+'\\n\\nRequest Headers:\\n'+JSON.stringify(reqH,null,2)+'\\n\\nResponse Headers:\\n'+JSON.stringify(respH,null,2)+'\\n\\nRequest Body ('+(rq.byteCount||0)+' B):\\n'+rqTxt+'\\n\\nResponse ('+(rs.byteCount||0)+' B):\\n'+rsTxt;const rawMime=String(rs.mimeType||'').split(';')[0].trim().toLowerCase();if(rs.isImage&&typeof rs.base64==='string'&&rs.base64.length>0&&ALLOWED_IMG_MIMES.has(rawMime)&&/^[A-Za-z0-9+/=\\s]+$/.test(rs.base64)){const wrap=document.createElement('div');wrap.style.margin='8px 0';const img=document.createElement('img');img.style.maxWidth='260px';img.style.maxHeight='220px';img.style.borderRadius='8px';img.style.border='1px solid var(--b)';img.src='data:'+rawMime+';base64,'+rs.base64.replace(/\\s+/g,'');wrap.appendChild(img);el.appendChild(wrap);}}"
    "async function replayNet(id){const n=nets.find(x=>x.id===id);if(!n)return;await apiFetch('/api/network/replay',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({transactionId:n.id,method:n.method,url:n.url,headers:n.requestHeaders||{}})});}"
    "function copyCurl(id){const n=nets.find(x=>x.id===id);if(n&&n.curl&&navigator.clipboard){navigator.clipboard.writeText(n.curl);}}"
    "function renderLogs(){let q=document.getElementById('logFilter').value.toLowerCase();let el=document.getElementById('logbox');el.textContent=logs.filter(l=>!q||(l.text||'').toLowerCase().includes(q)||(l.stream||'').toLowerCase().includes(q)||(l.subsystem||'').toLowerCase().includes(q)).map(l=>'['+l.stream+(l.subsystem?':'+l.subsystem:'')+'] '+l.text).join('\\n');el.scrollTop=el.scrollHeight;}"
    "function renderNets(){const q=(document.getElementById('netFilter')?document.getElementById('netFilter').value:'').toLowerCase();const shown=nets.filter(n=>{if(netScope==='err'&&!(n.state==='failed'||n.statusCode<0||n.statusCode>=400||n.error))return false;if(netScope==='gql'&&!n.isGraphQL)return false;if(netScope==='ws'&&n.source!=='websocket')return false;if(!q)return true;return (n.url||'').toLowerCase().includes(q)||(n.method||'').toLowerCase().includes(q)||String(n.statusCode).includes(q)||(n.mimeType||'').toLowerCase().includes(q);});const totalB=shown.reduce((a,b)=>a+Number(b.bytes||0),0);const errs=shown.filter(n=>n.state==='failed'||n.statusCode<0||n.statusCode>=400).length;document.getElementById('netStats').textContent=shown.length+' / '+nets.length+' requests · '+fmtBytes(totalB)+' · '+errs+' errors';const el=document.getElementById('netlist');const frag=document.createDocumentFragment();for(const n of shown){const txId=String(n.id||'');const live=(n.state==='pending'||n.state==='receiving');const badge=live?'LIVE':String(n.statusCode);const col=live?'#facc15':(n.statusCode>=200&&n.statusCode<300?'#4ade80':(n.statusCode===101?'#38bdf8':'#f87171'));const tag=n.isGraphQL?(' · GQL '+(n.graphQLOperation||'')):(n.source==='webview'?' · WebView':(n.source==='websocket'?' · WS':''));const row=document.createElement('div');row.className='row';const hdr=document.createElement('div');const mEl=document.createElement('strong');mEl.textContent=String(n.method||'GET');const bEl=document.createElement('span');bEl.style.color=col;bEl.style.fontWeight='700';bEl.textContent='['+badge+']';const metaEl=document.createElement('span');metaEl.style.color='var(--sub)';metaEl.textContent=String(n.mimeType||'-')+tag;const urlEl=document.createElement('code');urlEl.textContent=String(n.url||'');hdr.append(mEl,document.createTextNode(' '),bEl,document.createTextNode(' '+String(n.durationMs||0)+'ms · '+fmtBytes(n.bytes)+' · '),metaEl,document.createTextNode(' · '),urlEl);const det=document.createElement('details');det.style.marginTop='6px';det.dataset.txId=txId;det.addEventListener('toggle',function(){if(this.open)loadFullNetBody(this.dataset.txId,this);});const sum=document.createElement('summary');sum.textContent='Inspect Payload, Waterfall & Actions';const bar=document.createElement('div');bar.style.margin='6px 0';bar.style.display='flex';bar.style.gap='8px';const copyBtn=document.createElement('button');copyBtn.className='btn';copyBtn.textContent='Copy cURL';copyBtn.dataset.txId=txId;copyBtn.addEventListener('click',function(){copyCurl(this.dataset.txId);});const replayBtn=document.createElement('button');replayBtn.className='btn';replayBtn.textContent='Replay';replayBtn.dataset.txId=txId;replayBtn.addEventListener('click',function(){replayNet(this.dataset.txId);});bar.append(copyBtn,replayBtn);const pre=document.createElement('pre');pre.style.whiteSpace='pre-wrap';pre.style.wordBreak='break-word';pre.textContent='Loading payload...';det.append(sum,bar,pre);row.append(hdr,det);frag.appendChild(row);}el.replaceChildren(frag);}"
    "function renderEvs(){const el=document.getElementById('evlist');const frag=document.createDocumentFragment();for(const e of evs){const row=document.createElement('div');row.className='row';const st=document.createElement('strong');st.textContent='['+String(e.kind||'ui').toUpperCase()+']';const sp=document.createElement('span');sp.style.color='var(--sub)';sp.textContent=String(e.detail||'')+' · VC: '+String(e.viewController||'-');row.append(st,document.createTextNode(' '+String(e.title||'')+' '),sp);frag.appendChild(row);}el.replaceChildren(frag);}"
    "async function act(name){await apiFetch('/api/action',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({action:name})});if(name==='clear_logs'){logs=[];renderLogs();}if(name==='clear_network'){nets=[];renderNets();}if(name==='clear_events'){evs=[];renderEvs();}}"
    "async function loadHierarchy(){let r=await apiFetch('/api/hierarchy');document.getElementById('hierbox').textContent=JSON.stringify(await r.json(),null,2);}"
    "async function loadDylibs(){let r=await apiFetch('/api/dylibs');let d=await r.json();const box=document.getElementById('dylibbox');const h=document.createElement('h4');h.textContent='Loaded Images ('+d.length+')';const lb=document.createElement('div');lb.className='logbox';lb.style.maxHeight='220px';lb.textContent=d.map(x=>String(x.base||'')+'  '+String(x.path||'')).join('\\n');box.replaceChildren(h,lb);}"
    "async function searchClasses(){let q=document.getElementById('clsQ').value;let r=await apiFetch('/api/classes?q='+encodeURIComponent(q));let d=await r.json();const box=document.getElementById('clsbox');const h=document.createElement('h4');h.textContent='ObjC Classes ('+d.length+')';const lb=document.createElement('div');lb.className='logbox';lb.style.maxHeight='220px';lb.textContent=d.map(x=>String(x)).join('\\n');box.replaceChildren(h,lb);}"
    "async function loadSandbox(){let r=await apiFetch('/api/sandbox');document.getElementById('sbox').textContent=JSON.stringify(await r.json(),null,2);}"
    "async function loadFrida(){let r=await apiFetch('/api/frida');document.getElementById('fbox').textContent=JSON.stringify(await r.json(),null,2);}"
    "async function boot(){"
    "ensureToken(false);"
    "const stRes=await apiFetch('/api/status');if(!stRes.ok)return;"
    "applyStatus(await stRes.json());"
    "logs=await(await apiFetch('/api/logs')).json();renderLogs();"
    "nets=await(await apiFetch('/api/network')).json();renderNets();"
    "evs=await(await apiFetch('/api/events')).json();renderEvs();"
    "const es=new EventSource('/api/stream?token='+encodeURIComponent(authToken));"
    "es.addEventListener('telemetry',e=>applyStatus(JSON.parse(e.data)));"
    "es.addEventListener('log',e=>{logs.push(JSON.parse(e.data));if(logs.length>2000)logs.shift();renderLogs();});"
    "es.addEventListener('network',e=>upsertNet(JSON.parse(e.data)));"
    "es.addEventListener('uievent',e=>{evs.unshift(JSON.parse(e.data));if(evs.length>500)evs.pop();renderEvs();});"
    "es.addEventListener('tap',e=>renderSelectedView(JSON.parse(e.data)));"
    "}"
    "boot();"
    "</script></body></html>";
}

// MARK: - Core Server & Telemetry

@interface LCDebugServer () {
    os_unfair_lock _dataLock;
    NSString *_lastPublishedLANIP;
    _Atomic BOOL _lanEnabledAtomic;
    _Atomic BOOL _xrayEnabledAtomic;
    _Atomic BOOL _tapInspectEnabledAtomic;
    _Atomic BOOL _notificationMonitorEnabledAtomic;
    _Atomic NSUInteger _errorLogCountAtomic;
    _Atomic uint64_t _dataRevisionAtomic;
    _Atomic BOOL _appInBackgroundAtomic;
    _Atomic NSUInteger _sseClientCountAtomic;
    _Atomic NSInteger _currentFPSAtomic;
    _Atomic double _lastCPUPercentAtomic;
    _Atomic double _lastMemoryMBAtomic;
    _Atomic NSUInteger _lastThreadCountAtomic;
    _Atomic BOOL _lastJITStateAtomic;
    BOOL _telemetryTimerSuspended;
    BOOL _osLogTimerSuspended;
}
@property (nonatomic, strong) dispatch_queue_t serverQueue;
@property (nonatomic, strong) dispatch_queue_t pipeQueue;
@property (nonatomic, strong) dispatch_queue_t osLogQueue;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *logs;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *uiEvents;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *sseClientFDs;
@property (nonatomic, strong) NSMutableString *stdoutLineBuffer;
@property (nonatomic, strong) NSMutableString *stderrLineBuffer;

@property (nonatomic, assign) int localListenFD;
@property (atomic, assign) uint16_t localPort;
@property (nonatomic, strong) dispatch_source_t localAcceptSource;

@property (nonatomic, assign) int lanListenFD;
@property (atomic, assign) uint16_t lanPort;
@property (nonatomic, strong) dispatch_source_t lanAcceptSource;
@property (nonatomic, assign) DNSServiceRef bonjourRef;
@property (nonatomic, strong) dispatch_source_t bonjourSource;
@property (atomic, copy) NSString *lastPublishedLANIP;

@property (nonatomic, assign) int savedStdoutFD;
@property (nonatomic, assign) int savedStderrFD;
@property (nonatomic, strong) dispatch_source_t stdoutSource;
@property (nonatomic, strong) dispatch_source_t stderrSource;
@property (nonatomic, strong) dispatch_source_t osLogTimer;
@property (nonatomic, strong) OSLogStore *osLogStore;
@property (nonatomic, strong) NSDate *lastOSLogDate;
@property (nonatomic, strong) NSMutableSet<NSString *> *seenAtLastOSLogDate;
@property (atomic, assign) BOOL osLogPaused;
@property (atomic, assign) BOOL telemetryPaused;

@property (nonatomic, strong) dispatch_source_t telemetryTimer;
@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) NSUInteger frameCounter;
@property (nonatomic, assign) CFTimeInterval lastFPSTimestamp;
@property (atomic, assign) NSInteger currentFPS;
@property (atomic, assign) double lastCPUPercent;
@property (atomic, assign) double lastMemoryMB;
@property (atomic, assign) NSUInteger lastThreadCount;
@property (atomic, assign) BOOL lastJITState;
@property (atomic, assign, readonly) NSUInteger errorLogCount;

@property (atomic, assign, readonly) BOOL xrayEnabled;
@property (atomic, assign, readonly) BOOL tapInspectEnabled;
@property (atomic, assign, readonly) BOOL notificationMonitorEnabled;
@property (atomic, assign, readonly) BOOL lanEnabled;
@property (nonatomic, copy) NSString *authToken;
@property (nonatomic, strong) NSDictionary *selectedViewInfo;
@property (nonatomic, strong) LCDebugInspectOverlayView *inspectOverlay;
@property (nonatomic, strong) LCDebugOverlayWindow *overlayWindow;
@property (nonatomic, assign) BOOL shouldShowInAppOverlay;

// Forward declarations to avoid -Wundeclared-selector warnings
- (void)installNetworkEngine;
- (void)onDisplayLinkTick:(CADisplayLink *)link;
- (void)handleSceneOrWindowActivated:(NSNotification *)note;
- (void)handleAppDidEnterBackground:(NSNotification *)note;
- (void)handleAppWillEnterForeground:(NSNotification *)note;
- (void)handleAppDidBecomeActive:(NSNotification *)note;
- (void)handleAppDidFinishLaunching:(NSNotification *)note;
- (void)ensureSocketsAliveOnServerQueue;
- (void)updateSamplingTimersState;
- (void)handleOverlayPillPan:(UIPanGestureRecognizer *)pan;
- (void)handleOverlayPillTap;
@end

static NSString *LCDebugGenerateRandomToken(void) {
    uint8_t bytes[16] = {0};
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) {
        arc4random_buf(bytes, sizeof(bytes));
    }
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(bytes) * 2];
    for (size_t i = 0; i < sizeof(bytes); i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    return [hex copy];
}

static BOOL LCDebugConstantTimeEquals(NSString *a, NSString *b) {
    if (!a || !b) return NO;
    const char *ca = a.UTF8String;
    const char *cb = b.UTF8String;
    if (!ca || !cb) return NO;
    size_t la = strlen(ca);
    size_t lb = strlen(cb);
    if (la != lb || la == 0) return NO;
    uint8_t diff = 0;
    for (size_t i = 0; i < la; i++) {
        diff |= (uint8_t)ca[i] ^ (uint8_t)cb[i];
    }
    return diff == 0;
}

static void LCSendAllBlocking(int fd, const uint8_t *bytes, size_t length) {
    size_t sent = 0;
    while (sent < length) {
        ssize_t n = send(fd, bytes + sent, length - sent, 0);
        if (n <= 0) break;
        sent += (size_t)n;
    }
}

@implementation LCDebugServer

+ (instancetype)shared {
    static LCDebugServer *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[LCDebugServer alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _dataLock = OS_UNFAIR_LOCK_INIT;
        atomic_init(&_lanEnabledAtomic, NO);
        atomic_init(&_xrayEnabledAtomic, NO);
        atomic_init(&_tapInspectEnabledAtomic, NO);
        atomic_init(&_notificationMonitorEnabledAtomic, NO);
        atomic_init(&_errorLogCountAtomic, 0);
        atomic_init(&_dataRevisionAtomic, 1);
        atomic_init(&_appInBackgroundAtomic, NO);
        atomic_init(&_sseClientCountAtomic, 0);
        atomic_init(&_currentFPSAtomic, 0);
        atomic_init(&_lastCPUPercentAtomic, 0.0);
        atomic_init(&_lastMemoryMBAtomic, 0.0);
        atomic_init(&_lastThreadCountAtomic, 0);
        atomic_init(&_lastJITStateAtomic, NO);
        _telemetryTimerSuspended = YES;
        _osLogTimerSuspended = YES;
        _serverQueue = dispatch_queue_create("com.kdt.livecontainer.debugserver", DISPATCH_QUEUE_SERIAL);
        _pipeQueue = dispatch_queue_create("com.kdt.livecontainer.debug.pipe", DISPATCH_QUEUE_SERIAL);
        _osLogQueue = dispatch_queue_create("com.kdt.livecontainer.debug.oslog", DISPATCH_QUEUE_SERIAL);
        _logs = [NSMutableArray array];
        _uiEvents = [NSMutableArray array];
        _sseClientFDs = [NSMutableArray array];
        _stdoutLineBuffer = [NSMutableString string];
        _stderrLineBuffer = [NSMutableString string];
        _localListenFD = -1;
        _lanListenFD = -1;
        _savedStdoutFD = -1;
        _savedStderrFD = -1;
        _bonjourRef = NULL;
        _authToken = LCDebugGenerateRandomToken();
        _lastOSLogDate = [NSDate dateWithTimeIntervalSinceNow:-2.0];
        _seenAtLastOSLogDate = [NSMutableSet set];
    }
    return self;
}

- (NSString *)lastPublishedLANIP {
    os_unfair_lock_lock(&_dataLock);
    NSString *copy = [_lastPublishedLANIP copy];
    os_unfair_lock_unlock(&_dataLock);
    return copy;
}

- (void)setLastPublishedLANIP:(NSString *)lastPublishedLANIP {
    NSString *copy = [lastPublishedLANIP copy];
    os_unfair_lock_lock(&_dataLock);
    _lastPublishedLANIP = copy;
    os_unfair_lock_unlock(&_dataLock);
}

- (BOOL)lanEnabled {
    return atomic_load(&_lanEnabledAtomic);
}

- (BOOL)xrayEnabled {
    return atomic_load(&_xrayEnabledAtomic);
}

- (BOOL)tapInspectEnabled {
    return atomic_load(&_tapInspectEnabledAtomic);
}

- (BOOL)notificationMonitorEnabled {
    return atomic_load(&_notificationMonitorEnabledAtomic);
}

- (NSInteger)currentFPS {
    return atomic_load(&_currentFPSAtomic);
}

- (void)setCurrentFPS:(NSInteger)currentFPS {
    atomic_store(&_currentFPSAtomic, currentFPS);
}

- (double)lastCPUPercent {
    return atomic_load(&_lastCPUPercentAtomic);
}

- (void)setLastCPUPercent:(double)lastCPUPercent {
    atomic_store(&_lastCPUPercentAtomic, lastCPUPercent);
}

- (double)lastMemoryMB {
    return atomic_load(&_lastMemoryMBAtomic);
}

- (void)setLastMemoryMB:(double)lastMemoryMB {
    atomic_store(&_lastMemoryMBAtomic, lastMemoryMB);
}

- (NSUInteger)lastThreadCount {
    return atomic_load(&_lastThreadCountAtomic);
}

- (void)setLastThreadCount:(NSUInteger)lastThreadCount {
    atomic_store(&_lastThreadCountAtomic, lastThreadCount);
}

- (BOOL)lastJITState {
    return atomic_load(&_lastJITStateAtomic);
}

- (void)setLastJITState:(BOOL)lastJITState {
    atomic_store(&_lastJITStateAtomic, lastJITState);
}

- (NSUInteger)errorLogCount {
    return atomic_load(&_errorLogCountAtomic);
}

- (uint64_t)dataRevision {
    return atomic_load(&_dataRevisionAtomic);
}

- (void)bumpDataRevision {
    atomic_fetch_add(&_dataRevisionAtomic, 1);
}

- (void)start {
    signal(SIGPIPE, SIG_IGN);
    atomic_store(&gLCDebugAgentActive, YES);

    const char *studioHosted = getenv("LC_DEBUG_STUDIO_HOSTED");
    self.shouldShowInAppOverlay = !(studioHosted && studioHosted[0] == '1');

    [self pruneDeadSessionFiles];
    [self installCrashHooks];
    [self installLogTee];
    [self installNSLogHook];
    [self startOSLogPolling];
    [self installNetworkEngine];
    [self installUIAndEventHooks];
    __weak typeof(self) weakSelf = self;
    [[LCDebugScriptEngine shared] configureUIHandlersWithDriveBlock:^NSDictionary *(NSDictionary *payload) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return @{ @"ok": @NO, @"error": @"Debug server unavailable" };
        NSArray *steps = [payload[@"steps"] isKindOfClass:NSArray.class] ? payload[@"steps"] : nil;
        if (steps.count == 0) return @{ @"ok": @NO, @"error": @"No steps provided" };
        return [strongSelf executeDriveSteps:steps];
    } screenshotBlock:^NSDictionary *(NSDictionary *options) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return @{ @"ok": @NO, @"error": @"Debug server unavailable" };
        BOOL includeTree = options[@"tree"] ? [options[@"tree"] boolValue] : YES;
        BOOL includeImage = options[@"image"] ? [options[@"image"] boolValue] : YES;
        NSInteger maxWidth = options[@"maxWidth"] ? [options[@"maxWidth"] integerValue] : 720;
        NSString *format = [options[@"format"] isKindOfClass:NSString.class] ? options[@"format"] : @"png";
        CGFloat quality = options[@"quality"] ? (CGFloat)[options[@"quality"] doubleValue] : (CGFloat)0.78;
        return [strongSelf captureScreenshotWithTree:includeTree
                                            maxWidth:maxWidth
                                        includeImage:includeImage
                                              format:format
                                             quality:quality];
    } networkBlock:^NSArray *(NSUInteger limit) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return @[];
        NSArray *all = [strongSelf networkSnapshot];
        if (limit == 0 || all.count <= limit) return all;
        return [all subarrayWithRange:NSMakeRange(0, limit)];
    }];
    [self startLocalServer];
    [self startTelemetry];

    [self appendLogStream:@"debug"
                    level:@"info"
                subsystem:@"LiveContainer"
                 category:@"agent"
                     text:[NSString stringWithFormat:@"Debug Agent started (PID %d, 100%% JIT-Less hooks active)", getpid()]];

    if ([NSUserDefaults respondsToSelector:@selector(lcSharedDefaults)]) {
        if ([[NSUserDefaults lcSharedDefaults] boolForKey:@"LCDebugLANEnabled"]) {
            [self setLANEnabled:YES];
        }
    }

    if (self.shouldShowInAppOverlay) {
        [self observeScenesForOverlay];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self attachOverlayWindowIfNeeded];
        });
    }
}

// MARK: - Crash, Log Tee, NSLog & OSLogStore (100% JIT-less)

- (void)installCrashHooks {
    const char *homeEnv = getenv("HOME");
    NSString *home = homeEnv ? @(homeEnv) : NSHomeDirectory();
    NSString *crashPath = [[home stringByAppendingPathComponent:@"tmp"] stringByAppendingPathComponent:@"LCDebugLastCrash.log"];
    if (crashPath.UTF8String) {
        strlcpy(gLCCrashLogPath, crashPath.UTF8String, sizeof(gLCCrashLogPath));
    }

    if ([NSFileManager.defaultManager fileExistsAtPath:crashPath]) {
        NSString *prevCrash = [NSString stringWithContentsOfFile:crashPath encoding:NSUTF8StringEncoding error:nil];
        if (prevCrash.length > 0) {
            [self appendLogStream:@"crash" level:@"fault" subsystem:@"PreviousCrash" category:@"crash" text:prevCrash];
        }
        [NSFileManager.defaultManager removeItemAtPath:crashPath error:nil];
    }

    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_sigaction = LCDebugSignalHandler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_SIGINFO | SA_RESETHAND;
    int signals[] = { SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE };
    for (size_t i = 0; i < sizeof(signals) / sizeof(signals[0]); i++) {
        sigaction(signals[i], &sa, NULL);
    }
}

typedef struct {
    uint8_t bytes[4];
    size_t len;
} LCPipeUTF8State;

static size_t LCUTF8IncompleteTrailingByteCount(const uint8_t *bytes, size_t len) {
    if (!bytes || len == 0) return 0;
    if ((bytes[len - 1] & 0x80) == 0) return 0; // Ends on ASCII byte

    size_t maxBack = len < 4 ? len : 4;
    for (size_t back = 1; back <= maxBack; back++) {
        uint8_t b = bytes[len - back];
        if ((b & 0xC0) == 0x80) {
            continue; // Continuation byte
        }
        size_t expected = 0;
        if ((b & 0xE0) == 0xC0 && b >= 0xC2) {
            expected = 2;
        } else if ((b & 0xF0) == 0xE0) {
            expected = 3;
        } else if ((b & 0xF8) == 0xF0 && b <= 0xF4) {
            expected = 4;
        } else {
            return 0; // Invalid lead byte; let decoder handle it
        }
        return (back < expected) ? back : 0;
    }
    return 0;
}

- (dispatch_source_t)installPipeTeeForFD:(int)targetFD
                               isStderr:(BOOL)isStderr
                           savedFDOut:(int *)savedFDOut {
    int pfd[2];
    if (pipe(pfd) != 0) return nil;

    int saved = dup(targetFD);
    if (savedFDOut) *savedFDOut = saved;
    dup2(pfd[1], targetFD);
    close(pfd[1]);
    // Force immediate flushing over pipe instead of 4KB libc block buffering
    if (isStderr) {
        setvbuf(stderr, NULL, _IONBF, 0);
    } else {
        setvbuf(stdout, NULL, _IOLBF, 0);
    }
    fcntl(pfd[0], F_SETFL, O_NONBLOCK);
    int readFD = pfd[0];

    // Drain pipes on dedicated serial pipeQueue (NOT serverQueue) so writes never self-deadlock.
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)readFD, 0, self.pipeQueue);
    __weak typeof(self) weakSelf = self;
    __block LCPipeUTF8State utf8State = { {0, 0, 0, 0}, 0 };
    dispatch_source_set_event_handler(source, ^{
        uint8_t buf[4096 + 4];
        for (;;) {
            if (utf8State.len > 0) {
                memcpy(buf, utf8State.bytes, utf8State.len);
            }
            ssize_t n = read(readFD, buf + utf8State.len, 4096);
            if (n > 0) {
                if (saved >= 0) {
                    (void)write(saved, buf + utf8State.len, (size_t)n);
                }
                size_t total = utf8State.len + (size_t)n;
                size_t trailing = LCUTF8IncompleteTrailingByteCount(buf, total);
                size_t decodeLen = total - trailing;
                if (trailing > 0) {
                    memcpy(utf8State.bytes, buf + decodeLen, trailing);
                }
                utf8State.len = trailing;
                if (decodeLen > 0) {
                    NSString *chunk = [[NSString alloc] initWithBytes:buf length:decodeLen encoding:NSUTF8StringEncoding]
                        ?: [[NSString alloc] initWithBytes:buf length:decodeLen encoding:NSISOLatin1StringEncoding];
                    if (chunk.length > 0) {
                        [weakSelf consumePipeChunk:chunk isStderr:isStderr];
                    }
                }
            } else if (n == 0) {
                if (utf8State.len > 0) {
                    NSString *chunk = [[NSString alloc] initWithBytes:utf8State.bytes length:utf8State.len encoding:NSUTF8StringEncoding]
                        ?: [[NSString alloc] initWithBytes:utf8State.bytes length:utf8State.len encoding:NSISOLatin1StringEncoding];
                    utf8State.len = 0;
                    if (chunk.length > 0) {
                        [weakSelf consumePipeChunk:chunk isStderr:isStderr];
                    }
                }
                // EOF: cancel source so dispatch does not busy-spin at 100% CPU
                dispatch_source_cancel(source);
                break;
            } else {
                if (errno == EINTR) continue;
                break;
            }
        }
    });
    dispatch_source_set_cancel_handler(source, ^{
        close(readFD);
    });
    dispatch_resume(source);
    return source;
}

- (void)installLogTee {
    int savedOut = -1;
    self.stdoutSource = [self installPipeTeeForFD:STDOUT_FILENO isStderr:NO savedFDOut:&savedOut];
    self.savedStdoutFD = savedOut;

    int savedErr = -1;
    self.stderrSource = [self installPipeTeeForFD:STDERR_FILENO isStderr:YES savedFDOut:&savedErr];
    self.savedStderrFD = savedErr;
}

- (void)consumePipeChunk:(NSString *)chunk isStderr:(BOOL)isStderr {
    // Runs serially on self.pipeQueue.
    NSMutableString *buffer = isStderr ? self.stderrLineBuffer : self.stdoutLineBuffer;
    [buffer appendString:chunk];
    NSString *stream = isStderr ? @"stderr" : @"stdout";
    NSString *level = isStderr ? @"error" : @"info";
    NSMutableArray<NSString *> *readyLines = [NSMutableArray array];

    for (;;) {
        NSRange nl = [buffer rangeOfString:@"\n"];
        if (nl.location == NSNotFound) break;
        NSString *line = [buffer substringToIndex:nl.location];
        if ([line hasSuffix:@"\r"]) {
            line = [line substringToIndex:line.length - 1];
        }
        [buffer deleteCharactersInRange:NSMakeRange(0, NSMaxRange(nl))];
        if (line.length > 0) {
            if (isStderr && LCMatchesRecentNSLogMessage(line)) {
                continue; // Suppress duplicate stderr echo of already-captured NSLog
            }
            [readyLines addObject:line];
        }
    }
    if (buffer.length > 2048) {
        NSString *line = [buffer copy];
        [buffer setString:@""];
        [readyLines addObject:line];
    }
    if (readyLines.count > 0) {
        dispatch_async(self.serverQueue, ^{
            for (NSString *line in readyLines) {
                [self appendLogEntryOnServerQueueStream:stream level:level subsystem:nil category:nil text:line];
            }
        });
    }
}

- (void)installNSLogHook {
    void (*rebindGlobal)(void *, void *) = (void (*)(void *, void *))dlsym(RTLD_DEFAULT, "LCRebindGlobalSymbol");
    void *origNSLogPtr = dlsym(RTLD_DEFAULT, "NSLog");
    void *origNSLogvPtr = dlsym(RTLD_DEFAULT, "NSLogv");
    if (!rebindGlobal || !origNSLogPtr || !origNSLogvPtr) {
        return;
    }
    g_orig_NSLogv = (void (*)(NSString *, va_list))origNSLogvPtr;
    rebindGlobal(origNSLogPtr, (void *)LCDebugHook_NSLog);
    rebindGlobal(origNSLogvPtr, (void *)LCDebugHook_NSLogv);
}

- (BOOL)shouldRunActiveSampling {
    if (atomic_load(&_appInBackgroundAtomic)) {
        return NO;
    }
    return self.shouldShowInAppOverlay || atomic_load(&_sseClientCountAtomic) > 0;
}

- (void)updateSamplingTimersState {
    BOOL active = [self shouldRunActiveSampling];
    self.osLogPaused = !active;
    self.telemetryPaused = !active;

    dispatch_async(self.serverQueue, ^{
        if (!self.telemetryTimer) return;
        BOOL shouldRun = [self shouldRunActiveSampling];
        if (shouldRun && self->_telemetryTimerSuspended) {
            self->_telemetryTimerSuspended = NO;
            dispatch_resume(self.telemetryTimer);
        } else if (!shouldRun && !self->_telemetryTimerSuspended) {
            self->_telemetryTimerSuspended = YES;
            dispatch_suspend(self.telemetryTimer);
        }
    });

    dispatch_async(self.osLogQueue, ^{
        if (!self.osLogTimer) return;
        BOOL shouldRun = [self shouldRunActiveSampling];
        if (shouldRun && self->_osLogTimerSuspended) {
            self->_osLogTimerSuspended = NO;
            dispatch_resume(self.osLogTimer);
        } else if (!shouldRun && !self->_osLogTimerSuspended) {
            self->_osLogTimerSuspended = YES;
            dispatch_suspend(self.osLogTimer);
        }
    });

    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL shouldRun = [self shouldRunActiveSampling];
        if (shouldRun) {
            if (self.displayLink.paused) {
                self.lastFPSTimestamp = 0;
                self.frameCounter = 0;
                self.displayLink.paused = NO;
            }
        } else {
            self.displayLink.paused = YES;
        }
    });
}

- (void)startOSLogPolling {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(handleAppDidEnterBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:self selector:@selector(handleAppWillEnterForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(handleAppDidBecomeActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:self selector:@selector(handleAppDidFinishLaunching:) name:UIApplicationDidFinishLaunchingNotification object:nil];

    dispatch_async(self.osLogQueue, ^{
        NSError *err = nil;
        OSLogStore *store = [OSLogStore storeWithScope:OSLogStoreCurrentProcessIdentifier error:&err];
        if (!store || err) {
            return;
        }
        self.osLogStore = store;
        self.osLogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.osLogQueue);
        dispatch_source_set_timer(self.osLogTimer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                                  (uint64_t)(0.6 * NSEC_PER_SEC),
                                  (uint64_t)(0.15 * NSEC_PER_SEC));
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(self.osLogTimer, ^{
            if (!weakSelf.osLogPaused) {
                [weakSelf pollOSLogStore];
            }
        });
        BOOL shouldRun = [self shouldRunActiveSampling];
        self.osLogPaused = !shouldRun;
        self->_osLogTimerSuspended = !shouldRun;
        if (shouldRun) {
            dispatch_resume(self.osLogTimer);
        }
    });
}

- (void)handleAppDidEnterBackground:(NSNotification *)note {
    atomic_store(&_appInBackgroundAtomic, YES);
    [self updateSamplingTimersState];
}

- (void)handleAppWillEnterForeground:(NSNotification *)note {
    atomic_store(&_appInBackgroundAtomic, NO);
    [self updateSamplingTimersState];
    dispatch_async(self.serverQueue, ^{
        [self ensureSocketsAliveOnServerQueue];
    });
}

- (void)handleAppDidBecomeActive:(NSNotification *)note {
    atomic_store(&_appInBackgroundAtomic, NO);
    [self updateSamplingTimersState];
    dispatch_async(self.serverQueue, ^{
        [self ensureSocketsAliveOnServerQueue];
    });
}

- (void)handleAppDidFinishLaunching:(NSNotification *)note {
    dispatch_async(self.serverQueue, ^{
        [self ensureSocketsAliveOnServerQueue];
        [self publishSharedSessionInfoWithLANIP:nil];
        [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
    });
}

- (void)pollOSLogStore {
    if (!self.osLogStore) return;
    @autoreleasepool {
        NSDate *cursor = self.lastOSLogDate ?: [NSDate dateWithTimeIntervalSinceNow:-2.0];
        OSLogPosition *pos = [self.osLogStore positionWithDate:cursor];
        NSError *err = nil;
        OSLogEnumerator *enumerator = [self.osLogStore entriesEnumeratorWithOptions:0 position:pos predicate:nil error:&err];
        if (!enumerator || err) return;

        NSDate *newest = cursor;
        NSUInteger emitted = 0;
        id obj = nil;
        while ((obj = [enumerator nextObject]) != nil) {
            if (![obj isKindOfClass:OSLogEntryLog.class]) continue;
            OSLogEntryLog *entry = (OSLogEntryLog *)obj;
            if (!entry.date) continue;

            NSComparisonResult cmp = [entry.date compare:cursor];
            if (cmp == NSOrderedAscending) continue;

            NSString *msg = entry.composedMessage;
            if (msg.length == 0) continue;

            NSString *fingerprint = [NSString stringWithFormat:@"%llu:%llu:%@",
                                     (unsigned long long)entry.threadIdentifier,
                                     (unsigned long long)entry.activityIdentifier,
                                     msg];
            if (cmp == NSOrderedSame && [self.seenAtLastOSLogDate containsObject:fingerprint]) {
                continue;
            }

            if ([entry.date compare:newest] == NSOrderedDescending) {
                newest = entry.date;
                [self.seenAtLastOSLogDate removeAllObjects];
            }
            if ([entry.date isEqualToDate:newest]) {
                [self.seenAtLastOSLogDate addObject:fingerprint];
            }

            NSString *subsystem = entry.subsystem ?: @"";
            if ([subsystem hasPrefix:@"com.kdt.livecontainer.debug"]) continue;
            if (subsystem.length == 0 && LCMatchesRecentNSLogMessage(msg)) continue;

            NSString *level = @"info";
            switch (entry.level) {
                case OSLogEntryLogLevelDebug:  level = @"debug"; break;
                case OSLogEntryLogLevelInfo:   level = @"info"; break;
                case OSLogEntryLogLevelNotice: level = @"notice"; break;
                case OSLogEntryLogLevelError:  level = @"error"; break;
                case OSLogEntryLogLevelFault:  level = @"fault"; break;
                default: level = @"info"; break;
            }
            [self appendLogStream:@"oslog" level:level subsystem:subsystem category:(entry.category ?: @"") text:msg];
            emitted++;
            if (emitted >= 150) break;
        }
        self.lastOSLogDate = newest;
    }
}

// MARK: - Network, WebView & UI Hooks Installation

- (void)installNetworkEngine {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LCDebugNetworkEngine *engine = LCDebugNetworkEngine.shared;
        __weak typeof(self) weakSelf = self;
        engine.onNetworkEventUpdate = ^(NSDictionary<NSString *, id> *entry) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf bumpDataRevision];
            NSDictionary *safeEntry = LCSanitizeJSONValue(entry);
            dispatch_async(strongSelf.serverQueue, ^{
                [strongSelf broadcastSSEEvent:"network" payload:safeEntry];
            });
        };
        engine.onWebViewConsoleLog = ^(NSString *level, NSString *text) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            [strongSelf appendLogStream:@"webview" level:level subsystem:@"WKWebView" category:@"console" text:text];
        };
        [engine installHooks];
    });
}

- (void)installUIAndEventHooks {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        LCDebugSafeSwizzleInstanceMethod(UIView.class,
                                         @selector(layoutSubviews),
                                         @selector(lcDebug_layoutSubviews));
        LCDebugSafeSwizzleInstanceMethod(UIApplication.class,
                                         @selector(sendEvent:),
                                         @selector(lcDebug_sendEvent:));
        LCDebugSafeSwizzleInstanceMethod(UIApplication.class,
                                         @selector(sendAction:to:from:forEvent:),
                                         @selector(lcDebug_sendAction:to:from:forEvent:));
        LCDebugSafeSwizzleInstanceMethod(UIViewController.class,
                                         @selector(viewDidAppear:),
                                         @selector(lcDebug_viewDidAppear:));
        LCDebugSafeSwizzleInstanceMethod(UIViewController.class,
                                         @selector(presentViewController:animated:completion:),
                                         @selector(lcDebug_presentViewController:animated:completion:));
        LCDebugSafeSwizzleInstanceMethod(UITabBarController.class,
                                         @selector(setSelectedIndex:),
                                         @selector(lcDebug_setSelectedIndex:));
        LCDebugSafeSwizzleInstanceMethod(UITabBarController.class,
                                         @selector(setSelectedViewController:),
                                         @selector(lcDebug_setSelectedViewController:));
        LCDebugSafeSwizzleInstanceMethod(UINavigationController.class,
                                         @selector(pushViewController:animated:),
                                         @selector(lcDebug_pushViewController:animated:));
        LCDebugSafeSwizzleInstanceMethod(UINavigationController.class,
                                         @selector(popViewControllerAnimated:),
                                         @selector(lcDebug_popViewControllerAnimated:));
        LCDebugSafeSwizzleInstanceMethod(UIWindow.class,
                                         @selector(makeKeyAndVisible),
                                         @selector(lcDebug_makeKeyAndVisible));
        LCDebugSafeSwizzleInstanceMethod(NSNotificationCenter.class,
                                         @selector(postNotificationName:object:userInfo:),
                                         @selector(lcDebug_postNotificationName:object:userInfo:));
    });
}

// MARK: - Thread-Safe Event Ingestion & Snapshots

- (void)appendLogStream:(NSString *)stream text:(NSString *)text {
    [self appendLogStream:stream level:([stream isEqualToString:@"stderr"] ? @"error" : @"info") subsystem:nil category:nil text:text];
}

- (void)appendLogStream:(NSString *)stream
                  level:(NSString *)level
              subsystem:(NSString *)subsystem
               category:(NSString *)category
                   text:(NSString *)text {
    if (text.length == 0) return;
    dispatch_async(self.serverQueue, ^{
        NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
        for (NSString *line in lines) {
            if (line.length == 0) continue;
            [self appendLogEntryOnServerQueueStream:stream level:level subsystem:subsystem category:category text:line];
        }
    });
}

- (void)appendLogEntryOnServerQueueStream:(NSString *)stream
                                    level:(NSString *)level
                                subsystem:(NSString *)subsystem
                                 category:(NSString *)category
                                     text:(NSString *)text {
    NSString *safeStream = stream ?: @"stdout";
    NSString *safeLevel = level ?: @"info";
    if ([safeStream isEqualToString:@"stderr"] || [safeStream isEqualToString:@"crash"] ||
        [safeLevel isEqualToString:@"error"] || [safeLevel isEqualToString:@"fault"]) {
        atomic_fetch_add(&_errorLogCountAtomic, 1);
    }
    NSDictionary *entry = @{
        @"id": NSUUID.UUID.UUIDString,
        @"timestamp": @(CFAbsoluteTimeGetCurrent()),
        @"stream": safeStream,
        @"level": safeLevel,
        @"subsystem": subsystem ?: @"",
        @"category": category ?: @"",
        @"text": text ?: @""
    };
    os_unfair_lock_lock(&_dataLock);
    [self.logs addObject:entry];
    if (self.logs.count > 2000) {
        [self.logs removeObjectsInRange:NSMakeRange(0, self.logs.count - 2000)];
    }
    os_unfair_lock_unlock(&_dataLock);
    [self bumpDataRevision];
    [self broadcastSSEEvent:"log" payload:entry];
}

- (void)recordUIEventKind:(NSString *)kind
                    title:(NSString *)title
                   detail:(NSString *)detail
                   target:(NSString *)target
           viewController:(NSString *)vcName
                   window:(NSString *)windowName {
    NSDictionary *entry = @{
        @"id": NSUUID.UUID.UUIDString,
        @"timestamp": @(CFAbsoluteTimeGetCurrent()),
        @"kind": kind ?: @"ui",
        @"title": title ?: @"",
        @"detail": detail ?: @"",
        @"target": target ?: @"",
        @"viewController": vcName ?: @"",
        @"window": windowName ?: @""
    };
    dispatch_async(self.serverQueue, ^{
        os_unfair_lock_lock(&self->_dataLock);
        [self.uiEvents insertObject:entry atIndex:0];
        if (self.uiEvents.count > 500) {
            [self.uiEvents removeLastObject];
        }
        os_unfair_lock_unlock(&self->_dataLock);
        [self bumpDataRevision];
        [self broadcastSSEEvent:"uievent" payload:entry];
    });
}

- (NSArray<NSDictionary *> *)logsSnapshot {
    os_unfair_lock_lock(&_dataLock);
    NSArray *copy = [self.logs copy];
    os_unfair_lock_unlock(&_dataLock);
    return copy;
}

- (NSArray<NSDictionary *> *)networkSnapshot {
    return [LCDebugNetworkEngine.shared transactionsSnapshot];
}

- (NSArray<NSDictionary *> *)uiEventsSnapshot {
    os_unfair_lock_lock(&_dataLock);
    NSArray *copy = [self.uiEvents copy];
    os_unfair_lock_unlock(&_dataLock);
    return copy;
}

- (void)clearLogs {
    os_unfair_lock_lock(&_dataLock);
    [self.logs removeAllObjects];
    os_unfair_lock_unlock(&_dataLock);
    atomic_store(&_errorLogCountAtomic, 0);
    [self bumpDataRevision];
}

- (void)clearNetwork {
    [LCDebugNetworkEngine.shared clearTransactions];
    [self bumpDataRevision];
}

- (void)clearUIEvents {
    os_unfair_lock_lock(&_dataLock);
    [self.uiEvents removeAllObjects];
    os_unfair_lock_unlock(&_dataLock);
    [self bumpDataRevision];
}

// MARK: - Telemetry & FPS

- (void)startTelemetry {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(onDisplayLinkTick:)];
        self.displayLink.paused = ![self shouldRunActiveSampling];
        [self.displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    });

    dispatch_async(self.serverQueue, ^{
        self.telemetryTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.serverQueue);
        dispatch_source_set_timer(self.telemetryTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 4);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(self.telemetryTimer, ^{
            [weakSelf sampleProcessMetrics];
        });
        BOOL shouldRun = [self shouldRunActiveSampling];
        self.telemetryPaused = !shouldRun;
        self->_telemetryTimerSuspended = !shouldRun;
        if (shouldRun) {
            dispatch_resume(self.telemetryTimer);
        }
    });
}

- (void)onDisplayLinkTick:(CADisplayLink *)link {
    if (self.lastFPSTimestamp == 0) {
        self.lastFPSTimestamp = link.timestamp;
        return;
    }
    self.frameCounter += 1;
    CFTimeInterval delta = link.timestamp - self.lastFPSTimestamp;
    if (delta >= 1.0) {
        self.currentFPS = (NSInteger)llround((double)self.frameCounter / delta);
        self.frameCounter = 0;
        self.lastFPSTimestamp = link.timestamp;
        if (self.overlayWindow.statusLabel) {
            NSUInteger errs = self.errorLogCount;
            if (errs > 0) {
                self.overlayWindow.statusLabel.text = [NSString stringWithFormat:@"DBG %ld FPS · %.0fM · %lu!", (long)self.currentFPS, self.lastMemoryMB, (unsigned long)errs];
            } else {
                self.overlayWindow.statusLabel.text = [NSString stringWithFormat:@"DBG %ld FPS · %.0fM", (long)self.currentFPS, self.lastMemoryMB];
            }
        }
    }
}

- (void)sampleProcessMetrics {
    if (self.telemetryPaused) {
        return;
    }
    task_vm_info_data_t vmInfo;
    mach_msg_type_number_t vmCount = TASK_VM_INFO_COUNT;
    double memMB = 0.0;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vmInfo, &vmCount) == KERN_SUCCESS) {
        memMB = (double)vmInfo.phys_footprint / (1024.0 * 1024.0);
    } else {
        mach_task_basic_info_data_t basicInfo;
        mach_msg_type_number_t basicCount = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&basicInfo, &basicCount) == KERN_SUCCESS) {
            memMB = (double)basicInfo.resident_size / (1024.0 * 1024.0);
        }
    }

    thread_array_t threadList = NULL;
    mach_msg_type_number_t threadCount = 0;
    double cpuTotal = 0.0;
    if (task_threads(mach_task_self(), &threadList, &threadCount) == KERN_SUCCESS && threadList) {
        for (mach_msg_type_number_t i = 0; i < threadCount; i++) {
            thread_info_data_t thInfo;
            mach_msg_type_number_t thInfoCount = THREAD_INFO_MAX;
            if (thread_info(threadList[i], THREAD_BASIC_INFO, (thread_info_t)thInfo, &thInfoCount) == KERN_SUCCESS) {
                thread_basic_info_t basic = (thread_basic_info_t)thInfo;
                if (!(basic->flags & TH_FLAGS_IDLE)) {
                    cpuTotal += ((double)basic->cpu_usage / (double)TH_USAGE_SCALE) * 100.0;
                }
            }
            mach_port_deallocate(mach_task_self(), threadList[i]);
        }
        vm_deallocate(mach_task_self(), (vm_address_t)threadList, threadCount * sizeof(thread_t));
    }

    uint32_t csFlags = 0;
    BOOL jit = (csops(getpid(), CS_OPS_STATUS, &csFlags, sizeof(csFlags)) == 0) && ((csFlags & CS_DEBUGGED) != 0);

    self.lastCPUPercent = cpuTotal;
    self.lastMemoryMB = memMB;
    self.lastThreadCount = threadCount;
    self.lastJITState = jit;

    // Only re-write session file if LAN IP actually changed (avoid 1Hz disk & cfprefsd churn)
    if (self.lanEnabled) {
        NSString *currentIP = LCBestLANIPv4Address() ?: @"";
        if (![currentIP isEqualToString:(self.lastPublishedLANIP ?: @"")]) {
            [self publishSharedSessionInfoWithLANIP:currentIP];
        }
    }
    [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
}

- (NSDictionary *)currentStatusDictionary {
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier ?: @"Unknown";
    BOOL lan = self.lanEnabled;
    NSString *lanIP = lan ? (self.lastPublishedLANIP.length > 0 ? self.lastPublishedLANIP : (LCBestLANIPv4Address() ?: @"")) : @"";

    os_unfair_lock_lock(&_dataLock);
    NSDictionary *selView = self.selectedViewInfo;
    os_unfair_lock_unlock(&_dataLock);

    NSDictionary *netStats = [LCDebugNetworkEngine.shared statsSnapshot];
    NSMutableDictionary *status = [@{
        @"pid": @(getpid()),
        @"bundleId": bundleId,
        @"localPort": @(self.localPort),
        @"lanPort": @(self.lanPort),
        @"lanEnabled": @(lan),
        @"lanIP": lanIP,
        @"authToken": self.authToken ?: @"",
        @"cpuPercent": @(self.lastCPUPercent),
        @"memoryMB": @(self.lastMemoryMB),
        @"fps": @(self.currentFPS),
        @"threadCount": @(self.lastThreadCount),
        @"isJIT": @(self.lastJITState),
        @"xrayEnabled": @(self.xrayEnabled),
        @"tapInspectEnabled": @(self.tapInspectEnabled),
        @"notificationMonitorEnabled": @(self.notificationMonitorEnabled),
        @"selectedView": selView ?: NSNull.null,
        @"profileTelemetry": LCProfileGetTelemetrySnapshot() ?: @{}
    } mutableCopy];
    [status addEntriesFromDictionary:netStats];
    return status;
}

- (void)pruneDeadSessionFiles {
    if (![NSUserDefaults respondsToSelector:@selector(lcAppGroupPath)]) return;
    NSString *groupPath = [NSUserDefaults lcAppGroupPath];
    if (groupPath.length == 0) return;
    NSString *dir = [groupPath stringByAppendingPathComponent:@"Library/Caches/LCDebugSessions"];
    NSArray<NSString *> *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *name in files) {
        if (![name hasPrefix:@"pid-"] || ![name hasSuffix:@".json"]) continue;
        NSString *numPart = [[name substringFromIndex:4] stringByDeletingPathExtension];
        pid_t filePID = (pid_t)numPart.intValue;
        if (filePID > 0 && filePID != getpid() && kill(filePID, 0) != 0 && errno == ESRCH) {
            [NSFileManager.defaultManager removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
        }
    }
}

- (void)publishSharedSessionInfoWithLANIP:(NSString *)resolvedLANIP {
    uint16_t port = self.localPort;
    if (port == 0) return;
    NSString *lanIP = self.lanEnabled ? (resolvedLANIP ?: LCBestLANIPv4Address() ?: @"") : @"";
    self.lastPublishedLANIP = lanIP;
    NSDictionary *session = @{
        @"pid": @(getpid()),
        @"bundleId": NSBundle.mainBundle.bundleIdentifier ?: @"Unknown",
        @"localPort": @(port),
        @"lanPort": @(self.lanPort),
        @"lanEnabled": @(self.lanEnabled),
        @"lanIP": lanIP,
        @"authToken": self.authToken ?: @"",
        @"updatedAt": @(CFAbsoluteTimeGetCurrent())
    };

    if ([NSUserDefaults respondsToSelector:@selector(lcAppGroupPath)]) {
        NSString *groupPath = [NSUserDefaults lcAppGroupPath];
        if (groupPath.length > 0) {
            NSString *dir = [groupPath stringByAppendingPathComponent:@"Library/Caches/LCDebugSessions"];
            [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *filePath = [dir stringByAppendingPathComponent:[NSString stringWithFormat:@"pid-%d.json", getpid()]];
            NSData *json = LCJSONDataFromObject(session);
            [json writeToFile:filePath atomically:YES];
        }
    }

    if ([NSUserDefaults respondsToSelector:@selector(lcSharedDefaults)]) {
        [[NSUserDefaults lcSharedDefaults] setObject:session forKey:@"LCDebugActiveSession"];
    }
}

// MARK: - HTTP + Non-Blocking SSE Socket Server

- (int)bindListeningSocketWithAddress:(in_addr_t)addr outPort:(uint16_t *)outPort {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));

    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_len = sizeof(sin);
    sin.sin_family = AF_INET;
    sin.sin_addr.s_addr = htonl(addr);
    sin.sin_port = htons(0);

    if (bind(fd, (const struct sockaddr *)&sin, sizeof(sin)) != 0 || listen(fd, 16) != 0) {
        close(fd);
        return -1;
    }

    socklen_t slen = sizeof(sin);
    if (getsockname(fd, (struct sockaddr *)&sin, &slen) == 0 && outPort) {
        *outPort = ntohs(sin.sin_port);
    }
    fcntl(fd, F_SETFL, O_NONBLOCK);
    return fd;
}

- (int)bindListeningSocketWithRetriesForAddress:(in_addr_t)addr outPort:(uint16_t *)outPort {
    for (int attempt = 0; attempt < 3; attempt++) {
        int fd = [self bindListeningSocketWithAddress:addr outPort:outPort];
        if (fd >= 0) {
            return fd;
        }
        if (attempt < 2) {
            usleep(50000);
        }
    }
    return -1;
}

- (BOOL)isListeningSocketHealthy:(int)fd {
    if (fd < 0) return NO;
    int sockErr = 0;
    socklen_t errLen = sizeof(sockErr);
    if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &sockErr, &errLen) != 0 || sockErr != 0) {
        return NO;
    }
    int accepting = 0;
    socklen_t accLen = sizeof(accepting);
    if (getsockopt(fd, SOL_SOCKET, SO_ACCEPTCONN, &accepting, &accLen) != 0 || accepting == 0) {
        return NO;
    }
    struct pollfd pfd = { .fd = fd, .events = POLLIN, .revents = 0 };
    if (poll(&pfd, 1, 0) < 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) {
        return NO;
    }
    return YES;
}

- (void)ensureSocketsAliveOnServerQueue {
    // Runs on self.serverQueue
    BOOL needsRepublish = NO;

    if (![self isListeningSocketHealthy:self.localListenFD]) {
        if (self.localAcceptSource) {
            dispatch_source_cancel(self.localAcceptSource);
            self.localAcceptSource = nil;
        } else if (self.localListenFD >= 0) {
            close(self.localListenFD);
        }
        self.localListenFD = -1;
        uint16_t port = 0;
        int fd = [self bindListeningSocketWithRetriesForAddress:INADDR_LOOPBACK outPort:&port];
        if (fd >= 0) {
            self.localListenFD = fd;
            self.localPort = port;
            LCDebugNetworkSetExcludedLocalPorts(port, self.lanPort);
            self.localAcceptSource = [self makeAcceptSourceForSocket:fd boundPort:port];
            needsRepublish = YES;
        }
    }

    if (self.lanEnabled && ![self isListeningSocketHealthy:self.lanListenFD]) {
        [self stopBonjourService];
        if (self.lanAcceptSource) {
            dispatch_source_cancel(self.lanAcceptSource);
            self.lanAcceptSource = nil;
        } else if (self.lanListenFD >= 0) {
            close(self.lanListenFD);
        }
        self.lanListenFD = -1;
        uint16_t port = 0;
        int fd = [self bindListeningSocketWithRetriesForAddress:INADDR_ANY outPort:&port];
        if (fd >= 0) {
            self.lanListenFD = fd;
            self.lanPort = port;
            LCDebugNetworkSetExcludedLocalPorts(self.localPort, port);
            self.lanAcceptSource = [self makeAcceptSourceForSocket:fd boundPort:port];
            [self startBonjourServiceWithPort:port];
            needsRepublish = YES;
        }
    }

    if (needsRepublish) {
        [self publishSharedSessionInfoWithLANIP:nil];
    }
}

- (void)startLocalServer {
    dispatch_async(self.serverQueue, ^{
        uint16_t port = 0;
        int fd = [self bindListeningSocketWithRetriesForAddress:INADDR_LOOPBACK outPort:&port];
        if (fd < 0) return;
        self.localListenFD = fd;
        self.localPort = port;
        LCDebugNetworkSetExcludedLocalPorts(port, self.lanPort);
        self.localAcceptSource = [self makeAcceptSourceForSocket:fd boundPort:port];
        [self publishSharedSessionInfoWithLANIP:nil];
    });
}

- (void)setLANEnabled:(BOOL)enabled {
    dispatch_async(self.serverQueue, ^{
        if (atomic_load(&self->_lanEnabledAtomic) == enabled) return;
        atomic_store(&self->_lanEnabledAtomic, enabled);
        if (enabled) {
            uint16_t port = 0;
            int fd = [self bindListeningSocketWithRetriesForAddress:INADDR_ANY outPort:&port];
            if (fd >= 0) {
                self.lanListenFD = fd;
                self.lanPort = port;
                LCDebugNetworkSetExcludedLocalPorts(self.localPort, port);
                self.lanAcceptSource = [self makeAcceptSourceForSocket:fd boundPort:port];
                [self startBonjourServiceWithPort:port];
            } else {
                atomic_store(&self->_lanEnabledAtomic, NO);
            }
        } else {
            [self stopBonjourService];
            if (self.lanAcceptSource) {
                dispatch_source_cancel(self.lanAcceptSource);
                self.lanAcceptSource = nil;
            }
            self.lanListenFD = -1;
            self.lanPort = 0;
            LCDebugNetworkSetExcludedLocalPorts(self.localPort, 0);
        }
        [self bumpDataRevision];
        [self publishSharedSessionInfoWithLANIP:nil];
        [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
    });
}

- (void)startBonjourServiceWithPort:(uint16_t)port {
    [self stopBonjourService];
    NSString *name = [NSString stringWithFormat:@"LiveContainer Debug (%@)", NSBundle.mainBundle.bundleIdentifier ?: @"App"];
    DNSServiceRef ref = NULL;
    DNSServiceErrorType err = DNSServiceRegister(&ref, 0, 0, name.UTF8String, "_http._tcp", "local.", NULL, htons(port), 0, NULL, NULL, NULL);
    if (err == kDNSServiceErr_NoError && ref) {
        self.bonjourRef = ref;
        int sockFD = DNSServiceRefSockFD(ref);
        if (sockFD >= 0) {
            self.bonjourSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)sockFD, 0, self.serverQueue);
            __weak typeof(self) weakSelf = self;
            dispatch_source_set_event_handler(self.bonjourSource, ^{
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf || !strongSelf.bonjourRef) return;
                if (DNSServiceProcessResult(strongSelf.bonjourRef) != kDNSServiceErr_NoError) {
                    // Prevent 100% CPU spin if mDNSResponder disconnects on suspend
                    [strongSelf stopBonjourService];
                }
            });
            dispatch_source_set_cancel_handler(self.bonjourSource, ^{
                if (ref) DNSServiceRefDeallocate(ref);
            });
            dispatch_resume(self.bonjourSource);
        }
    }
}

- (void)stopBonjourService {
    if (self.bonjourSource) {
        dispatch_source_cancel(self.bonjourSource);
        self.bonjourSource = nil;
        self.bonjourRef = NULL;
    } else if (self.bonjourRef) {
        DNSServiceRefDeallocate(self.bonjourRef);
        self.bonjourRef = NULL;
    }
}

- (BOOL)isAllowedOrigin:(NSString *)origin forBoundPort:(uint16_t)boundPort {
    if (origin.length == 0 || boundPort == 0) return NO;
    NSString *norm = [[origin stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] lowercaseString];
    NSString *loopbackIP = [NSString stringWithFormat:@"http://127.0.0.1:%u", (unsigned)boundPort];
    NSString *localhost = [NSString stringWithFormat:@"http://localhost:%u", (unsigned)boundPort];
    if ([norm isEqualToString:loopbackIP] || [norm isEqualToString:localhost]) {
        return YES;
    }
    if (self.lanPort > 0 && boundPort == self.lanPort) {
        NSString *cachedLAN = self.lastPublishedLANIP;
        if (cachedLAN.length > 0) {
            NSString *lanOrigin = [NSString stringWithFormat:@"http://%@:%u", cachedLAN.lowercaseString, (unsigned)boundPort];
            if ([norm isEqualToString:lanOrigin]) {
                return YES;
            }
        }
        NSString *liveLAN = LCBestLANIPv4Address();
        if (liveLAN.length > 0) {
            NSString *liveOrigin = [NSString stringWithFormat:@"http://%@:%u", liveLAN.lowercaseString, (unsigned)boundPort];
            if ([norm isEqualToString:liveOrigin]) {
                return YES;
            }
        }
    }
    return NO;
}

- (dispatch_source_t)makeAcceptSourceForSocket:(int)listenFD boundPort:(uint16_t)boundPort {
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)listenFD, 0, self.serverQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(src, ^{
        int abortedRetries = 0;
        for (;;) {
            struct sockaddr_in clientAddr;
            socklen_t len = sizeof(clientAddr);
            int clientFD = accept(listenFD, (struct sockaddr *)&clientAddr, &len);
            if (clientFD < 0) {
                int err = errno;
                if (err == EINTR) {
                    continue;
                }
                if (err == ECONNABORTED && abortedRetries < 8) {
                    abortedRetries++;
                    continue;
                }
                if (err == EAGAIN || err == EWOULDBLOCK) {
                    break;
                }
                // Fatal accept() error (or persistent ECONNABORTED on defunct socket after backgrounding): recover cleanly
                __strong typeof(weakSelf) strongSelf = weakSelf;
                dispatch_source_cancel(src);
                if (strongSelf) {
                    if (strongSelf.localListenFD == listenFD) {
                        strongSelf.localAcceptSource = nil;
                        strongSelf.localListenFD = -1;
                    } else if (strongSelf.lanListenFD == listenFD) {
                        strongSelf.lanAcceptSource = nil;
                        strongSelf.lanListenFD = -1;
                    }
                    [strongSelf ensureSocketsAliveOnServerQueue];
                }
                break;
            }
            abortedRetries = 0;
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                close(clientFD);
                break;
            }
            int yes = 1;
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
            BOOL isLoopback = (clientAddr.sin_family == AF_INET && ntohl(clientAddr.sin_addr.s_addr) == INADDR_LOOPBACK);
            [strongSelf handleClientSocket:clientFD isLoopback:isLoopback boundPort:boundPort];
        }
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(listenFD);
    });
    dispatch_resume(src);
    return src;
}

- (void)handleClientSocket:(int)clientFD isLoopback:(BOOL)isLoopback boundPort:(uint16_t)boundPort {
    (void)isLoopback;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        struct timeval rcvTV = { .tv_sec = 2, .tv_usec = 0 };
        struct timeval sndTV = { .tv_sec = 5, .tv_usec = 0 };
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rcvTV, sizeof(rcvTV));
        setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sndTV, sizeof(sndTV));

        NSMutableData *raw = [NSMutableData data];
        char buf[4096];
        NSRange headerEnd = NSMakeRange(NSNotFound, 0);
        NSData *crlf = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
        for (int tries = 0; tries < 16; tries++) {
            ssize_t n = recv(clientFD, buf, sizeof(buf), 0);
            if (n <= 0) break;
            [raw appendBytes:buf length:(NSUInteger)n];
            headerEnd = [raw rangeOfData:crlf options:0 range:NSMakeRange(0, raw.length)];
            if (headerEnd.location != NSNotFound || raw.length > 65536) break;
        }
        if (raw.length == 0 || headerEnd.location == NSNotFound) {
            close(clientFD);
            return;
        }

        NSString *headerStr = [[NSString alloc] initWithData:[raw subdataWithRange:NSMakeRange(0, headerEnd.location)] encoding:NSUTF8StringEncoding];
        NSArray<NSString *> *lines = [headerStr componentsSeparatedByString:@"\r\n"];
        NSArray<NSString *> *reqParts = [lines.firstObject componentsSeparatedByString:@" "];
        if (reqParts.count < 2) {
            close(clientFD);
            return;
        }
        NSString *method = reqParts[0];
        NSString *fullPath = reqParts[1];

        NSInteger contentLength = 0;
        NSString *bearerToken = nil;
        NSString *originHeader = nil;
        for (NSString *line in lines) {
            NSString *lower = line.lowercaseString;
            if ([lower hasPrefix:@"content-length:"]) {
                contentLength = [[line substringFromIndex:15] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet].integerValue;
            } else if ([lower hasPrefix:@"authorization:"]) {
                NSString *val = [[line substringFromIndex:14] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                if ([val.lowercaseString hasPrefix:@"bearer "]) {
                    bearerToken = [[val substringFromIndex:7] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                }
            } else if ([lower hasPrefix:@"origin:"]) {
                originHeader = [[line substringFromIndex:7] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            }
        }
        if (contentLength < 0 || contentLength > (1024 * 1024)) {
            close(clientFD);
            return;
        }
        NSUInteger bodyStart = NSMaxRange(headerEnd);
        while (contentLength > 0 && (NSInteger)(raw.length - bodyStart) < contentLength) {
            ssize_t n = recv(clientFD, buf, sizeof(buf), 0);
            if (n <= 0) break;
            [raw appendBytes:buf length:(NSUInteger)n];
        }
        NSUInteger availableBodyLen = (raw.length > bodyStart) ? (raw.length - bodyStart) : 0;
        NSUInteger slicedBodyLen = (contentLength > 0) ? MIN((NSUInteger)contentLength, availableBodyLen) : availableBodyLen;
        NSData *bodyData = (slicedBodyLen > 0) ? [raw subdataWithRange:NSMakeRange(bodyStart, slicedBodyLen)] : [NSData data];

        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            close(clientFD);
            return;
        }

        NSString *queryToken = nil;
        NSURLComponents *comp = [NSURLComponents componentsWithString:fullPath];
        NSString *reqPath = comp.path ?: fullPath;
        if ([reqPath isEqualToString:@"/api/drive"] ||
            [reqPath hasPrefix:@"/api/heap/"] ||
            [reqPath hasPrefix:@"/api/script"]) {
            struct timeval longSndTV = { .tv_sec = 35, .tv_usec = 0 };
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &longSndTV, sizeof(longSndTV));
        }
        for (NSURLQueryItem *q in comp.queryItems) {
            if ([q.name isEqualToString:@"token"]) {
                queryToken = q.value;
                break;
            }
        }

        // Mac Web Console HTML at `/` stays accessible on loopback/LAN; ALL `/api/*` endpoints
        // (including loopback 127.0.0.1, SSE `/api/stream`, GET & POST) require the session token.
        BOOL isRootConsolePage = ([method isEqualToString:@"GET"] && [reqPath isEqualToString:@"/"]);
        if (!isRootConsolePage) {
            BOOL ok = LCDebugConstantTimeEquals(bearerToken, strongSelf.authToken) ||
                      LCDebugConstantTimeEquals(queryToken, strongSelf.authToken);
            if (!ok) {
                [strongSelf writeResponseFD:clientFD
                                     status:401
                                contentType:"application/json"
                             setCookieToken:nil
                                       data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Unauthorized: provide Authorization: Bearer <token> or ?token=<token>" })];
                return;
            }
        }

        // Enforce strict same-origin validation on POST/DELETE mutation endpoints whenever Origin is present.
        if (([method isEqualToString:@"POST"] || [method isEqualToString:@"DELETE"]) && originHeader.length > 0) {
            BOOL isMutationEndpoint = [reqPath isEqualToString:@"/api/action"] ||
                                      [reqPath isEqualToString:@"/api/network/replay"] ||
                                      [reqPath isEqualToString:@"/api/drive"] ||
                                      [reqPath isEqualToString:@"/api/network/settings"] ||
                                      [reqPath hasPrefix:@"/api/"];
            if (isMutationEndpoint && ![strongSelf isAllowedOrigin:originHeader forBoundPort:boundPort]) {
                [strongSelf writeResponseFD:clientFD
                                     status:403
                                contentType:"application/json"
                             setCookieToken:nil
                                       data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Forbidden: invalid Origin header" })];
                return;
            }
        }

        [strongSelf routeMethod:method target:fullPath body:bodyData clientFD:clientFD setCookieToken:nil];
    });
}

- (void)writeResponseFD:(int)fd status:(int)status contentType:(const char *)ctype data:(NSData *)body {
    [self writeResponseFD:fd status:status contentType:ctype setCookieToken:nil extraHeaders:nil data:body];
}

- (void)writeResponseFD:(int)fd status:(int)status contentType:(const char *)ctype setCookieToken:(NSString *)cookieToken data:(NSData *)body {
    [self writeResponseFD:fd status:status contentType:ctype setCookieToken:cookieToken extraHeaders:nil data:body];
}

- (void)writeResponseFD:(int)fd status:(int)status contentType:(const char *)ctype setCookieToken:(NSString *)cookieToken extraHeaders:(NSString *)extraHeaders data:(NSData *)body {
    NSString *statusText = @"Bad Request";
    switch (status) {
        case 200: statusText = @"OK"; break;
        case 400: statusText = @"Bad Request"; break;
        case 401: statusText = @"Unauthorized"; break;
        case 403: statusText = @"Forbidden"; break;
        case 404: statusText = @"Not Found"; break;
        case 405: statusText = @"Method Not Allowed"; break;
        case 500: statusText = @"Internal Server Error"; break;
        case 503: statusText = @"Service Unavailable"; break;
        case 504: statusText = @"Gateway Timeout"; break;
        default: break;
    }
    NSString *cookieHeader = cookieToken.length > 0
        ? [NSString stringWithFormat:@"Set-Cookie: lc_dbg_token=%@; Path=/; HttpOnly; SameSite=Strict\r\n", cookieToken]
        : @"";
    NSString *hdr = [NSString stringWithFormat:
        @"HTTP/1.1 %d %@\r\n"
        "Content-Type: %s\r\n"
        "Content-Length: %lu\r\n"
        "%@%@"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n",
        status, statusText, ctype, (unsigned long)body.length, cookieHeader, extraHeaders ?: @""];
    NSData *hdrData = [hdr dataUsingEncoding:NSUTF8StringEncoding];
    if (hdrData.length > 0) {
        LCSendAllBlocking(fd, hdrData.bytes, hdrData.length);
    }
    if (body.length > 0) {
        LCSendAllBlocking(fd, body.bytes, body.length);
    }
    close(fd);
}

- (void)broadcastSSEEvent:(const char *)eventType payload:(id)payload {
    // Runs on self.serverQueue — non-blocking writes; partial writes close cleanly so framing never corrupts!
    if (self.sseClientFDs.count == 0) return;
    NSString *json = LCJSONStringFromObject(payload);
    NSString *frame = [NSString stringWithFormat:@"event: %s\ndata: %@\n\n", eventType, json];
    NSData *data = [frame dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableIndexSet *deadIndices = [NSMutableIndexSet indexSet];
    for (NSUInteger i = 0; i < self.sseClientFDs.count; i++) {
        int fd = self.sseClientFDs[i].intValue;
        ssize_t n = send(fd, data.bytes, data.length, MSG_DONTWAIT);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                continue; // Buffer momentarily full — drop whole frame cleanly
            }
            [deadIndices addIndex:i];
            close(fd);
        } else if (n == 0 || (size_t)n < data.length) {
            // Partial frame write would corrupt JSON framing -> disconnect client so it reconnects cleanly
            [deadIndices addIndex:i];
            close(fd);
        }
    }
    if (deadIndices.count > 0) {
        [self.sseClientFDs removeObjectsAtIndexes:deadIndices];
        atomic_store(&_sseClientCountAtomic, self.sseClientFDs.count);
        if (self.sseClientFDs.count == 0) {
            [self updateSamplingTimersState];
        }
    }
}

- (void)routeMethod:(NSString *)method target:(NSString *)target body:(NSData *)body clientFD:(int)clientFD setCookieToken:(NSString *)cookieToken {
    NSURLComponents *comp = [NSURLComponents componentsWithString:target];
    NSString *path = comp.path ?: target;

    if ([method isEqualToString:@"OPTIONS"]) {
        [self writeResponseFD:clientFD status:200 contentType:"text/plain" setCookieToken:cookieToken data:[NSData data]];
        return;
    }

    if ([path isEqualToString:@"/api/stream"]) {
        const char *sseHeader =
            "HTTP/1.1 200 OK\r\n"
            "Content-Type: text/event-stream\r\n"
            "Cache-Control: no-cache\r\n"
            "Connection: keep-alive\r\n\r\n";
        size_t hdrLen = strlen(sseHeader);
        if (send(clientFD, sseHeader, hdrLen, 0) != (ssize_t)hdrLen) {
            close(clientFD);
            return;
        }
        fcntl(clientFD, F_SETFL, O_NONBLOCK);
        dispatch_async(self.serverQueue, ^{
            NSDictionary *status = [self currentStatusDictionary];
            NSString *initFrame = [NSString stringWithFormat:@"event: telemetry\ndata: %@\n\n", LCJSONStringFromObject(status)];
            NSData *initData = [initFrame dataUsingEncoding:NSUTF8StringEncoding];
            ssize_t sent = send(clientFD, initData.bytes, initData.length, MSG_DONTWAIT);
            if (sent == (ssize_t)initData.length || (sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))) {
                static const NSUInteger kLCMaxSSEClients = 16;
                while (self.sseClientFDs.count >= kLCMaxSSEClients) {
                    NSNumber *oldest = self.sseClientFDs.firstObject;
                    [self.sseClientFDs removeObjectAtIndex:0];
                    if (oldest) {
                        close(oldest.intValue);
                    }
                }
                [self.sseClientFDs addObject:@(clientFD)];
                atomic_store(&self->_sseClientCountAtomic, self.sseClientFDs.count);
                [self updateSamplingTimersState];
            } else {
                close(clientFD);
            }
        });
        return;
    }

    if ([path isEqualToString:@"/"]) {
        NSData *html = [LCDebugWebConsoleHTML() dataUsingEncoding:NSUTF8StringEncoding];
        [self writeResponseFD:clientFD status:200 contentType:"text/html; charset=utf-8" setCookieToken:cookieToken data:html];
        return;
    }

    if ([path isEqualToString:@"/api/status"]) {
        NSDictionary *status = [self currentStatusDictionary];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(status)];
        return;
    }

    if ([path isEqualToString:@"/api/logs"]) {
        if (self.osLogPaused) {
            dispatch_sync(self.osLogQueue, ^{
                [self pollOSLogStore];
            });
            dispatch_sync(self.serverQueue, ^{});
        }
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject([self logsSnapshot])];
        return;
    }

    if ([path isEqualToString:@"/api/network"]) {
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject([self networkSnapshot])];
        return;
    }

    if ([path isEqualToString:@"/api/network/body"]) {
        NSString *txId = nil;
        NSString *part = @"response";
        BOOL redact = LCDebugNetworkEngine.shared.redactSensitive;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"id"]) txId = qi.value;
            if ([qi.name isEqualToString:@"part"] && qi.value.length > 0) part = qi.value;
            if ([qi.name isEqualToString:@"redact"] && qi.value.length > 0) redact = [qi.value boolValue];
        }
        NSDictionary *payload = [LCDebugNetworkEngine.shared bodyPayloadForTransactionId:(txId ?: @"") part:part redact:redact];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(payload)];
        return;
    }

    if ([path isEqualToString:@"/api/network/har"]) {
        BOOL redact = LCDebugNetworkEngine.shared.redactSensitive;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"redact"] && qi.value.length > 0) redact = [qi.value boolValue];
        }
        NSData *har = [LCDebugNetworkEngine.shared buildHARDataWithRedact:redact];
        [self writeResponseFD:clientFD
                       status:200
                  contentType:"application/json"
               setCookieToken:nil
                 extraHeaders:@"Content-Disposition: attachment; filename=\"livecontainer-network.har\"\r\n"
                         data:har];
        return;
    }

    if ([path isEqualToString:@"/api/network/settings"]) {
        if ([method isEqualToString:@"POST"]) {
            NSDictionary *json = body.length > 0 ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
            if (![json isKindOfClass:NSDictionary.class]) {
                [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Expected JSON object" })];
                return;
            }
            [LCDebugNetworkEngine.shared updateSettings:json[@"settings"] ?: json];
            [self bumpDataRevision];
            dispatch_async(self.serverQueue, ^{
                [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
            });
        }
        NSDictionary *settings = [LCDebugNetworkEngine.shared settingsDictionary];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(settings)];
        return;
    }

    if ([path isEqualToString:@"/api/network/replay"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = body.length > 0 ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class]) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Expected JSON object" })];
            return;
        }
        __weak typeof(self) weakSelf = self;
        [LCDebugNetworkEngine.shared replayRequestWithPayload:json completion:^(NSDictionary<NSString *, id> *result) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                close(clientFD);
                return;
            }
            [strongSelf writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(result ?: @{})];
        }];
        return;
    }

    if ([path isEqualToString:@"/api/events"]) {
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject([self uiEventsSnapshot])];
        return;
    }

    if ([path isEqualToString:@"/api/hierarchy"]) {
        BOOL rich = NO;
        NSInteger maxDepth = 18;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"rich"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                rich = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            } else if ([qi.name isEqualToString:@"maxDepth"] && qi.value.length > 0) {
                NSInteger parsed = qi.value.integerValue;
                if (parsed > 0) maxDepth = MAX(1, MIN(32, parsed));
            }
        }
        NSDictionary *tree = rich
            ? [LCDebugRuntimeInspector captureRichViewHierarchyWithMaxDepth:maxDepth]
            : [self captureViewHierarchy];
        int code = (tree[@"ok"] != nil && ![tree[@"ok"] boolValue]) ? 504 : 200;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(tree ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/object/inspect"] && [method isEqualToString:@"GET"]) {
        NSString *targetKey = nil;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"handle"] || [qi.name isEqualToString:@"addr"] || [qi.name isEqualToString:@"address"]) {
                if (qi.value.length > 0) {
                    targetKey = qi.value;
                    break;
                }
            }
        }
        if (targetKey.length == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Missing required 'handle' or 'addr' query parameter" })];
            return;
        }
        NSDictionary *res = [[LCDebugObjectRegistry shared] inspectObjectForHandleOrAddress:targetKey];
        int code = (res[@"ok"] != nil && ![res[@"ok"] boolValue]) ? 404 : 200;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/object/kvc"] && [method isEqualToString:@"GET"]) {
        NSString *targetKey = nil;
        NSString *keyPath = nil;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if (([qi.name isEqualToString:@"handle"] || [qi.name isEqualToString:@"addr"] || [qi.name isEqualToString:@"address"]) && qi.value.length > 0) {
                targetKey = qi.value;
            } else if (([qi.name isEqualToString:@"path"] || [qi.name isEqualToString:@"keyPath"]) && qi.value.length > 0) {
                keyPath = qi.value;
            }
        }
        if (targetKey.length == 0 || keyPath.length == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Missing required 'handle'/'addr' and 'path' query parameters" })];
            return;
        }
        NSDictionary *res = [[LCDebugObjectRegistry shared] evaluateKVCPath:keyPath onHandleOrAddress:targetKey];
        int code = (res[@"ok"] != nil && ![res[@"ok"] boolValue]) ? 400 : 200;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/heap/instances"] && [method isEqualToString:@"GET"]) {
        NSString *clsName = nil;
        BOOL subclasses = NO;
        NSUInteger limit = 50;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if (([qi.name isEqualToString:@"class"] || [qi.name isEqualToString:@"className"]) && qi.value.length > 0) {
                clsName = qi.value;
            } else if ([qi.name isEqualToString:@"subclasses"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                subclasses = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            } else if ([qi.name isEqualToString:@"limit"] && qi.value.length > 0) {
                NSInteger parsed = qi.value.integerValue;
                if (parsed > 0) limit = (NSUInteger)MAX(1, MIN(500, parsed));
            }
        }
        if (clsName.length == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Missing required 'class' query parameter" })];
            return;
        }
        NSDictionary *res = [LCDebugHeapScanner findInstancesOfClassNamed:clsName includeSubclasses:subclasses limit:limit];
        int code = (res[@"ok"] != nil && ![res[@"ok"] boolValue]) ? 400 : 200;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/heap/snapshot"] && [method isEqualToString:@"GET"]) {
        BOOL appOnly = YES;
        NSUInteger limit = 100;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"appOnly"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                appOnly = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            } else if ([qi.name isEqualToString:@"limit"] && qi.value.length > 0) {
                NSInteger parsed = qi.value.integerValue;
                if (parsed > 0) limit = (NSUInteger)MAX(1, MIN(1000, parsed));
            }
        }
        NSDictionary *res = [LCDebugHeapScanner captureHeapSnapshotAppOnly:appOnly limit:limit];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/heap/refs"] && [method isEqualToString:@"GET"]) {
        NSString *targetKey = nil;
        NSUInteger limit = 50;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if (([qi.name isEqualToString:@"handle"] || [qi.name isEqualToString:@"addr"] || [qi.name isEqualToString:@"address"]) && qi.value.length > 0) {
                targetKey = qi.value;
            } else if ([qi.name isEqualToString:@"limit"] && qi.value.length > 0) {
                NSInteger parsed = qi.value.integerValue;
                if (parsed > 0) limit = (NSUInteger)MAX(1, MIN(500, parsed));
            }
        }
        if (targetKey.length == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Missing required 'handle' or 'addr' query parameter" })];
            return;
        }
        NSDictionary *res = [LCDebugHeapScanner findReferencesToHandleOrAddress:targetKey limit:limit];
        int code = (res[@"ok"] != nil && ![res[@"ok"] boolValue]) ? 404 : 200;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/notifications/observers"] && [method isEqualToString:@"GET"]) {
        BOOL appOnly = YES;
        BOOL leakedOnly = NO;
        NSUInteger limit = 100;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"appOnly"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                appOnly = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            } else if ([qi.name isEqualToString:@"leakedOnly"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                leakedOnly = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            } else if ([qi.name isEqualToString:@"limit"] && qi.value.length > 0) {
                NSInteger parsed = qi.value.integerValue;
                if (parsed > 0) limit = (NSUInteger)MAX(1, MIN(1000, parsed));
            }
        }
        [LCDebugNotificationRegistry installIfNeeded];
        NSDictionary *res = [LCDebugNotificationRegistry captureObserversAppOnly:appOnly leakedOnly:leakedOnly limit:limit];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/databases"] && [method isEqualToString:@"GET"]) {
        id res = [LCDebugDatabaseInspector listSandboxDatabases];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/databases/query"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = body.length > 0 ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class]) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Expected JSON object with 'path' and 'sql'" })];
            return;
        }
        NSString *dbPath = [json[@"path"] isKindOfClass:NSString.class]
            ? json[@"path"]
            : ([json[@"database"] isKindOfClass:NSString.class] ? json[@"database"] : @"");
        NSString *sql = [json[@"sql"] isKindOfClass:NSString.class]
            ? json[@"sql"]
            : ([json[@"query"] isKindOfClass:NSString.class] ? json[@"query"] : @"");
        NSUInteger maxRows = 100;
        if ([json[@"maxRows"] isKindOfClass:NSNumber.class]) {
            NSInteger parsed = [json[@"maxRows"] integerValue];
            if (parsed > 0) maxRows = (NSUInteger)MAX(1, MIN(1000, parsed));
        }
        if (dbPath.length == 0 || sql.length == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Both 'path' and 'sql' are required" })];
            return;
        }
        NSDictionary *res = [LCDebugDatabaseInspector executeReadOnlySQL:sql onDatabasePath:dbPath maxRows:maxRows];
        int code = (res[@"ok"] != nil && ![res[@"ok"] boolValue]) ? 400 : 200;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/fs/list"] && [method isEqualToString:@"GET"]) {
        NSString *relPath = @"";
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"path"] && qi.value != nil) {
                relPath = qi.value;
                break;
            }
        }
        NSDictionary *res = [LCDebugDatabaseInspector listSandboxDirectoryAtRelativePath:relPath];
        int code = (res[@"ok"] != nil && ![res[@"ok"] boolValue]) ? 400 : 200;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/fs/read"] && [method isEqualToString:@"GET"]) {
        NSString *relPath = nil;
        NSUInteger maxBytes = 65536;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"path"] && qi.value.length > 0) {
                relPath = qi.value;
            } else if ([qi.name isEqualToString:@"maxBytes"] && qi.value.length > 0) {
                NSInteger parsed = qi.value.integerValue;
                if (parsed > 0) maxBytes = (NSUInteger)MAX(1, MIN(524288, parsed));
            }
        }
        if (relPath.length == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Missing required 'path' query parameter" })];
            return;
        }
        NSDictionary *res = [LCDebugDatabaseInspector readSandboxFileAtRelativePath:relPath maxBytes:maxBytes];
        int code = (res[@"ok"] != nil && ![res[@"ok"] boolValue]) ? 400 : 200;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/script/eval"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = body.length > 0 ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class]) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Expected JSON object with 'source'" })];
            return;
        }
        NSString *source = [json[@"source"] isKindOfClass:NSString.class]
            ? json[@"source"]
            : ([json[@"script"] isKindOfClass:NSString.class]
               ? json[@"script"]
               : ([json[@"code"] isKindOfClass:NSString.class] ? json[@"code"] : @""));
        if (source.length == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Missing non-empty 'source' script" })];
            return;
        }
        BOOL persistHooks = [json[@"persistHooks"] isKindOfClass:NSNumber.class] ? [json[@"persistHooks"] boolValue] : NO;
        NSTimeInterval timeout = 5.0;
        if ([json[@"timeoutSeconds"] isKindOfClass:NSNumber.class]) {
            timeout = [json[@"timeoutSeconds"] doubleValue];
        } else if ([json[@"timeout"] isKindOfClass:NSNumber.class]) {
            timeout = [json[@"timeout"] doubleValue];
        }
        __weak typeof(self) weakSelf = self;
        NSDictionary *res = [[LCDebugScriptEngine shared] evaluateScript:source
                                                            persistHooks:persistHooks
                                                          timeoutSeconds:timeout
                                                                 onEvent:^(NSDictionary *event) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            dispatch_async(strongSelf.serverQueue, ^{
                [strongSelf broadcastSSEEvent:"script" payload:event];
            });
        }];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/script/start"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = body.length > 0 ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        if (![json isKindOfClass:NSDictionary.class]) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Expected JSON object with 'source'" })];
            return;
        }
        NSString *source = [json[@"source"] isKindOfClass:NSString.class]
            ? json[@"source"]
            : ([json[@"script"] isKindOfClass:NSString.class]
               ? json[@"script"]
               : ([json[@"code"] isKindOfClass:NSString.class] ? json[@"code"] : @""));
        if (source.length == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Missing non-empty 'source' script" })];
            return;
        }
        NSTimeInterval timeout = 5.0;
        if ([json[@"timeoutSeconds"] isKindOfClass:NSNumber.class]) {
            timeout = [json[@"timeoutSeconds"] doubleValue];
        } else if ([json[@"timeout"] isKindOfClass:NSNumber.class]) {
            timeout = [json[@"timeout"] doubleValue];
        }
        __weak typeof(self) weakSelf = self;
        NSDictionary *res = [[LCDebugScriptEngine shared] startPersistentScript:source
                                                                 timeoutSeconds:timeout
                                                                        onEvent:^(NSDictionary *event) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            dispatch_async(strongSelf.serverQueue, ^{
                [strongSelf broadcastSSEEvent:"script" payload:event];
            });
        }];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/script"]) {
        if ([method isEqualToString:@"GET"]) {
            NSDictionary *res = [[LCDebugScriptEngine shared] listActiveScripts];
            [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
            return;
        }
        if ([method isEqualToString:@"DELETE"]) {
            NSString *scriptId = nil;
            BOOL stopAll = NO;
            for (NSURLQueryItem *qi in comp.queryItems) {
                if (([qi.name isEqualToString:@"id"] || [qi.name isEqualToString:@"scriptId"]) && qi.value.length > 0) {
                    scriptId = qi.value;
                } else if (([qi.name isEqualToString:@"all"] || [qi.name isEqualToString:@"stopAll"]) && qi.value.length > 0) {
                    NSString *v = qi.value.lowercaseString;
                    stopAll = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
                }
            }
            if (body.length > 0) {
                NSDictionary *json = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
                if ([json isKindOfClass:NSDictionary.class]) {
                    if (scriptId.length == 0) {
                        if ([json[@"id"] isKindOfClass:NSString.class]) scriptId = json[@"id"];
                        else if ([json[@"scriptId"] isKindOfClass:NSString.class]) scriptId = json[@"scriptId"];
                    }
                    if ([json[@"stopAll"] isKindOfClass:NSNumber.class]) stopAll = [json[@"stopAll"] boolValue];
                    else if ([json[@"all"] isKindOfClass:NSNumber.class]) stopAll = [json[@"all"] boolValue];
                }
            }
            if (scriptId.length == 0) {
                stopAll = YES;
            }
            NSDictionary *res = [[LCDebugScriptEngine shared] stopScriptWithID:scriptId stopAll:stopAll];
            [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
            return;
        }
        [self writeResponseFD:clientFD status:405 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Method Not Allowed" })];
        return;
    }

    if ([path isEqualToString:@"/api/screenshot"] && [method isEqualToString:@"GET"]) {
        BOOL includeTree = YES;
        BOOL includeImage = YES;
        NSInteger maxWidth = 720;
        NSString *format = @"png";
        double quality = 0.78;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"tree"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                includeTree = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            } else if ([qi.name isEqualToString:@"image"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                includeImage = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            } else if ([qi.name isEqualToString:@"maxWidth"] && qi.value.length > 0) {
                maxWidth = qi.value.integerValue;
            } else if ([qi.name isEqualToString:@"format"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                if ([v isEqualToString:@"jpeg"] || [v isEqualToString:@"jpg"]) {
                    format = @"jpeg";
                } else if ([v isEqualToString:@"png"]) {
                    format = @"png";
                }
            } else if ([qi.name isEqualToString:@"quality"] && qi.value.length > 0) {
                double parsedQ = qi.value.doubleValue;
                if (!isnan(parsedQ) && !isinf(parsedQ)) {
                    quality = parsedQ;
                }
            }
        }
        if (maxWidth <= 0) {
            maxWidth = 0;
        } else {
            maxWidth = MAX(240, MIN(1440, maxWidth));
        }
        quality = MAX(0.2, MIN(1.0, quality));
        NSDictionary *shot = [self captureScreenshotWithTree:includeTree
                                                    maxWidth:maxWidth
                                                includeImage:includeImage
                                                      format:format
                                                     quality:(CGFloat)quality];
        int code = 200;
        if (shot[@"ok"] != nil && ![shot[@"ok"] boolValue]) {
            NSString *err = [shot[@"error"] isKindOfClass:NSString.class] ? shot[@"error"] : @"";
            code = [err containsString:@"Timed out"] ? 504 : 503;
        }
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(shot ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/drive"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = body.length > 0 ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        NSArray *steps = [json isKindOfClass:NSDictionary.class] && [json[@"steps"] isKindOfClass:NSArray.class] ? json[@"steps"] : nil;
        if (!steps || steps.count == 0) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Expected JSON object with non-empty 'steps' array" })];
            return;
        }
        if (steps.count > 25) {
            [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Too many steps (maximum 25)" })];
            return;
        }
        NSDictionary *res = [self executeDriveSteps:steps];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/tests"] && [method isEqualToString:@"GET"]) {
        NSDictionary *tests = [self captureTestEvents];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(tests ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/dylibs"]) {
        NSArray *images = [LCDebugRuntimeInspector captureLoadedDylibs];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(images ?: @[])];
        return;
    }

    if ([path isEqualToString:@"/api/classes"]) {
        NSString *query = nil;
        NSString *clsName = nil;
        NSString *imageFilter = nil;
        NSUInteger limit = 250;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"q"]) query = qi.value;
            if ([qi.name isEqualToString:@"class"]) clsName = qi.value;
            if ([qi.name isEqualToString:@"image"]) imageFilter = qi.value;
            if ([qi.name isEqualToString:@"limit"] && qi.value.length > 0) {
                NSInteger parsed = qi.value.integerValue;
                if (parsed > 0) limit = (NSUInteger)parsed;
            }
        }
        if (clsName.length > 0) {
            NSDictionary *detail = [LCDebugRuntimeInspector inspectObjCClassWithName:clsName];
            [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(detail)];
        } else {
            NSArray *classes = [LCDebugRuntimeInspector searchObjCClassesWithQuery:query imageFilter:imageFilter limit:limit];
            [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(classes)];
        }
        return;
    }

    if ([path isEqualToString:@"/api/sandbox"]) {
        BOOL redact = LCDebugNetworkEngine.shared.redactSensitive;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"redact"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                redact = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            }
        }
        NSDictionary *sandbox = [LCDebugRuntimeInspector captureSandboxSummaryRedacted:redact];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(sandbox)];
        return;
    }

    if ([path isEqualToString:@"/api/runtime/diagnostics"] && [method isEqualToString:@"GET"]) {
        BOOL redact = YES;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"redact"] && qi.value.length > 0) {
                NSString *v = qi.value.lowercaseString;
                redact = !([v isEqualToString:@"0"] || [v isEqualToString:@"false"] || [v isEqualToString:@"no"]);
            }
        }
        NSDictionary *diag = [LCDebugRuntimeInspector captureRuntimeDiagnosticsRedacted:redact];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(diag ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/trace"]) {
        if ([method isEqualToString:@"GET"]) {
            NSDictionary *snap = @{
                @"ok": @YES,
                @"activeTraces": [LCDebugMethodTracer.shared activeTracesSummary],
                @"events": [LCDebugMethodTracer.shared snapshotTraceEvents]
            };
            [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(snap)];
            return;
        }
        if ([method isEqualToString:@"POST"]) {
            NSDictionary *json = body.length > 0 ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
            if (![json isKindOfClass:NSDictionary.class]) {
                [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Expected JSON object with 'class' and 'selector'" })];
                return;
            }
            NSString *clsName = [json[@"class"] isKindOfClass:NSString.class]
                ? json[@"class"]
                : ([json[@"className"] isKindOfClass:NSString.class] ? json[@"className"] : @"");
            NSString *selName = [json[@"selector"] isKindOfClass:NSString.class]
                ? json[@"selector"]
                : ([json[@"selectorName"] isKindOfClass:NSString.class] ? json[@"selectorName"] : @"");
            __weak typeof(self) weakSelf = self;
            NSError *err = nil;
            NSDictionary *installed = [LCDebugMethodTracer.shared startTracingClassName:clsName
                                                                           selectorName:selName
                                                                                onEvent:^(NSDictionary<NSString *, id> *event) {
                __strong typeof(weakSelf) strongSelf = weakSelf;
                if (!strongSelf) return;
                dispatch_async(strongSelf.serverQueue, ^{
                    [strongSelf broadcastSSEEvent:"trace" payload:event];
                });
            }
                                                                                  error:&err];
            if (!installed) {
                [self writeResponseFD:clientFD status:400 contentType:"application/json" data:LCJSONDataFromObject(@{
                    @"ok": @NO,
                    @"error": err.localizedDescription ?: @"Failed to start trace",
                    @"activeTraces": [LCDebugMethodTracer.shared activeTracesSummary]
                })];
                return;
            }
            [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(@{
                @"ok": @YES,
                @"trace": installed,
                @"activeTraces": [LCDebugMethodTracer.shared activeTracesSummary]
            })];
            return;
        }
        if ([method isEqualToString:@"DELETE"]) {
            NSString *clsName = nil;
            NSString *selName = nil;
            for (NSURLQueryItem *qi in comp.queryItems) {
                if ([qi.name isEqualToString:@"class"] || [qi.name isEqualToString:@"className"]) clsName = qi.value;
                if ([qi.name isEqualToString:@"selector"] || [qi.name isEqualToString:@"selectorName"]) selName = qi.value;
            }
            if ((clsName.length == 0 || selName.length == 0) && body.length > 0) {
                NSDictionary *json = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
                if ([json isKindOfClass:NSDictionary.class]) {
                    if (clsName.length == 0 && [json[@"class"] isKindOfClass:NSString.class]) clsName = json[@"class"];
                    if (clsName.length == 0 && [json[@"className"] isKindOfClass:NSString.class]) clsName = json[@"className"];
                    if (selName.length == 0 && [json[@"selector"] isKindOfClass:NSString.class]) selName = json[@"selector"];
                    if (selName.length == 0 && [json[@"selectorName"] isKindOfClass:NSString.class]) selName = json[@"selectorName"];
                }
            }
            NSUInteger stoppedCount = 0;
            if (clsName.length > 0 && selName.length > 0) {
                stoppedCount = [LCDebugMethodTracer.shared stopTracingClassName:clsName selectorName:selName] ? 1 : 0;
            } else {
                stoppedCount = [LCDebugMethodTracer.shared stopAllTraces];
            }
            [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(@{
                @"ok": @YES,
                @"stopped": @(stoppedCount),
                @"activeTraces": [LCDebugMethodTracer.shared activeTracesSummary]
            })];
            return;
        }
        [self writeResponseFD:clientFD status:405 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @NO, @"error": @"Method Not Allowed" })];
        return;
    }

    if ([path isEqualToString:@"/api/mempeek"] && [method isEqualToString:@"GET"]) {
        NSString *addr = nil;
        NSString *image = nil;
        NSString *unslidOffset = nil;
        NSInteger length = 64;
        for (NSURLQueryItem *qi in comp.queryItems) {
            if ([qi.name isEqualToString:@"addr"] || [qi.name isEqualToString:@"address"]) addr = qi.value;
            if ([qi.name isEqualToString:@"image"]) image = qi.value;
            if ([qi.name isEqualToString:@"unslid_offset"] || [qi.name isEqualToString:@"offset"]) unslidOffset = qi.value;
            if (([qi.name isEqualToString:@"length"] || [qi.name isEqualToString:@"len"]) && qi.value.length > 0) {
                length = qi.value.integerValue;
            }
        }
        NSDictionary *res = [LCDebugMemoryPeek peekWithAddressString:addr
                                                           imageName:image
                                                  unslidOffsetString:unslidOffset
                                                              length:length];
        int code = [res[@"ok"] boolValue] ? 200 : 400;
        [self writeResponseFD:clientFD status:code contentType:"application/json" data:LCJSONDataFromObject(res ?: @{})];
        return;
    }

    if ([path isEqualToString:@"/api/frida"]) {
        NSDictionary *frida = [self captureFridaAndLLDBInfo];
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(frida)];
        return;
    }

    if ([path isEqualToString:@"/api/action"] && [method isEqualToString:@"POST"]) {
        NSDictionary *json = body.length > 0 ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
        NSString *action = [json isKindOfClass:NSDictionary.class] ? json[@"action"] : nil;
        if ([action isEqualToString:@"set_lan"]) {
            [self setLANEnabled:[json[@"enabled"] boolValue]];
        } else if ([action isEqualToString:@"toggle_xray"]) {
            [self setXRayEnabled:!self.xrayEnabled];
        } else if ([action isEqualToString:@"toggle_tap_inspect"]) {
            [self setTapInspectEnabled:!self.tapInspectEnabled];
        } else if ([action isEqualToString:@"toggle_notifications"]) {
            [self setNotificationMonitorEnabled:!self.notificationMonitorEnabled];
        } else if ([action isEqualToString:@"memory_warning"]) {
            [self simulateMemoryWarning];
        } else if ([action isEqualToString:@"clear_logs"]) {
            [self clearLogs];
        } else if ([action isEqualToString:@"clear_network"]) {
            [self clearNetwork];
        } else if ([action isEqualToString:@"clear_events"]) {
            [self clearUIEvents];
        } else if ([action isEqualToString:@"set_network_paused"]) {
            LCDebugNetworkEngine.shared.recordingPaused = [json[@"paused"] boolValue];
            dispatch_async(self.serverQueue, ^{
                [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
            });
        } else if ([action isEqualToString:@"set_network_settings"]) {
            [LCDebugNetworkEngine.shared updateSettings:json[@"settings"] ?: json];
            dispatch_async(self.serverQueue, ^{
                [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
            });
        } else if ([action isEqualToString:@"exclude_host"]) {
            [LCDebugNetworkEngine.shared addExcludedHost:json[@"host"] ?: @""];
        } else if ([action isEqualToString:@"remove_excluded_host"]) {
            [LCDebugNetworkEngine.shared removeExcludedHost:json[@"host"] ?: @""];
        } else if ([action isEqualToString:@"clear_excluded_hosts"]) {
            [LCDebugNetworkEngine.shared clearExcludedHosts];
        }
        [self writeResponseFD:clientFD status:200 contentType:"application/json" data:LCJSONDataFromObject(@{ @"ok": @YES })];
        return;
    }

    [self writeResponseFD:clientFD status:404 contentType:"application/json" data:LCJSONDataFromObject(@{ @"error": @"Not Found" })];
}

// MARK: - Runtime & UI Introspection

- (void)simulateMemoryWarning {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidReceiveMemoryWarningNotification object:UIApplication.sharedApplication];
        SEL memSel = sel_registerName("_performMemoryWarning");
        if ([UIApplication.sharedApplication respondsToSelector:memSel]) {
            ((void (*)(id, SEL))objc_msgSend)(UIApplication.sharedApplication, memSel);
        }
    });
    [self appendLogStream:@"debug" level:@"notice" subsystem:@"LiveContainer" category:@"memory" text:@"Simulated UIApplication memory warning"];
}

- (void)setXRayEnabled:(BOOL)enabled {
    atomic_store(&_xrayEnabledAtomic, enabled);
    atomic_store(&gLCDebugXRayAtomic, enabled);
    [self bumpDataRevision];
    dispatch_async(self.serverQueue, ^{
        [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        for (UIWindow *win in LCVisibleGuestWindows()) {
            LCApplyXRayToView(win, enabled);
        }
    });
}

- (void)setNotificationMonitorEnabled:(BOOL)enabled {
    atomic_store(&_notificationMonitorEnabledAtomic, enabled);
    atomic_store(&gLCDebugNotifMonitorAtomic, enabled);
    [self bumpDataRevision];
    dispatch_async(self.serverQueue, ^{
        [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
    });
}

- (void)setTapInspectEnabled:(BOOL)enabled {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.inspectOverlay) {
            [self.inspectOverlay removeFromSuperview];
            self.inspectOverlay = nil;
        }
        BOOL attached = NO;
        if (enabled) {
            UIWindow *win = LCVisibleGuestWindows().firstObject ?: LCActiveGuestWindow();
            if (win) {
                LCDebugInspectOverlayView *overlay = [[LCDebugInspectOverlayView alloc] initWithFrame:win.bounds];
                __weak typeof(self) weakSelf = self;
                overlay.onInspectView = ^(NSDictionary *info) {
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (!strongSelf) return;
                    os_unfair_lock_lock(&strongSelf->_dataLock);
                    strongSelf.selectedViewInfo = info;
                    os_unfair_lock_unlock(&strongSelf->_dataLock);
                    dispatch_async(strongSelf.serverQueue, ^{
                        [strongSelf broadcastSSEEvent:"tap" payload:info];
                    });
                };
                [win addSubview:overlay];
                [win bringSubviewToFront:overlay];
                self.inspectOverlay = overlay;
                attached = (overlay.superview == win);
            }
        }
        atomic_store(&self->_tapInspectEnabledAtomic, attached);
        [self bumpDataRevision];
        dispatch_async(self.serverQueue, ^{
            [self broadcastSSEEvent:"telemetry" payload:[self currentStatusDictionary]];
        });
    });
}

static NSDictionary *LCSerializeViewNode(UIView *view, NSInteger depth, NSInteger *budget) {
    if (!view || depth > 18 || *budget <= 0 || LCDebugIsInternalDebugClass(view.class)) {
        return nil;
    }
    (*budget)--;
    NSString *vcName = nil;
    if ([view.nextResponder isKindOfClass:UIViewController.class]) {
        vcName = NSStringFromClass(view.nextResponder.class);
    }
    NSMutableArray *children = [NSMutableArray array];
    for (UIView *sub in view.subviews) {
        if (*budget <= 0) break;
        NSDictionary *node = LCSerializeViewNode(sub, depth + 1, budget);
        if (node) [children addObject:node];
    }
    NSMutableDictionary *dict = [@{
        @"class": NSStringFromClass(view.class) ?: @"",
        @"frame": NSStringFromCGRect(view.frame) ?: @"",
        @"hidden": @(view.isHidden),
        @"alpha": @(view.alpha),
        @"children": children
    } mutableCopy];
    if (vcName) dict[@"viewController"] = vcName;
    if (view.accessibilityIdentifier.length > 0) dict[@"accessibilityId"] = view.accessibilityIdentifier;
    return dict;
}

- (NSDictionary *)captureViewHierarchy {
    NSDictionary *(^captureBlock)(void) = ^NSDictionary *{
        NSArray<UIWindow *> *guestWindows = LCVisibleGuestWindows();
        NSMutableArray *serializedWindows = [NSMutableArray arrayWithCapacity:guestWindows.count];
        NSInteger totalBudget = 1200;
        for (UIWindow *win in guestWindows) {
            if (totalBudget <= 0) break;
            NSDictionary *tree = LCSerializeViewNode(win, 0, &totalBudget);
            [serializedWindows addObject:@{
                @"windowClass": NSStringFromClass(win.class) ?: @"UIWindow",
                @"windowLevel": @(win.windowLevel),
                @"isKeyWindow": @(win.isKeyWindow),
                @"frame": NSStringFromCGRect(win.frame) ?: @"",
                @"rootViewController": win.rootViewController ? (NSStringFromClass(win.rootViewController.class) ?: @"") : @"",
                @"tree": tree ?: @{}
            }];
        }
        NSDictionary *primary = serializedWindows.firstObject ?: @{};
        return @{
            @"windowCount": @(serializedWindows.count),
            @"windowClass": primary[@"windowClass"] ?: @"UIWindow",
            @"rootViewController": primary[@"rootViewController"] ?: @"",
            @"tree": primary[@"tree"] ?: @{},
            @"windows": serializedWindows
        };
    };
    if (NSThread.isMainThread) {
        return captureBlock();
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSDictionary *captured = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        captured = captureBlock();
        dispatch_semaphore_signal(sem);
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC))) != 0) {
        return @{
            @"ok": @NO,
            @"error": @"Timed out waiting for guest main thread (2.0s)",
            @"windowCount": @(0),
            @"windows": @[]
        };
    }
    return captured ?: @{};
}

// MARK: - Screenshot, Accessibility Tree, Drive Automation & Test Events

static void LCDebugEnableAccessibilityBestEffortOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY);
        if (!h) return;
        void (*setEnabled)(Boolean) = (void (*)(Boolean))dlsym(h, "_AXSApplicationAccessibilitySetEnabled");
        if (setEnabled) {
            setEnabled(true);
        }
    });
}

static NSString *LCDebugRoleFromTraits(UIAccessibilityTraits traits, NSString *fallback) {
    if (traits & UIAccessibilityTraitButton) return @"button";
    if (traits & UIAccessibilityTraitLink) return @"link";
    if (traits & UIAccessibilityTraitSearchField) return @"searchField";
    if (traits & UIAccessibilityTraitAdjustable) return @"adjustable";
    if (traits & UIAccessibilityTraitHeader) return @"header";
    if (traits & UIAccessibilityTraitTabBar) return @"tabBar";
    if (traits & UIAccessibilityTraitStaticText) return @"text";
    if (traits & UIAccessibilityTraitImage) return @"image";
    return fallback ?: @"element";
}

static BOOL LCDebugIsLeafUIControl(UIView *v) {
    return [v isKindOfClass:UIButton.class] ||
           [v isKindOfClass:UISwitch.class] ||
           [v isKindOfClass:UISlider.class] ||
           [v isKindOfClass:UITextField.class] ||
           [v isKindOfClass:UIStepper.class] ||
           [v isKindOfClass:UISegmentedControl.class] ||
           [v isKindOfClass:UIPageControl.class];
}

static NSArray<NSNumber *> *LCDebugFrameArray(CGRect r) {
    return @[
        @(round(r.origin.x * 10.0) / 10.0),
        @(round(r.origin.y * 10.0) / 10.0),
        @(round(r.size.width * 10.0) / 10.0),
        @(round(r.size.height * 10.0) / 10.0)
    ];
}

static const NSUInteger kLCDebugMaxAccessibleElements = 160;

static UIView *LCDebugFindFirstResponderInView(UIView *view);

static BOOL LCDebugIsKeyboardWindowClass(Class cls) {
    if (!cls) return NO;
    const char *name = class_getName(cls);
    if (!name) return NO;
    return (strstr(name, "Keyboard") != NULL || strstr(name, "TextEffects") != NULL);
}

static BOOL LCDebugIsKeyboardViewClass(Class cls) {
    if (!cls) return NO;
    const char *name = class_getName(cls);
    if (!name) return NO;
    return (strncmp(name, "UIKeyboard", 10) == 0 ||
            strstr(name, "InputSetHost") != NULL ||
            strstr(name, "RemoteKeyboard") != NULL);
}

static BOOL LCDebugHasVisibleInputSetHostInView(UIView *view, UIWindow *kbdWin, CGRect screenBounds, NSInteger depth) {
    if (!view || depth > 12 || view.isHidden || view.alpha <= 0.01) return NO;
    const char *name = class_getName(view.class);
    if (name && strstr(name, "UIInputSetHostView") != NULL) {
        CGRect frameInWin = [view convertRect:view.bounds toView:kbdWin];
        CGRect frameInScreen = kbdWin.windowScene.screen
            ? [kbdWin convertRect:frameInWin toCoordinateSpace:kbdWin.windowScene.screen.coordinateSpace]
            : frameInWin;
        CGRect inter = CGRectIntersection(frameInScreen, screenBounds);
        if (!CGRectIsNull(inter) && !CGRectIsEmpty(inter) && inter.size.height >= 80.0 && inter.size.width >= 80.0) {
            return YES;
        }
    }
    for (UIView *sub in view.subviews) {
        if (LCDebugHasVisibleInputSetHostInView(sub, kbdWin, screenBounds, depth + 1)) {
            return YES;
        }
    }
    return NO;
}

static BOOL LCDebugIsKeyboardVisible(UIWindow *win) {
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isHidden || w.alpha <= 0.01 || LCDebugIsInternalDebugClass(w.class)) continue;
                if (!LCDebugIsKeyboardWindowClass(w.class)) continue;
                CGRect screenBounds = ws.screen ? ws.screen.bounds : w.bounds;
                if (LCDebugHasVisibleInputSetHostInView(w, w, screenBounds, 0)) {
                    return YES;
                }
            }
        }
        if (win) {
            UIView *fr = LCDebugFindFirstResponderInView(win);
            if (fr && fr.isFirstResponder && !fr.isHidden) {
                if ([fr isKindOfClass:UITextField.class] || [fr isKindOfClass:UISearchBar.class]) {
                    return YES;
                }
                if ([fr isKindOfClass:UITextView.class] && ((UITextView *)fr).isEditable) {
                    return YES;
                }
            }
        }
    } @catch (__unused NSException *ex) {
        return NO;
    }
    return NO;
}

static NSString *LCDebugNormalizeText(NSString *raw) {
    if (![raw isKindOfClass:NSString.class] || raw.length == 0) return @"";
    NSString *s = raw;
    if ([s rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) {
        s = [s stringByReplacingOccurrencesOfString:@"\r\n" withString:@" "];
        s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
        s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        s = [s stringByReplacingOccurrencesOfString:@"\u2028" withString:@" "];
        s = [s stringByReplacingOccurrencesOfString:@"\u2029" withString:@" "];
    }
    return [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static BOOL LCDebugClipRectToWindow(CGRect rectInWin, CGRect winBounds, CGRect *outClipped) {
    if (CGRectIsNull(rectInWin) || CGRectIsEmpty(rectInWin) || CGRectIsInfinite(rectInWin)) {
        return NO;
    }
    CGRect clipped = CGRectIntersection(rectInWin, winBounds);
    if (CGRectIsNull(clipped) || CGRectIsEmpty(clipped) || CGRectIsInfinite(clipped)) {
        return NO;
    }
    if (isnan(clipped.origin.x) || isnan(clipped.origin.y) ||
        isnan(clipped.size.width) || isnan(clipped.size.height)) {
        return NO;
    }
    if (clipped.size.width < 4.0 || clipped.size.height < 4.0) {
        return NO;
    }
    if (outClipped) *outClipped = clipped;
    return YES;
}

static BOOL LCDebugLabelRedundantInEnclosing(NSString *childLabel, NSString *enclosingLabel) {
    if (childLabel.length == 0 || enclosingLabel.length == 0) return NO;
    if ([childLabel isEqualToString:enclosingLabel]) return YES;
    NSString *prefix = [childLabel stringByAppendingString:@", "];
    NSString *suffix = [@", " stringByAppendingString:childLabel];
    NSString *middle = [NSString stringWithFormat:@", %@, ", childLabel];
    if ([enclosingLabel hasPrefix:prefix] ||
        [enclosingLabel hasSuffix:suffix] ||
        [enclosingLabel containsString:middle]) {
        return YES;
    }
    NSArray<NSString *> *parts = [enclosingLabel componentsSeparatedByString:@","];
    for (NSString *part in parts) {
        NSString *trimmed = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if ([trimmed isEqualToString:childLabel]) {
            return YES;
        }
    }
    return NO;
}

static void LCDebugTryEmitAccessibleElement(id target,
                                            NSString *role,
                                            NSString *label,
                                            NSString *identifier,
                                            NSString *value,
                                            CGRect clipped,
                                            BOOL enabled,
                                            BOOL interactive,
                                            BOOL isScrollable,
                                            NSMutableSet<NSString *> *seenKeys,
                                            NSMutableArray<NSDictionary *> *enclosing,
                                            NSMutableArray<NSDictionary *> *outElements,
                                            NSMutableArray *outTargets) {
    if (!target || outElements.count >= kLCDebugMaxAccessibleElements) return;
    NSString *safeRole = role.length > 0 ? role : @"element";
    NSString *safeLabel = label ?: @"";
    NSString *safeId = identifier ?: @"";
    NSString *safeValue = value ?: @"";

    if (!interactive && !isScrollable && safeLabel.length == 0 && safeId.length == 0 && safeValue.length == 0 &&
        ([safeRole isEqualToString:@"view"] || [safeRole isEqualToString:@"element"])) {
        return;
    }

    NSString *dedupKey = [NSString stringWithFormat:@"%@|%@|%ld,%ld,%ld,%ld",
                          safeRole,
                          safeLabel,
                          (long)llround(clipped.origin.x),
                          (long)llround(clipped.origin.y),
                          (long)llround(clipped.size.width),
                          (long)llround(clipped.size.height)];
    if ([seenKeys containsObject:dedupKey]) {
        return;
    }

    if (!interactive && ([safeRole isEqualToString:@"image"] || [safeRole isEqualToString:@"text"])) {
        BOOL isImage = [safeRole isEqualToString:@"image"];
        for (NSDictionary *enc in enclosing) {
            CGRect encFrame = [enc[@"frame"] CGRectValue];
            if (!CGRectContainsRect(CGRectInset(encFrame, -1.0, -1.0), clipped)) continue;
            NSString *encLabel = enc[@"label"];
            BOOL encInteractive = [enc[@"interactive"] boolValue];
            if (isImage) {
                if (encInteractive || encLabel.length > 0) {
                    return;
                }
            } else if (LCDebugLabelRedundantInEnclosing(safeLabel, encLabel)) {
                return;
            }
        }
    }

    [seenKeys addObject:dedupKey];
    NSUInteger idx = outElements.count;
    [outElements addObject:@{
        @"index": @(idx),
        @"role": safeRole,
        @"label": safeLabel,
        @"identifier": safeId,
        @"value": safeValue,
        @"frame": LCDebugFrameArray(clipped),
        @"enabled": @(enabled),
        @"interactive": @(interactive)
    }];
    [outTargets addObject:target];

    if (interactive || [safeRole isEqualToString:@"cell"] || [safeRole isEqualToString:@"button"]) {
        [enclosing addObject:@{
            @"frame": [NSValue valueWithCGRect:clipped],
            @"label": safeLabel,
            @"interactive": @(interactive)
        }];
    }
}

static void LCDebugWalkAccessibleNode(id node,
                                      UIWindow *win,
                                      NSInteger depth,
                                      NSMutableSet<NSValue *> *visited,
                                      NSMutableSet<NSString *> *seenKeys,
                                      NSMutableArray<NSDictionary *> *enclosing,
                                      NSMutableArray<NSDictionary *> *outElements,
                                      NSMutableArray *outTargets) {
    if (!node || !win || depth > 32 || outElements.count >= kLCDebugMaxAccessibleElements) return;
    NSValue *key = [NSValue valueWithNonretainedObject:node];
    if ([visited containsObject:key]) return;
    [visited addObject:key];

    if ([node isKindOfClass:UIView.class]) {
        UIView *v = (UIView *)node;
        if (v.isHidden || v.alpha < 0.01 || LCDebugIsInternalDebugClass(v.class) || LCDebugIsKeyboardViewClass(v.class)) {
            return;
        }
        UIAccessibilityTraits traits = v.accessibilityTraits;
        BOOL inKeyboardWindow = LCDebugIsKeyboardWindowClass(win.class) || (v.window && LCDebugIsKeyboardWindowClass(v.window.class));
        if (inKeyboardWindow && (traits & UIAccessibilityTraitKeyboardKey) != 0) {
            return;
        }
        CGRect rectInWin = [v convertRect:v.bounds toView:win];
        CGRect clipped = CGRectNull;
        BOOL visible = LCDebugClipRectToWindow(rectInWin, win.bounds, &clipped);
        if (!visible && v.clipsToBounds) {
            return;
        }

        BOOL isControl = [v isKindOfClass:UIControl.class];
        BOOL isTextInput = [v isKindOfClass:UITextField.class] || [v isKindOfClass:UITextView.class] || [v isKindOfClass:UISearchBar.class];
        BOOL isCell = [v isKindOfClass:UITableViewCell.class] || [v isKindOfClass:UICollectionViewCell.class];
        BOOL isScrollable = NO;
        if ([v isKindOfClass:UIScrollView.class] && ![v isKindOfClass:UITextView.class]) {
            UIScrollView *sv = (UIScrollView *)v;
            isScrollable = (sv.contentSize.height > sv.bounds.size.height + 1.0 || sv.contentSize.width > sv.bounds.size.width + 1.0);
        }
        BOOL hasTapGR = NO;
        for (UIGestureRecognizer *gr in v.gestureRecognizers) {
            if ([gr isKindOfClass:UITapGestureRecognizer.class] && gr.isEnabled) {
                hasTapGR = YES;
                break;
            }
        }

        BOOL interactiveTraits = ((traits & (UIAccessibilityTraitButton | UIAccessibilityTraitLink | UIAccessibilityTraitAdjustable | UIAccessibilityTraitSearchField)) != 0);
        BOOL interactive = v.isUserInteractionEnabled && (isControl || isTextInput || isCell || hasTapGR || interactiveTraits);

        NSString *label = LCDebugNormalizeText(v.accessibilityLabel);
        if (label.length == 0) {
            NSString *fallbackLabel = nil;
            if ([v isKindOfClass:UIButton.class]) {
                UIButton *btn = (UIButton *)v;
                fallbackLabel = btn.currentTitle ?: btn.titleLabel.text;
            } else if ([v isKindOfClass:UILabel.class]) {
                fallbackLabel = ((UILabel *)v).text;
            } else if ([v isKindOfClass:UITextField.class]) {
                fallbackLabel = ((UITextField *)v).placeholder;
            } else if ([v isKindOfClass:UISearchBar.class]) {
                fallbackLabel = ((UISearchBar *)v).placeholder;
            }
            label = LCDebugNormalizeText(fallbackLabel);
        }
        NSString *identifier = [v.accessibilityIdentifier isKindOfClass:NSString.class] ? v.accessibilityIdentifier : @"";
        NSString *value = LCDebugNormalizeText(v.accessibilityValue);
        if (value.length == 0) {
            NSString *fallbackValue = nil;
            if ([v isKindOfClass:UITextField.class]) {
                fallbackValue = ((UITextField *)v).text;
            } else if ([v isKindOfClass:UITextView.class]) {
                fallbackValue = ((UITextView *)v).text;
            } else if ([v isKindOfClass:UISearchBar.class]) {
                fallbackValue = ((UISearchBar *)v).text;
            } else if ([v isKindOfClass:UISwitch.class]) {
                fallbackValue = ((UISwitch *)v).isOn ? @"1" : @"0";
            } else if ([v isKindOfClass:UISlider.class]) {
                fallbackValue = [NSString stringWithFormat:@"%.2f", ((UISlider *)v).value];
            } else if ([v isKindOfClass:UISegmentedControl.class]) {
                UISegmentedControl *sc = (UISegmentedControl *)v;
                if (sc.selectedSegmentIndex >= 0 && sc.selectedSegmentIndex < (NSInteger)sc.numberOfSegments) {
                    fallbackValue = [sc titleForSegmentAtIndex:(NSUInteger)sc.selectedSegmentIndex];
                }
            }
            value = LCDebugNormalizeText(fallbackValue);
        }
        BOOL enabled = isControl ? ((UIControl *)v).isEnabled : ((traits & UIAccessibilityTraitNotEnabled) == 0);

        NSString *role = nil;
        if ([v isKindOfClass:UIButton.class]) role = @"button";
        else if ([v isKindOfClass:UITextField.class]) role = @"textField";
        else if ([v isKindOfClass:UITextView.class]) role = @"textView";
        else if ([v isKindOfClass:UISearchBar.class]) role = @"searchField";
        else if ([v isKindOfClass:UISwitch.class]) role = @"switch";
        else if ([v isKindOfClass:UISlider.class]) role = @"slider";
        else if ([v isKindOfClass:UISegmentedControl.class]) role = @"segmentedControl";
        else if (isCell) role = @"cell";
        else if (isScrollable) role = @"scrollView";
        else if ([v isKindOfClass:UILabel.class]) role = @"text";
        else if ([v isKindOfClass:UIImageView.class]) role = @"image";
        else role = LCDebugRoleFromTraits(traits, @"view");

        BOOL shouldEmit = visible && (interactive || isScrollable || v.isAccessibilityElement || label.length > 0 || identifier.length > 0);
        if (shouldEmit) {
            LCDebugTryEmitAccessibleElement(v, role ?: @"view", label, identifier, value, clipped, enabled, interactive, isScrollable, seenKeys, enclosing, outElements, outTargets);
        }

        if (LCDebugIsLeafUIControl(v)) {
            return;
        }

        NSArray *axElems = nil;
        @try {
            axElems = v.accessibilityElements;
        } @catch (__unused NSException *ex) {
            axElems = nil;
        }
        if ([axElems isKindOfClass:NSArray.class] && axElems.count > 0) {
            for (id child in axElems) {
                if (outElements.count >= kLCDebugMaxAccessibleElements) break;
                LCDebugWalkAccessibleNode(child, win, depth + 1, visited, seenKeys, enclosing, outElements, outTargets);
            }
        } else if (!v.isAccessibilityElement) {
            @try {
                NSInteger count = [v accessibilityElementCount];
                if (count > 0 && count != NSNotFound) {
                    NSInteger cap = MIN(count, (NSInteger)200);
                    for (NSInteger i = 0; i < cap && outElements.count < kLCDebugMaxAccessibleElements; i++) {
                        id child = [v accessibilityElementAtIndex:i];
                        if (child) {
                            LCDebugWalkAccessibleNode(child, win, depth + 1, visited, seenKeys, enclosing, outElements, outTargets);
                        }
                    }
                }
            } @catch (__unused NSException *ex) {
                // Ignore custom container failures
            }
        }

        for (UIView *sub in v.subviews) {
            if (outElements.count >= kLCDebugMaxAccessibleElements) break;
            LCDebugWalkAccessibleNode(sub, win, depth + 1, visited, seenKeys, enclosing, outElements, outTargets);
        }
        return;
    }

    // Non-UIView accessibility element (e.g., UIAccessibilityElement or SwiftUI.AccessibilityNode)
    @try {
        NSObject *obj = (NSObject *)node;
        UIAccessibilityTraits traits = obj.accessibilityTraits;
        if (LCDebugIsKeyboardWindowClass(win.class) && (traits & UIAccessibilityTraitKeyboardKey) != 0) {
            return;
        }
        CGRect axRect = obj.accessibilityFrame;
        CGRect rectInWin = axRect;
        if (win.windowScene.screen) {
            rectInWin = [win convertRect:axRect fromCoordinateSpace:win.windowScene.screen.coordinateSpace];
        }
        CGRect clipped = CGRectNull;
        BOOL visible = LCDebugClipRectToWindow(rectInWin, win.bounds, &clipped);

        NSString *label = LCDebugNormalizeText([obj.accessibilityLabel isKindOfClass:NSString.class] ? obj.accessibilityLabel : @"");
        NSString *identifier = @"";
        if ([obj respondsToSelector:@selector(accessibilityIdentifier)]) {
            NSString *rawId = [(id<UIAccessibilityIdentification>)obj accessibilityIdentifier];
            if ([rawId isKindOfClass:NSString.class]) identifier = rawId;
        }
        NSString *value = LCDebugNormalizeText([obj.accessibilityValue isKindOfClass:NSString.class] ? obj.accessibilityValue : @"");
        BOOL enabled = ((traits & UIAccessibilityTraitNotEnabled) == 0);
        BOOL interactive = ((traits & (UIAccessibilityTraitButton | UIAccessibilityTraitLink | UIAccessibilityTraitAdjustable | UIAccessibilityTraitSearchField)) != 0);
        NSString *role = LCDebugRoleFromTraits(traits, @"element");

        NSArray *nested = nil;
        if ([obj respondsToSelector:@selector(accessibilityElements)]) {
            nested = obj.accessibilityElements;
        }
        if (visible && (obj.isAccessibilityElement || label.length > 0 || identifier.length > 0 || interactive)) {
            LCDebugTryEmitAccessibleElement(obj, role, label, identifier, value, clipped, enabled, interactive, NO, seenKeys, enclosing, outElements, outTargets);
        }
        if ([nested isKindOfClass:NSArray.class]) {
            for (id child in nested) {
                if (outElements.count >= kLCDebugMaxAccessibleElements) break;
                LCDebugWalkAccessibleNode(child, win, depth + 1, visited, seenKeys, enclosing, outElements, outTargets);
            }
        }
    } @catch (__unused NSException *ex) {
        // Never crash guest app while inspecting accessibility node
    }
}

static NSArray<NSDictionary *> *LCDebugCollectAccessibleElements(UIWindow *win, NSMutableArray * _Nullable outTargets) {
    if (outTargets) {
        [outTargets removeAllObjects];
    }
    if (!win) return @[];
    NSMutableArray<NSDictionary *> *elements = [NSMutableArray array];
    NSMutableArray *targets = outTargets ?: [NSMutableArray array];
    NSMutableSet<NSValue *> *visited = [NSMutableSet set];
    NSMutableSet<NSString *> *seenKeys = [NSMutableSet set];
    NSMutableArray<NSDictionary *> *enclosing = [NSMutableArray array];
    LCDebugWalkAccessibleNode(win, win, 0, visited, seenKeys, enclosing, elements, targets);
    return elements;
}

- (NSDictionary *)captureScreenshotWithTree:(BOOL)includeTree
                                   maxWidth:(NSInteger)maxWidth
                               includeImage:(BOOL)includeImage
                                     format:(NSString *)format
                                    quality:(CGFloat)quality {
    NSInteger clampedMaxWidth = (maxWidth <= 0) ? 0 : MAX(240, MIN(1440, maxWidth));
    NSString *normalizedFmt = ([format isKindOfClass:NSString.class] &&
                               ([format.lowercaseString isEqualToString:@"jpeg"] ||
                                [format.lowercaseString isEqualToString:@"jpg"]))
        ? @"jpeg"
        : @"png";
    BOOL useJPEG = [normalizedFmt isEqualToString:@"jpeg"];
    CGFloat clampedQuality = (isnan(quality) || isinf(quality))
        ? (CGFloat)0.78
        : (CGFloat)MAX(0.2, MIN(1.0, (double)quality));
    if (includeTree) {
        LCDebugEnableAccessibilityBestEffortOnce();
    }

    NSDictionary *(^captureBlock)(void) = ^NSDictionary *{
        UIWindow *win = LCActiveGuestWindow();
        if (!win) {
            return @{ @"ok": @NO, @"error": @"No visible guest window" };
        }
        CGRect bounds = win.bounds;
        if (bounds.size.width < 1.0 || bounds.size.height < 1.0) {
            return @{ @"ok": @NO, @"error": @"Guest window has empty bounds" };
        }

        CGFloat nativeScale = win.traitCollection.displayScale > 0.0
            ? win.traitCollection.displayScale
            : (win.windowScene.screen.scale > 0.0 ? win.windowScene.screen.scale : 2.0);
        BOOL kbVisible = LCDebugIsKeyboardVisible(win);

        if (!includeImage) {
            NSArray<NSDictionary *> *elements = includeTree ? LCDebugCollectAccessibleElements(win, nil) : @[];
            return @{
                @"ok": @YES,
                @"width": @(0),
                @"height": @(0),
                @"scale": @(round((double)nativeScale * 1000.0) / 1000.0),
                @"pointWidth": @(bounds.size.width),
                @"pointHeight": @(bounds.size.height),
                @"keyboardVisible": @(kbVisible),
                @"mimeType": @"",
                @"pngBase64": @"",
                @"elements": elements
            };
        }

        CGFloat renderScale = 1.0;
        if (clampedMaxWidth == 0) {
            renderScale = 1.0;
        } else {
            CGFloat nativePixelW = bounds.size.width * nativeScale;
            renderScale = (nativePixelW > (CGFloat)clampedMaxWidth)
                ? ((CGFloat)clampedMaxWidth / bounds.size.width)
                : nativeScale;
            renderScale = MAX(0.5, renderScale);
        }

        NSArray<UIWindow *> *allVisibleWindows = LCVisibleGuestWindows();
        UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat preferredFormat];
        fmt.scale = renderScale;
        fmt.opaque = useJPEG;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:bounds.size format:fmt];
        UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            // Composite all visible non-internal guest UIWindows back-to-front so alerts/sheets/popovers appear
            BOOL drewAny = NO;
            for (UIWindow *w in [allVisibleWindows reverseObjectEnumerator]) {
                if (w.isHidden || w.alpha <= 0.01 || LCDebugIsInternalDebugClass(w.class)) continue;
                if (win.windowScene && w.windowScene && w.windowScene != win.windowScene) continue;
                CGRect targetRect = (w == win) ? bounds : [win convertRect:w.bounds fromWindow:w];
                if (CGRectIsEmpty(targetRect) || CGRectIsNull(targetRect) || CGRectIsInfinite(targetRect)) continue;
                CGContextSaveGState(ctx.CGContext);
                CGContextSetAlpha(ctx.CGContext, w.alpha);
                BOOL drew = [w drawViewHierarchyInRect:targetRect afterScreenUpdates:NO];
                if (!drew) {
                    CGContextTranslateCTM(ctx.CGContext, targetRect.origin.x, targetRect.origin.y);
                    [w.layer renderInContext:ctx.CGContext];
                }
                CGContextRestoreGState(ctx.CGContext);
                drewAny = YES;
            }
            if (!drewAny) {
                BOOL drew = [win drawViewHierarchyInRect:bounds afterScreenUpdates:NO];
                if (!drew) {
                    [win.layer renderInContext:ctx.CGContext];
                }
            }
        }];
        NSData *imgData = image
            ? (useJPEG ? UIImageJPEGRepresentation(image, clampedQuality) : UIImagePNGRepresentation(image))
            : nil;
        if (imgData.length == 0) {
            return @{ @"ok": @NO, @"error": useJPEG ? @"Failed to render screenshot JPEG" : @"Failed to render screenshot PNG" };
        }

        NSInteger outW = image.CGImage ? (NSInteger)CGImageGetWidth(image.CGImage) : (NSInteger)llround(bounds.size.width * renderScale);
        NSInteger outH = image.CGImage ? (NSInteger)CGImageGetHeight(image.CGImage) : (NSInteger)llround(bounds.size.height * renderScale);
        double effectiveScale = (bounds.size.width > 0.0) ? ((double)outW / (double)bounds.size.width) : (double)renderScale;
        NSString *b64 = [imgData base64EncodedStringWithOptions:0] ?: @"";
        NSArray<NSDictionary *> *elements = includeTree ? LCDebugCollectAccessibleElements(win, nil) : @[];

        return @{
            @"ok": @YES,
            @"width": @(outW),
            @"height": @(outH),
            @"scale": @(round(effectiveScale * 1000.0) / 1000.0),
            @"pointWidth": @(bounds.size.width),
            @"pointHeight": @(bounds.size.height),
            @"keyboardVisible": @(kbVisible),
            @"mimeType": useJPEG ? @"image/jpeg" : @"image/png",
            @"pngBase64": b64,
            @"elements": elements
        };
    };

    if (NSThread.isMainThread) {
        return captureBlock();
    }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSDictionary *captured = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        captured = captureBlock();
        dispatch_semaphore_signal(sem);
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC))) != 0) {
        return @{
            @"ok": @NO,
            @"error": @"Timed out waiting for guest main thread (3.0s)"
        };
    }
    return captured ?: @{ @"ok": @NO, @"error": @"Screenshot capture failed" };
}

static UIView *LCDebugFindFirstResponderInView(UIView *view) {
    if (!view || view.isHidden || LCDebugIsInternalDebugClass(view.class)) return nil;
    if (view.isFirstResponder) return view;
    for (UIView *sub in view.subviews) {
        UIView *found = LCDebugFindFirstResponderInView(sub);
        if (found) return found;
    }
    return nil;
}

static UIView *LCDebugFindTextInputInView(UIView *view) {
    if (!view || view.isHidden || view.alpha < 0.01 || LCDebugIsInternalDebugClass(view.class)) return nil;
    if ([view isKindOfClass:UITextField.class] && ((UITextField *)view).isEnabled) return view;
    if ([view isKindOfClass:UITextView.class] && ((UITextView *)view).isEditable) return view;
    if ([view isKindOfClass:UISearchBar.class]) return ((UISearchBar *)view).searchTextField;
    for (UIView *sub in view.subviews) {
        UIView *found = LCDebugFindTextInputInView(sub);
        if (found) return found;
    }
    return nil;
}

static void LCDebugFindScrollViewsInView(UIView *view, UIWindow *win, NSMutableArray<UIScrollView *> *outViews) {
    if (!view || view.isHidden || view.alpha < 0.01 || LCDebugIsInternalDebugClass(view.class)) return;
    if ([view isKindOfClass:UIScrollView.class] && ![view isKindOfClass:UITextView.class]) {
        UIScrollView *sv = (UIScrollView *)view;
        CGRect r = [sv convertRect:sv.bounds toView:win];
        if (r.size.width >= 20.0 && r.size.height >= 20.0 && CGRectIntersectsRect(r, win.bounds) && sv.isScrollEnabled) {
            [outViews addObject:sv];
        }
    }
    for (UIView *sub in view.subviews) {
        LCDebugFindScrollViewsInView(sub, win, outViews);
    }
}

static UIViewController *LCDebugTopmostViewController(UIViewController *root) {
    UIViewController *cur = root;
    int guard = 0;
    while (cur && guard < 32) {
        guard++;
        if (cur.presentedViewController && !LCDebugIsInternalDebugClass(cur.presentedViewController.class)) {
            cur = cur.presentedViewController;
            continue;
        }
        if ([cur isKindOfClass:UITabBarController.class]) {
            UIViewController *sel = ((UITabBarController *)cur).selectedViewController;
            if (sel) { cur = sel; continue; }
        }
        if ([cur isKindOfClass:UINavigationController.class]) {
            UIViewController *top = ((UINavigationController *)cur).topViewController;
            if (top) { cur = top; continue; }
        }
        break;
    }
    return cur;
}

static id LCDebugResolveDriveTarget(NSDictionary *step,
                                    NSArray<NSDictionary *> *elements,
                                    NSArray *targets,
                                    NSDictionary **outElementDict) {
    id idxVal = step[@"index"];
    if ([idxVal isKindOfClass:NSNumber.class]) {
        NSInteger idx = ((NSNumber *)idxVal).integerValue;
        if (idx >= 0 && (NSUInteger)idx < targets.count && (NSUInteger)idx < elements.count) {
            if (outElementDict) *outElementDict = elements[(NSUInteger)idx];
            return targets[(NSUInteger)idx];
        }
        return nil;
    }
    NSString *labelQuery = [step[@"label"] isKindOfClass:NSString.class] ? step[@"label"] : nil;
    if (labelQuery.length == 0) return nil;

    NSInteger exactNonInteractive = -1;
    NSInteger subInteractive = -1;
    NSInteger subNonInteractive = -1;
    for (NSUInteger i = 0; i < elements.count && i < targets.count; i++) {
        NSDictionary *el = elements[i];
        NSString *lbl = [el[@"label"] isKindOfClass:NSString.class] ? el[@"label"] : @"";
        NSString *ident = [el[@"identifier"] isKindOfClass:NSString.class] ? el[@"identifier"] : @"";
        BOOL interactive = [el[@"interactive"] boolValue];
        BOOL exact = ([lbl caseInsensitiveCompare:labelQuery] == NSOrderedSame) ||
                     ([ident caseInsensitiveCompare:labelQuery] == NSOrderedSame);
        if (exact) {
            if (interactive) {
                if (outElementDict) *outElementDict = el;
                return targets[i];
            }
            if (exactNonInteractive < 0) exactNonInteractive = (NSInteger)i;
            continue;
        }
        BOOL sub = (lbl.length > 0 && [lbl localizedCaseInsensitiveContainsString:labelQuery]) ||
                   (ident.length > 0 && [ident localizedCaseInsensitiveContainsString:labelQuery]);
        if (sub) {
            if (interactive && subInteractive < 0) subInteractive = (NSInteger)i;
            else if (!interactive && subNonInteractive < 0) subNonInteractive = (NSInteger)i;
        }
    }
    NSInteger best = (exactNonInteractive >= 0) ? exactNonInteractive : ((subInteractive >= 0) ? subInteractive : subNonInteractive);
    if (best >= 0 && (NSUInteger)best < targets.count) {
        if (outElementDict) *outElementDict = elements[(NSUInteger)best];
        return targets[(NSUInteger)best];
    }
    return nil;
}

static BOOL LCDebugTriggerTapOnTarget(id target, NSString **outMethod) {
    if (!target) return NO;
    if ([target isKindOfClass:UISwitch.class]) {
        UISwitch *sw = (UISwitch *)target;
        if (!sw.isEnabled) return NO;
        [sw setOn:!sw.isOn animated:YES];
        [sw sendActionsForControlEvents:UIControlEventValueChanged];
        if (outMethod) *outMethod = @"UISwitch.toggle";
        return YES;
    }
    if ([target isKindOfClass:UITextField.class] || [target isKindOfClass:UITextView.class] || [target isKindOfClass:UISearchBar.class]) {
        [(UIResponder *)target becomeFirstResponder];
        if (outMethod) *outMethod = @"becomeFirstResponder";
        return YES;
    }
    if ([target isKindOfClass:UIControl.class]) {
        UIControl *ctrl = (UIControl *)target;
        if (!ctrl.isEnabled) return NO;
        UIControlEvents ev = (ctrl.allControlEvents & UIControlEventTouchUpInside)
            ? UIControlEventTouchUpInside
            : ((ctrl.allControlEvents & UIControlEventPrimaryActionTriggered)
               ? UIControlEventPrimaryActionTriggered
               : UIControlEventTouchUpInside);
        [ctrl sendActionsForControlEvents:ev];
        if (outMethod) *outMethod = @"UIControl.sendActions";
        return YES;
    }
    if ([target isKindOfClass:UITableViewCell.class]) {
        UITableViewCell *cell = (UITableViewCell *)target;
        UIView *cur = cell.superview;
        while (cur && ![cur isKindOfClass:UITableView.class]) cur = cur.superview;
        if ([cur isKindOfClass:UITableView.class]) {
            UITableView *tv = (UITableView *)cur;
            NSIndexPath *ip = [tv indexPathForCell:cell];
            if (ip) {
                [tv selectRowAtIndexPath:ip animated:YES scrollPosition:UITableViewScrollPositionNone];
                if ([tv.delegate respondsToSelector:@selector(tableView:didSelectRowAtIndexPath:)]) {
                    [tv.delegate tableView:tv didSelectRowAtIndexPath:ip];
                    if (outMethod) *outMethod = @"UITableView.didSelectRow";
                    return YES;
                }
            }
        }
    }
    if ([target isKindOfClass:UICollectionViewCell.class]) {
        UICollectionViewCell *cell = (UICollectionViewCell *)target;
        UIView *cur = cell.superview;
        while (cur && ![cur isKindOfClass:UICollectionView.class]) cur = cur.superview;
        if ([cur isKindOfClass:UICollectionView.class]) {
            UICollectionView *cv = (UICollectionView *)cur;
            NSIndexPath *ip = [cv indexPathForCell:cell];
            if (ip) {
                [cv selectItemAtIndexPath:ip animated:YES scrollPosition:UICollectionViewScrollPositionNone];
                if ([cv.delegate respondsToSelector:@selector(collectionView:didSelectItemAtIndexPath:)]) {
                    [cv.delegate collectionView:cv didSelectItemAtIndexPath:ip];
                    if (outMethod) *outMethod = @"UICollectionView.didSelectItem";
                    return YES;
                }
            }
        }
    }
    if ([target respondsToSelector:@selector(accessibilityActivate)]) {
        if ([(NSObject *)target accessibilityActivate]) {
            if (outMethod) *outMethod = @"accessibilityActivate";
            return YES;
        }
    }
    if ([target isKindOfClass:UIView.class]) {
        UIView *cur = ((UIView *)target).superview;
        int guard = 0;
        while (cur && guard < 6) {
            guard++;
            if ([cur isKindOfClass:UIControl.class] && ((UIControl *)cur).isEnabled) {
                [(UIControl *)cur sendActionsForControlEvents:UIControlEventTouchUpInside];
                if (outMethod) *outMethod = @"ancestor.UIControl.sendActions";
                return YES;
            }
            cur = cur.superview;
        }
    }
    return NO;
}

static UIView *LCDebugExtractTextInputFromTarget(id target, NSDictionary *elDict, UIWindow *win) {
    if (!target) return nil;
    if ([target isKindOfClass:UITextField.class] || [target isKindOfClass:UITextView.class]) {
        return (UIView *)target;
    }
    if ([target isKindOfClass:UISearchBar.class]) {
        return ((UISearchBar *)target).searchTextField;
    }
    if ([target isKindOfClass:UIView.class]) {
        return LCDebugFindTextInputInView((UIView *)target);
    }
    // Non-UIView SwiftUI accessibility node: activate to focus backing text input, or hit-test frame center.
    if ([target respondsToSelector:@selector(accessibilityActivate)]) {
        [(NSObject *)target accessibilityActivate];
    }
    UIView *fr = LCDebugFindFirstResponderInView(win);
    if ([fr isKindOfClass:UITextField.class] || [fr isKindOfClass:UITextView.class]) {
        return fr;
    }
    if ([elDict[@"frame"] isKindOfClass:NSArray.class] && [(NSArray *)elDict[@"frame"] count] == 4) {
        NSArray *f = elDict[@"frame"];
        CGPoint mid = CGPointMake((CGFloat)([f[0] doubleValue] + [f[2] doubleValue] * 0.5),
                                  (CGFloat)([f[1] doubleValue] + [f[3] doubleValue] * 0.5));
        UIView *hit = [win hitTest:mid withEvent:nil];
        UIView *cur = hit;
        while (cur && cur != win) {
            if ([cur isKindOfClass:UITextField.class] || [cur isKindOfClass:UITextView.class]) {
                return cur;
            }
            if ([cur isKindOfClass:UISearchBar.class]) {
                return ((UISearchBar *)cur).searchTextField;
            }
            cur = cur.superview;
        }
        if (hit) {
            return LCDebugFindTextInputInView(hit);
        }
    }
    return nil;
}

static NSDictionary *LCDebugDriveStepResultDict(NSUInteger idx, NSString *action, BOOL ok, NSString *detail) {
    return @{
        @"index": @(idx),
        @"action": action ?: @"",
        @"ok": @(ok),
        @"detail": detail ?: @""
    };
}

- (NSDictionary *)executeSingleDriveStepOnMain:(NSDictionary *)step stepIndex:(NSUInteger)stepIdx {
    NSString *action = [[step[@"action"] isKindOfClass:NSString.class] ? step[@"action"] : @"" lowercaseString];
    UIWindow *win = LCActiveGuestWindow();
    if (!win) {
        return LCDebugDriveStepResultDict(stepIdx, action, NO, @"No visible guest window");
    }

    if ([action isEqualToString:@"tap"]) {
        NSMutableArray *targets = [NSMutableArray array];
        NSArray<NSDictionary *> *elements = LCDebugCollectAccessibleElements(win, targets);
        NSDictionary *elDict = nil;
        id target = LCDebugResolveDriveTarget(step, elements, targets, &elDict);
        if (!target) {
            return LCDebugDriveStepResultDict(stepIdx, @"tap", NO, @"Target element not found");
        }
        NSString *methodUsed = nil;
        BOOL tapped = LCDebugTriggerTapOnTarget(target, &methodUsed);
        NSString *elLabel = [elDict[@"label"] isKindOfClass:NSString.class] ? elDict[@"label"] : @"";
        if (!tapped) {
            NSString *msg = elLabel.length > 0
                ? [NSString stringWithFormat:@"Element '%@' could not be activated", elLabel]
                : @"Element could not be activated";
            return LCDebugDriveStepResultDict(stepIdx, @"tap", NO, msg);
        }
        NSString *detail = elLabel.length > 0
            ? [NSString stringWithFormat:@"%@ (%@)", methodUsed ?: @"tap", elLabel]
            : (methodUsed ?: @"tap");
        return LCDebugDriveStepResultDict(stepIdx, @"tap", YES, detail);
    }

    if ([action isEqualToString:@"tap_xy"]) {
        id rawX = step[@"x"];
        id rawY = step[@"y"];
        if (![rawX isKindOfClass:NSNumber.class] || ![rawY isKindOfClass:NSNumber.class]) {
            return LCDebugDriveStepResultDict(stepIdx, @"tap_xy", NO, @"Missing numeric 'x' and 'y' coordinates");
        }
        double x = ((NSNumber *)rawX).doubleValue;
        double y = ((NSNumber *)rawY).doubleValue;
        if (isnan(x) || isinf(x) || isnan(y) || isinf(y)) {
            return LCDebugDriveStepResultDict(stepIdx, @"tap_xy", NO, @"Coordinates 'x' and 'y' must be finite numbers");
        }
        CGRect bounds = win.bounds;
        if (x < 0.0 || x > (double)bounds.size.width || y < 0.0 || y > (double)bounds.size.height) {
            return LCDebugDriveStepResultDict(stepIdx, @"tap_xy", NO,
                [NSString stringWithFormat:@"Point (%.1f, %.1f) is outside window bounds (%.0fx%.0f)",
                 x, y, (double)bounds.size.width, (double)bounds.size.height]);
        }
        CGPoint pt = CGPointMake((CGFloat)x, (CGFloat)y);
        UIView *hit = [win hitTest:pt withEvent:nil];
        UIView *cur = hit;
        while (cur && cur != win) {
            if (!LCDebugIsInternalDebugClass(cur.class)) {
                BOOL isCandidate = [cur isKindOfClass:UIControl.class] ||
                                   [cur isKindOfClass:UITextField.class] ||
                                   [cur isKindOfClass:UITextView.class] ||
                                   [cur isKindOfClass:UISearchBar.class] ||
                                   [cur isKindOfClass:UITableViewCell.class] ||
                                   [cur isKindOfClass:UICollectionViewCell.class] ||
                                   cur.isAccessibilityElement;
                if (!isCandidate) {
                    for (UIGestureRecognizer *gr in cur.gestureRecognizers) {
                        if ([gr isKindOfClass:UITapGestureRecognizer.class] && gr.isEnabled) {
                            isCandidate = YES;
                            break;
                        }
                    }
                }
                if (isCandidate) {
                    NSString *methodUsed = nil;
                    if (LCDebugTriggerTapOnTarget(cur, &methodUsed)) {
                        NSString *clsName = NSStringFromClass(cur.class) ?: @"UIView";
                        NSString *lbl = LCDebugNormalizeText(cur.accessibilityLabel);
                        if (lbl.length == 0 && [cur isKindOfClass:UIButton.class]) {
                            UIButton *btn = (UIButton *)cur;
                            lbl = LCDebugNormalizeText(btn.currentTitle ?: btn.titleLabel.text);
                        }
                        NSString *detail = lbl.length > 0
                            ? [NSString stringWithFormat:@"%@ on %@ ('%@') at (%.0f, %.0f)", methodUsed ?: @"tap", clsName, lbl, x, y]
                            : [NSString stringWithFormat:@"%@ on %@ at (%.0f, %.0f)", methodUsed ?: @"tap", clsName, x, y];
                        return LCDebugDriveStepResultDict(stepIdx, @"tap_xy", YES, detail);
                    }
                }
            }
            cur = cur.superview;
        }

        NSMutableArray *targets = [NSMutableArray array];
        NSArray<NSDictionary *> *elements = LCDebugCollectAccessibleElements(win, targets);
        NSMutableArray<NSDictionary *> *hits = [NSMutableArray array];
        for (NSUInteger i = 0; i < elements.count && i < targets.count; i++) {
            NSDictionary *el = elements[i];
            NSArray *f = el[@"frame"];
            if (![f isKindOfClass:NSArray.class] || f.count < 4) continue;
            double fx = [f[0] doubleValue];
            double fy = [f[1] doubleValue];
            double fw = [f[2] doubleValue];
            double fh = [f[3] doubleValue];
            if (fw <= 0.0 || fh <= 0.0) continue;
            if (x >= fx && x <= fx + fw && y >= fy && y <= fy + fh) {
                [hits addObject:@{
                    @"idx": @(i),
                    @"area": @(fw * fh),
                    @"interactive": el[@"interactive"] ?: @NO
                }];
            }
        }
        [hits sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double areaA = [a[@"area"] doubleValue];
            double areaB = [b[@"area"] doubleValue];
            if (fabs(areaA - areaB) > 0.5) {
                return areaA < areaB ? NSOrderedAscending : NSOrderedDescending;
            }
            BOOL intA = [a[@"interactive"] boolValue];
            BOOL intB = [b[@"interactive"] boolValue];
            if (intA != intB) {
                return intA ? NSOrderedAscending : NSOrderedDescending;
            }
            return NSOrderedSame;
        }];
        for (NSDictionary *entry in hits) {
            NSUInteger i = [entry[@"idx"] unsignedIntegerValue];
            if (i >= targets.count || i >= elements.count) continue;
            id target = targets[i];
            NSString *methodUsed = nil;
            if (LCDebugTriggerTapOnTarget(target, &methodUsed)) {
                NSString *clsName = NSStringFromClass([target class]) ?: @"element";
                NSString *lbl = [elements[i][@"label"] isKindOfClass:NSString.class] ? elements[i][@"label"] : @"";
                NSString *detail = lbl.length > 0
                    ? [NSString stringWithFormat:@"%@ on %@ ('%@') at (%.0f, %.0f)", methodUsed ?: @"tap", clsName, lbl, x, y]
                    : [NSString stringWithFormat:@"%@ on %@ at (%.0f, %.0f)", methodUsed ?: @"tap", clsName, x, y];
                return LCDebugDriveStepResultDict(stepIdx, @"tap_xy", YES, detail);
            }
        }
        return LCDebugDriveStepResultDict(stepIdx, @"tap_xy", NO,
            [NSString stringWithFormat:@"No tappable element at (%.1f, %.1f)", x, y]);
    }

    if ([action isEqualToString:@"enter"]) {
        UIView *fr = nil;
        BOOL hasSelector = (step[@"index"] != nil && step[@"index"] != NSNull.null) ||
                           ([step[@"label"] isKindOfClass:NSString.class] && ((NSString *)step[@"label"]).length > 0);
        if (hasSelector) {
            NSMutableArray *targets = [NSMutableArray array];
            NSArray<NSDictionary *> *elements = LCDebugCollectAccessibleElements(win, targets);
            NSDictionary *elDict = nil;
            id target = LCDebugResolveDriveTarget(step, elements, targets, &elDict);
            if (!target) {
                return LCDebugDriveStepResultDict(stepIdx, @"enter", NO, @"Target text input not found");
            }
            fr = LCDebugExtractTextInputFromTarget(target, elDict, win);
        } else {
            fr = LCDebugFindFirstResponderInView(win);
            if ([fr isKindOfClass:UISearchBar.class]) {
                fr = ((UISearchBar *)fr).searchTextField;
            }
        }
        if ([fr isKindOfClass:UITextField.class]) {
            UITextField *tf = (UITextField *)fr;
            UISearchBar *searchBar = nil;
            UIView *cur = tf.superview;
            while (cur && cur != win) {
                if ([cur isKindOfClass:UISearchBar.class]) {
                    searchBar = (UISearchBar *)cur;
                    break;
                }
                cur = cur.superview;
            }
            if (searchBar && [searchBar.delegate respondsToSelector:@selector(searchBarSearchButtonClicked:)]) {
                [searchBar.delegate searchBarSearchButtonClicked:searchBar];
                return LCDebugDriveStepResultDict(stepIdx, @"enter", YES, @"UISearchBarDelegate.searchBarSearchButtonClicked");
            }
            if ([tf.delegate respondsToSelector:@selector(textFieldShouldReturn:)]) {
                BOOL shouldReturn = [tf.delegate textFieldShouldReturn:tf];
                if (shouldReturn) {
                    [tf sendActionsForControlEvents:UIControlEventEditingDidEndOnExit];
                    [tf resignFirstResponder];
                    return LCDebugDriveStepResultDict(stepIdx, @"enter", YES, @"textFieldShouldReturn (YES)");
                }
                return LCDebugDriveStepResultDict(stepIdx, @"enter", YES, @"textFieldShouldReturn (NO)");
            }
            [tf sendActionsForControlEvents:UIControlEventEditingDidEndOnExit];
            [tf resignFirstResponder];
            return LCDebugDriveStepResultDict(stepIdx, @"enter", YES, @"UITextField.editingDidEndOnExit");
        }
        if ([fr isKindOfClass:UITextView.class]) {
            UITextView *tv = (UITextView *)fr;
            if (!tv.isEditable) {
                return LCDebugDriveStepResultDict(stepIdx, @"enter", NO, @"Resolved UITextView is not editable");
            }
            [tv insertText:@"\n"];
            if ([tv.delegate respondsToSelector:@selector(textViewDidChange:)]) {
                [tv.delegate textViewDidChange:tv];
            }
            [NSNotificationCenter.defaultCenter postNotificationName:UITextViewTextDidChangeNotification object:tv];
            return LCDebugDriveStepResultDict(stepIdx, @"enter", YES, @"Inserted newline into UITextView");
        }
        NSString *msg = hasSelector ? @"Resolved view is not an editable text input" : @"No focused UITextField or UITextView found";
        return LCDebugDriveStepResultDict(stepIdx, @"enter", NO, msg);
    }

    if ([action isEqualToString:@"type"]) {
        NSString *text = [step[@"text"] isKindOfClass:NSString.class] ? step[@"text"] : nil;
        if (!text) {
            return LCDebugDriveStepResultDict(stepIdx, @"type", NO, @"Missing 'text' string");
        }
        UIView *inputView = nil;
        if ((step[@"index"] != nil && step[@"index"] != NSNull.null) || [step[@"label"] isKindOfClass:NSString.class]) {
            NSMutableArray *targets = [NSMutableArray array];
            NSArray<NSDictionary *> *elements = LCDebugCollectAccessibleElements(win, targets);
            NSDictionary *elDict = nil;
            id target = LCDebugResolveDriveTarget(step, elements, targets, &elDict);
            if (!target) {
                return LCDebugDriveStepResultDict(stepIdx, @"type", NO, @"Target text input not found");
            }
            inputView = LCDebugExtractTextInputFromTarget(target, elDict, win);
        } else {
            UIView *fr = LCDebugFindFirstResponderInView(win);
            if ([fr isKindOfClass:UITextField.class] || [fr isKindOfClass:UITextView.class]) {
                inputView = fr;
            } else {
                inputView = LCDebugFindTextInputInView(win);
            }
        }

        if (!inputView) {
            return LCDebugDriveStepResultDict(stepIdx, @"type", NO, @"No editable UITextField or UITextView found");
        }
        BOOL clearFirst = [step[@"clear"] isKindOfClass:NSNumber.class] && ((NSNumber *)step[@"clear"]).boolValue;
        [inputView becomeFirstResponder];
        if ([inputView isKindOfClass:UITextField.class]) {
            UITextField *tf = (UITextField *)inputView;
            if (clearFirst) tf.text = @"";
            NSString *before = tf.text ?: @"";
            [tf insertText:text];
            if (text.length > 0 && [(tf.text ?: @"") isEqualToString:before]) {
                tf.text = [before stringByAppendingString:text];
            }
            [tf sendActionsForControlEvents:UIControlEventEditingChanged];
            [NSNotificationCenter.defaultCenter postNotificationName:UITextFieldTextDidChangeNotification object:tf];
            return LCDebugDriveStepResultDict(stepIdx, @"type", YES, [NSString stringWithFormat:@"Typed %lu chars into UITextField", (unsigned long)text.length]);
        }
        if ([inputView isKindOfClass:UITextView.class]) {
            UITextView *tv = (UITextView *)inputView;
            if (clearFirst) tv.text = @"";
            NSString *before = tv.text ?: @"";
            [tv insertText:text];
            if (text.length > 0 && [(tv.text ?: @"") isEqualToString:before]) {
                tv.text = [before stringByAppendingString:text];
                if ([tv.delegate respondsToSelector:@selector(textViewDidChange:)]) {
                    [tv.delegate textViewDidChange:tv];
                }
                [NSNotificationCenter.defaultCenter postNotificationName:UITextViewTextDidChangeNotification object:tv];
            }
            return LCDebugDriveStepResultDict(stepIdx, @"type", YES, [NSString stringWithFormat:@"Typed %lu chars into UITextView", (unsigned long)text.length]);
        }
        return LCDebugDriveStepResultDict(stepIdx, @"type", NO, @"Resolved view is not editable");
    }

    if ([action isEqualToString:@"scroll"]) {
        NSString *dir = [[step[@"direction"] isKindOfClass:NSString.class] ? step[@"direction"] : @"down" lowercaseString];
        if (!([dir isEqualToString:@"up"] || [dir isEqualToString:@"down"] || [dir isEqualToString:@"left"] || [dir isEqualToString:@"right"])) {
            return LCDebugDriveStepResultDict(stepIdx, @"scroll", NO, @"Invalid direction (expected up|down|left|right)");
        }
        BOOL horiz = ([dir isEqualToString:@"left"] || [dir isEqualToString:@"right"]);
        UIScrollView *sv = nil;

        if (step[@"index"] != nil || [step[@"label"] isKindOfClass:NSString.class]) {
            NSMutableArray *targets = [NSMutableArray array];
            NSArray<NSDictionary *> *elements = LCDebugCollectAccessibleElements(win, targets);
            id target = LCDebugResolveDriveTarget(step, elements, targets, nil);
            if ([target isKindOfClass:UIScrollView.class]) {
                sv = (UIScrollView *)target;
            } else if ([target isKindOfClass:UIView.class]) {
                UIView *cur = ((UIView *)target).superview;
                while (cur) {
                    if ([cur isKindOfClass:UIScrollView.class]) { sv = (UIScrollView *)cur; break; }
                    cur = cur.superview;
                }
                if (!sv) {
                    NSMutableArray<UIScrollView *> *nested = [NSMutableArray array];
                    LCDebugFindScrollViewsInView((UIView *)target, win, nested);
                    sv = nested.firstObject;
                }
            }
        }
        if (!sv) {
            NSMutableArray<UIScrollView *> *candidates = [NSMutableArray array];
            LCDebugFindScrollViewsInView(win, win, candidates);
            CGFloat bestArea = -1.0;
            for (UIScrollView *c in candidates) {
                BOOL axisMatch = horiz
                    ? (c.contentSize.width > c.bounds.size.width + 1.0)
                    : (c.contentSize.height > c.bounds.size.height + 1.0);
                CGFloat area = c.bounds.size.width * c.bounds.size.height + (axisMatch ? 1e9 : 0.0);
                if (area > bestArea) {
                    bestArea = area;
                    sv = c;
                }
            }
        }
        if (!sv) {
            return LCDebugDriveStepResultDict(stepIdx, @"scroll", NO, @"No visible UIScrollView found");
        }

        UIEdgeInsets inset = sv.adjustedContentInset;
        CGFloat minX = -inset.left;
        CGFloat maxX = MAX(minX, sv.contentSize.width - sv.bounds.size.width + inset.right);
        CGFloat minY = -inset.top;
        CGFloat maxY = MAX(minY, sv.contentSize.height - sv.bounds.size.height + inset.bottom);
        CGPoint offset = sv.contentOffset;
        if ([dir isEqualToString:@"down"]) {
            offset.y = MIN(maxY, offset.y + sv.bounds.size.height * 0.7);
        } else if ([dir isEqualToString:@"up"]) {
            offset.y = MAX(minY, offset.y - sv.bounds.size.height * 0.7);
        } else if ([dir isEqualToString:@"right"]) {
            offset.x = MIN(maxX, offset.x + sv.bounds.size.width * 0.7);
        } else if ([dir isEqualToString:@"left"]) {
            offset.x = MAX(minX, offset.x - sv.bounds.size.width * 0.7);
        }
        [sv setContentOffset:offset animated:YES];
        return LCDebugDriveStepResultDict(stepIdx, @"scroll", YES, [NSString stringWithFormat:@"Scrolled %@ to (%.0f, %.0f)", dir, round(offset.x), round(offset.y)]);
    }

    if ([action isEqualToString:@"back"]) {
        UIViewController *topVC = LCDebugTopmostViewController(win.rootViewController);
        UINavigationController *nav = [topVC isKindOfClass:UINavigationController.class]
            ? (UINavigationController *)topVC
            : topVC.navigationController;
        if (nav && nav.viewControllers.count > 1) {
            [nav popViewControllerAnimated:YES];
            return LCDebugDriveStepResultDict(stepIdx, @"back", YES, @"popViewController");
        }
        if (topVC.presentingViewController) {
            [topVC dismissViewControllerAnimated:YES completion:nil];
            return LCDebugDriveStepResultDict(stepIdx, @"back", YES, @"dismissViewController");
        }
        NSMutableArray *targets = [NSMutableArray array];
        NSArray<NSDictionary *> *elements = LCDebugCollectAccessibleElements(win, targets);
        for (NSString *fallbackLabel in @[@"Back", @"Close", @"Dismiss"]) {
            id target = LCDebugResolveDriveTarget(@{ @"label": fallbackLabel }, elements, targets, nil);
            NSString *methodUsed = nil;
            if (target && LCDebugTriggerTapOnTarget(target, &methodUsed)) {
                return LCDebugDriveStepResultDict(stepIdx, @"back", YES, methodUsed ?: @"accessibilityBack");
            }
        }
        return LCDebugDriveStepResultDict(stepIdx, @"back", NO, @"No navigation stack or modal to go back from");
    }

    return LCDebugDriveStepResultDict(stepIdx, action, NO, @"Unsupported action (expected tap|tap_xy|scroll|type|enter|back|wait)");
}

- (NSDictionary *)executeDriveSteps:(NSArray<NSDictionary *> *)steps {
    LCDebugEnableAccessibilityBestEffortOnce();
    NSMutableArray<NSDictionary *> *results = [NSMutableArray arrayWithCapacity:steps.count];
    BOOL allOK = YES;

    for (NSUInteger i = 0; i < steps.count && i < 25; i++) {
        id rawStep = steps[i];
        if (![rawStep isKindOfClass:NSDictionary.class]) {
            [results addObject:LCDebugDriveStepResultDict(i, @"", NO, @"Step must be a JSON object")];
            allOK = NO;
            break;
        }
        NSDictionary *step = (NSDictionary *)rawStep;
        NSString *action = [[step[@"action"] isKindOfClass:NSString.class] ? step[@"action"] : @"" lowercaseString];
        if ([action isEqualToString:@"wait"]) {
            NSInteger ms = [step[@"ms"] isKindOfClass:NSNumber.class] ? [step[@"ms"] integerValue] : 300;
            ms = MAX(0, MIN(5000, ms));
            if (ms > 0 && !NSThread.isMainThread) {
                usleep((useconds_t)ms * 1000U);
            }
            [results addObject:LCDebugDriveStepResultDict(i, @"wait", YES, [NSString stringWithFormat:@"Waited %ldms", (long)ms])];
            continue;
        }

        NSDictionary *stepResult = nil;
        if (NSThread.isMainThread) {
            stepResult = [self executeSingleDriveStepOnMain:step stepIndex:i];
        } else {
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSDictionary *captured = nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                captured = [self executeSingleDriveStepOnMain:step stepIndex:i];
                dispatch_semaphore_signal(sem);
            });
            if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC))) != 0) {
                stepResult = LCDebugDriveStepResultDict(i, action, NO, @"Timed out waiting for guest main thread (3.0s)");
            } else {
                stepResult = captured ?: LCDebugDriveStepResultDict(i, action, NO, @"Step execution failed");
            }
        }
        [results addObject:stepResult];
        if (![stepResult[@"ok"] boolValue]) {
            allOK = NO;
            break;
        }
    }

    NSArray<NSDictionary *> *finalElements = @[];
    BOOL keyboardVisible = NO;
    if (NSThread.isMainThread) {
        UIWindow *win = LCActiveGuestWindow();
        finalElements = LCDebugCollectAccessibleElements(win, nil);
        keyboardVisible = LCDebugIsKeyboardVisible(win);
    } else {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block NSArray<NSDictionary *> *capturedElems = nil;
        __block BOOL capturedKB = NO;
        dispatch_async(dispatch_get_main_queue(), ^{
            UIWindow *win = LCActiveGuestWindow();
            capturedElems = LCDebugCollectAccessibleElements(win, nil);
            capturedKB = LCDebugIsKeyboardVisible(win);
            dispatch_semaphore_signal(sem);
        });
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC))) == 0) {
            if (capturedElems) {
                finalElements = capturedElems;
            }
            keyboardVisible = capturedKB;
        }
    }

    return @{
        @"ok": @(allOK),
        @"results": results,
        @"elements": finalElements,
        @"keyboardVisible": @(keyboardVisible)
    };
}

- (NSDictionary *)captureTestEvents {
    const char *pathEnv = getenv("LC_TEST_EVENTS");
    if (!pathEnv || pathEnv[0] == '\0') {
        pathEnv = getenv("OSW_TEST_EVENTS");
    }
    if (!pathEnv || pathEnv[0] == '\0') {
        return @{ @"ok": @YES, @"available": @NO, @"events": @[] };
    }
    NSString *path = @(pathEnv);
    if (![NSFileManager.defaultManager isReadableFileAtPath:path]) {
        return @{ @"ok": @YES, @"available": @NO, @"events": @[] };
    }
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) {
        return @{ @"ok": @YES, @"available": @NO, @"events": @[] };
    }
    NSUInteger maxRead = 2 * 1024 * 1024;
    NSData *slice = data.length > maxRead
        ? [data subdataWithRange:NSMakeRange(data.length - maxRead, maxRead)]
        : data;
    NSString *raw = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding]
        ?: [[NSString alloc] initWithData:slice encoding:NSISOLatin1StringEncoding]
        ?: @"";
    NSMutableArray<NSDictionary *> *events = [NSMutableArray array];
    NSArray<NSString *> *lines = [raw componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    for (NSString *line in lines) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (trimmed.length == 0) continue;
        NSData *lineData = [trimmed dataUsingEncoding:NSUTF8StringEncoding];
        if (!lineData) continue;
        id parsed = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        if ([parsed isKindOfClass:NSDictionary.class]) {
            [events addObject:LCSanitizeJSONValue(parsed)];
            if (events.count >= 2000) break;
        }
    }
    return @{
        @"ok": @YES,
        @"available": @YES,
        @"events": events
    };
}

- (NSArray *)captureLoadedDylibs {
    return [LCDebugRuntimeInspector captureLoadedDylibs];
}

- (NSDictionary *)captureFridaAndLLDBInfo {
    BOOL hasFrida = NO;
    uint32_t count = LCDebugImageCount();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = LCDebugImageName(i);
        if (name && (strstr(name, "FridaGadget") || strstr(name, "frida"))) {
            hasFrida = YES;
            break;
        }
    }
    NSString *bundleId = NSBundle.mainBundle.bundleIdentifier ?: @"com.example.app";
    return @{
        @"pid": @(getpid()),
        @"bundleId": bundleId,
        @"executablePath": NSBundle.mainBundle.executablePath ?: @"",
        @"bundlePath": NSBundle.mainBundle.bundlePath ?: @"",
        @"isJIT": @(self.lastJITState),
        @"fridaGadgetLoaded": @(hasFrida),
        @"nativeAgentActive": @YES,
        @"fridaAttachCmd": [NSString stringWithFormat:@"frida -U -p %d", getpid()],
        @"fridaGadgetTip": @"Console, OSLog, Network, UI/Events, Hierarchy, ObjC, and Sandbox work 100% JIT-less. Attach JIT only if you need LLDB breakpoints, emulators, or inline Frida Interceptor hooks.",
        @"lldbCmd": [NSString stringWithFormat:@"process attach --pid %d", getpid()]
    };
}

// MARK: - In-App Liquid Glass Floating Debug Overlay

- (void)observeScenesForOverlay {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(handleSceneOrWindowActivated:) name:UISceneDidActivateNotification object:nil];
    [nc addObserver:self selector:@selector(handleSceneOrWindowActivated:) name:UIWindowDidBecomeKeyNotification object:nil];
}

- (void)handleSceneOrWindowActivated:(NSNotification *)note {
    if (!self.shouldShowInAppOverlay) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self attachOverlayWindowIfNeeded];
    });
}

- (void)attachOverlayWindowIfNeeded {
    if (!self.shouldShowInAppOverlay) return;
    UIWindowScene *scene = LCActiveForegroundWindowScene();
    if (!scene) return;

    if (self.overlayWindow) {
        if (self.overlayWindow.windowScene != scene) {
            self.overlayWindow.windowScene = scene;
            self.overlayWindow.frame = scene.effectiveGeometry.coordinateSpace.bounds;
        }
        self.overlayWindow.hidden = NO;
        [self updateSamplingTimersState];
        return;
    }

    LCDebugOverlayWindow *win = [[LCDebugOverlayWindow alloc] initWithWindowScene:scene];
    win.frame = scene.effectiveGeometry.coordinateSpace.bounds;
    win.windowLevel = UIWindowLevelAlert + 50;
    win.backgroundColor = UIColor.clearColor;

    LCDebugOverlayRootViewController *rootVC = [[LCDebugOverlayRootViewController alloc] init];
    rootVC.view.backgroundColor = UIColor.clearColor;

    UIView *pillContainer = [[UIView alloc] initWithFrame:CGRectMake(16, 62, 168, 34)];
    pillContainer.layer.cornerRadius = 17;
    pillContainer.layer.cornerCurve = kCACornerCurveContinuous;
    pillContainer.clipsToBounds = YES;
    pillContainer.layer.borderColor = [UIColor.systemCyanColor colorWithAlphaComponent:0.55].CGColor;
    pillContainer.layer.borderWidth = 1.0;

    UIVisualEffect *effect = nil;
    Class glassClass = NSClassFromString(@"UIGlassEffect");
    if (glassClass) {
        effect = [[glassClass alloc] init];
    }
    if (!effect) {
        effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
    }
    UIVisualEffectView *blurView = [[UIVisualEffectView alloc] initWithEffect:effect];
    blurView.frame = pillContainer.bounds;
    blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [pillContainer addSubview:blurView];

    UILabel *lbl = [[UILabel alloc] initWithFrame:pillContainer.bounds];
    lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    lbl.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption2] scaledFontForFont:[UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightSemibold]];
    lbl.adjustsFontForContentSizeCategory = YES;
    lbl.adjustsFontSizeToFitWidth = YES;
    lbl.minimumScaleFactor = 0.75;
    lbl.textColor = UIColor.labelColor;
    lbl.textAlignment = NSTextAlignmentCenter;
    lbl.text = @"DBG Ready";
    [blurView.contentView addSubview:lbl];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleOverlayPillPan:)];
    [pillContainer addGestureRecognizer:pan];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleOverlayPillTap)];
    [pillContainer addGestureRecognizer:tap];

    [rootVC.view addSubview:pillContainer];
    rootVC.pillContainer = pillContainer;
    win.rootViewController = rootVC;
    win.pillContainer = pillContainer;
    win.statusLabel = lbl;
    win.hidden = NO;
    self.overlayWindow = win;
    [rootVC clampPillToSafeArea];
    [self updateSamplingTimersState];
}

- (void)handleOverlayPillPan:(UIPanGestureRecognizer *)pan {
    UIView *pill = self.overlayWindow.pillContainer;
    LCDebugOverlayRootViewController *rootVC = [self.overlayWindow.rootViewController isKindOfClass:LCDebugOverlayRootViewController.class]
        ? (LCDebugOverlayRootViewController *)self.overlayWindow.rootViewController
        : nil;
    UIView *host = rootVC.view;
    if (!pill || !host) return;
    CGPoint t = [pan translationInView:host];
    pill.center = CGPointMake(pill.center.x + t.x, pill.center.y + t.y);
    [rootVC clampPillToSafeArea];
    [pan setTranslation:CGPointZero inView:host];
}

- (void)handleOverlayPillTap {
    if (!self.overlayWindow || self.overlayWindow.rootViewController.presentedViewController != nil) return;
    LCDebugInAppDrawerViewController *drawer = [[LCDebugInAppDrawerViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:drawer];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    if (nav.sheetPresentationController) {
        nav.sheetPresentationController.detents = @[
            UISheetPresentationControllerDetent.mediumDetent,
            UISheetPresentationControllerDetent.largeDetent
        ];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
    [self.overlayWindow.rootViewController presentViewController:nav animated:YES completion:nil];
}

@end

// MARK: - Public Entry Point

__attribute__((visibility("default")))
void LCDebugAgentInitIfNeeded(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        BOOL shouldEnable = NO;
        const char *envDebug = getenv("LC_DEBUG_MODE");
        if (envDebug && envDebug[0] == '1') {
            shouldEnable = YES;
        }
        if (!shouldEnable && [NSUserDefaults respondsToSelector:@selector(guestAppInfo)]) {
            NSDictionary *appInfo = [NSUserDefaults guestAppInfo];
            shouldEnable = [appInfo[@"LCDebugModeEnabled"] boolValue];
        }
        if ([NSUserDefaults respondsToSelector:@selector(lcSharedDefaults)]) {
            NSUserDefaults *shared = [NSUserDefaults lcSharedDefaults];
            NSString *pendingBundleId = [shared stringForKey:@"LCDebugPendingBundleID"];
            NSString *pendingRelPath = [shared stringForKey:@"LCDebugPendingRelativePath"];
            if (pendingBundleId.length > 0 || pendingRelPath.length > 0) {
                NSString *currentBundleId = NSBundle.mainBundle.bundleIdentifier;
                NSString *guestId = [NSUserDefaults respondsToSelector:@selector(lcGuestAppId)] ? [NSUserDefaults lcGuestAppId] : nil;
                NSString *relPath = NSBundle.mainBundle.bundlePath.lastPathComponent;
                BOOL matched = NO;
                if (pendingRelPath.length > 0 && relPath.length > 0 && [pendingRelPath isEqualToString:relPath]) {
                    matched = YES;
                } else if (pendingBundleId.length > 0 &&
                           ((currentBundleId.length > 0 && [pendingBundleId isEqualToString:currentBundleId]) ||
                            (guestId.length > 0 && [pendingBundleId isEqualToString:guestId]))) {
                    matched = YES;
                }
                if (matched) {
                    shouldEnable = YES;
                    [shared removeObjectForKey:@"LCDebugPendingBundleID"];
                    [shared removeObjectForKey:@"LCDebugPendingRelativePath"];
                }
            } else {
                if ([shared objectForKey:@"LCDebugPendingBundleID"] != nil) {
                    [shared removeObjectForKey:@"LCDebugPendingBundleID"];
                }
                if ([shared objectForKey:@"LCDebugPendingRelativePath"] != nil) {
                    [shared removeObjectForKey:@"LCDebugPendingRelativePath"];
                }
            }
        }
        if (!shouldEnable) {
            return;
        }

        uint32_t (**pCount)(void) = (uint32_t (**)(void))dlsym(RTLD_DEFAULT, "orig_dyld_image_count");
        const char *(**pName)(uint32_t) = (const char *(**)(uint32_t))dlsym(RTLD_DEFAULT, "orig_dyld_get_image_name");
        const struct mach_header *(**pHdr)(uint32_t) = (const struct mach_header *(**)(uint32_t))dlsym(RTLD_DEFAULT, "orig_dyld_get_image_header");
        if (pCount && *pCount) g_orig_dyld_image_count = *pCount;
        if (pName && *pName) g_orig_dyld_get_image_name = *pName;
        if (pHdr && *pHdr) g_orig_dyld_get_image_header = *pHdr;

        [LCDebugServer.shared start];
    });
}
