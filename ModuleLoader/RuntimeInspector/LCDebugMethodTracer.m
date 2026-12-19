//
//  LCDebugMethodTracer.m
//  ModuleLoader
//
//  100% JIT-less, read-only Objective-C method call tracer for LiveContainer Debug Agent.
//

@import Foundation;

#import "LCDebugMethodTracer.h"
#import "LCDebugObjectRegistry.h"
#import "../NetworkEngine/LCDebugNetworkTypes.h"

#include <execinfo.h>
#include <mach/mach.h>
#include <objc/runtime.h>
#include <pthread.h>
#include <stdatomic.h>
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

static NSString *const kLCDebugMethodTracerErrorDomain = @"LCDebugMethodTracerErrorDomain";
static const NSUInteger kLCDebugMaxActiveTraces = 16;
static const NSUInteger kLCDebugMaxTraceEvents = 250;
static const NSUInteger kLCDebugMaxFormattedValueLength = 120;
static const uint32_t kLCDebugDefaultMaxCallsPerSecond = 60;
static const double kLCDebugRetireGraceSeconds = 0.15;
enum { kLCDebugMaxExplicitArgs = 4 };

static _Thread_local BOOL gLCTracerSuppressFormat = NO;
static _Thread_local int gLCTracerDepth = 0;

// MARK: - Type Encoding Parser

typedef NS_ENUM(NSInteger, LCTraceArgKind) {
    LCTraceArgKindUnsupported = 0,
    LCTraceArgKindVoid,
    LCTraceArgKindObject,
    LCTraceArgKindClass,
    LCTraceArgKindSelector,
    LCTraceArgKindCString,
    LCTraceArgKindPointer,
    LCTraceArgKindBool,
    LCTraceArgKindChar,
    LCTraceArgKindUChar,
    LCTraceArgKindShort,
    LCTraceArgKindUShort,
    LCTraceArgKindInt,
    LCTraceArgKindUInt,
    LCTraceArgKindInt64,
    LCTraceArgKindUInt64
};

typedef struct {
    LCTraceArgKind returnKind;
    NSUInteger explicitArgCount;
    LCTraceArgKind argKinds[kLCDebugMaxExplicitArgs];
} LCTraceParsedSignature;

static const char *LCTSkipDigitsAndQualifiers(const char *p) {
    while (*p != '\0') {
        char c = *p;
        if ((c >= '0' && c <= '9') ||
            c == 'r' || c == 'n' || c == 'N' || c == 'o' || c == 'O' || c == 'R' || c == 'V' || c == 'A') {
            p++;
        } else {
            break;
        }
    }
    return p;
}

static const char *LCTSkipCompoundType(const char *p, char openCh, char closeCh) {
    int depth = 0;
    while (*p != '\0') {
        if (*p == openCh) {
            depth++;
        } else if (*p == closeCh) {
            depth--;
            if (depth <= 0) {
                return p + 1;
            }
        }
        p++;
    }
    return p;
}

static const char *LCTSkipSingleEncodedType(const char *p) {
    p = LCTSkipDigitsAndQualifiers(p);
    char c = *p;
    if (c == '\0') return p;
    switch (c) {
        case '{': return LCTSkipCompoundType(p, '{', '}');
        case '(': return LCTSkipCompoundType(p, '(', ')');
        case '[': return LCTSkipCompoundType(p, '[', ']');
        case '^': return LCTSkipSingleEncodedType(p + 1);
        case '@':
            p++;
            if (*p == '?') {
                p++;
            } else if (*p == '"') {
                p++;
                while (*p != '\0' && *p != '"') p++;
                if (*p == '"') p++;
            }
            return p;
        case 'b':
            p++;
            while (*p >= '0' && *p <= '9') p++;
            return p;
        default:
            return p + 1;
    }
}

static LCTraceArgKind LCTParseOneToken(const char **cursor) {
    const char *p = LCTSkipDigitsAndQualifiers(*cursor);
    char c = *p;
    if (c == '\0') {
        *cursor = p;
        return LCTraceArgKindUnsupported;
    }

    LCTraceArgKind kind = LCTraceArgKindUnsupported;
    switch (c) {
        case 'v': kind = LCTraceArgKindVoid; p++; break;
        case '@':
            kind = LCTraceArgKindObject;
            p = LCTSkipSingleEncodedType(p);
            break;
        case '#': kind = LCTraceArgKindClass; p++; break;
        case ':': kind = LCTraceArgKindSelector; p++; break;
        case '*': kind = LCTraceArgKindCString; p++; break;
        case '^':
            kind = LCTraceArgKindPointer;
            p = LCTSkipSingleEncodedType(p);
            break;
        case 'B': kind = LCTraceArgKindBool; p++; break;
        case 'c': kind = LCTraceArgKindChar; p++; break;
        case 'C': kind = LCTraceArgKindUChar; p++; break;
        case 's': kind = LCTraceArgKindShort; p++; break;
        case 'S': kind = LCTraceArgKindUShort; p++; break;
        case 'i': kind = LCTraceArgKindInt; p++; break;
        case 'I': kind = LCTraceArgKindUInt; p++; break;
        case 'l':
        case 'q':
            kind = LCTraceArgKindInt64;
            p++;
            break;
        case 'L':
        case 'Q':
            kind = LCTraceArgKindUInt64;
            p++;
            break;
        case '{':
        case '(':
        case '[':
        case 'f':
        case 'd':
        case 'D':
        case 'b':
        case '?':
        default:
            kind = LCTraceArgKindUnsupported;
            p = LCTSkipSingleEncodedType(p);
            break;
    }
    *cursor = p;
    return kind;
}

static BOOL LCTParseMethodTypeEncoding(const char *encoding, LCTraceParsedSignature *outSig, NSString **outReason) {
    if (!encoding || encoding[0] == '\0') {
        if (outReason) *outReason = @"Method has an empty type encoding.";
        return NO;
    }
    memset(outSig, 0, sizeof(*outSig));
    const char *p = encoding;

    LCTraceArgKind retKind = LCTParseOneToken(&p);
    if (retKind == LCTraceArgKindUnsupported) {
        if (outReason) {
            *outReason = [NSString stringWithFormat:@"Unsupported return type in encoding '%s' (struct/float/double returns are rejected for ABI safety).", encoding];
        }
        return NO;
    }
    outSig->returnKind = retKind;

    // Next two tokens must be implicit self (@/#) and _cmd (:)
    LCTraceArgKind selfKind = LCTParseOneToken(&p);
    LCTraceArgKind cmdKind = LCTParseOneToken(&p);
    if ((selfKind != LCTraceArgKindObject && selfKind != LCTraceArgKindClass) || cmdKind != LCTraceArgKindSelector) {
        if (outReason) {
            *outReason = [NSString stringWithFormat:@"Unexpected implicit self/_cmd encoding in '%s'.", encoding];
        }
        return NO;
    }

    NSUInteger argCount = 0;
    while (YES) {
        p = LCTSkipDigitsAndQualifiers(p);
        if (*p == '\0') break;
        if (argCount >= kLCDebugMaxExplicitArgs) {
            if (outReason) {
                *outReason = [NSString stringWithFormat:@"Method takes more than %lu arguments (encoding '%s').", (unsigned long)kLCDebugMaxExplicitArgs, encoding];
            }
            return NO;
        }
        LCTraceArgKind argKind = LCTParseOneToken(&p);
        if (argKind == LCTraceArgKindUnsupported || argKind == LCTraceArgKindVoid) {
            if (outReason) {
                *outReason = [NSString stringWithFormat:@"Unsupported argument #%lu type in encoding '%s' (struct/float/double args are rejected for ABI safety).", (unsigned long)argCount, encoding];
            }
            return NO;
        }
        outSig->argKinds[argCount] = argKind;
        argCount++;
    }
    outSig->explicitArgCount = argCount;
    return YES;
}

// MARK: - Safe Value & Backtrace Formatting

static NSString *LCTTruncateString(NSString *raw) {
    if (!raw) return @"";
    NSString *cleaned = [[raw stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"]
                         stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    if (cleaned.length > kLCDebugMaxFormattedValueLength) {
        return [[cleaned substringToIndex:kLCDebugMaxFormattedValueLength] stringByAppendingString:@"…"];
    }
    return cleaned;
}

static NSString *LCTFormatSafeCString(uintptr_t rawPtr) {
    if (rawPtr == 0) return @"NULL";
    char buf[129];
    memset(buf, 0, sizeof(buf));
    // Read in small safe chunks via mach_vm_read_overwrite so unreadable pointers never crash.
    size_t copied = 0;
    while (copied < 128) {
        mach_vm_size_t chunkReq = (mach_vm_size_t)MIN((size_t)32, 128 - copied);
        mach_vm_size_t chunkRead = 0;
        kern_return_t kr = mach_vm_read_overwrite(
            mach_task_self(),
            (mach_vm_address_t)(rawPtr + copied),
            chunkReq,
            (mach_vm_address_t)(buf + copied),
            &chunkRead
        );
        if (kr != KERN_SUCCESS || chunkRead == 0) {
            if (copied == 0) {
                return [NSString stringWithFormat:@"<unreadable char* 0x%llx>", (unsigned long long)rawPtr];
            }
            break;
        }
        BOOL foundNul = NO;
        for (size_t i = 0; i < (size_t)chunkRead; i++) {
            if (buf[copied + i] == '\0') {
                foundNul = YES;
                break;
            }
        }
        copied += (size_t)chunkRead;
        if (foundNul) break;
    }
    buf[128] = '\0';
    NSString *str = [[NSString alloc] initWithBytes:buf length:strnlen(buf, 128) encoding:NSUTF8StringEncoding];
    if (!str) {
        return [NSString stringWithFormat:@"<char* 0x%llx>", (unsigned long long)rawPtr];
    }
    return [NSString stringWithFormat:@"\"%@\"", LCTTruncateString(str)];
}

static NSString *LCTFormatSafeObject(uintptr_t rawPtr) {
    if (rawPtr == 0) return @"nil";
    if (!LCDebugIsValidObjCObject((const void *)rawPtr)) {
        return [NSString stringWithFormat:@"<invalid-id 0x%llx>", (unsigned long long)rawPtr];
    }
    @try {
        __unsafe_unretained id obj = (__bridge id)(void *)rawPtr;
        Class cls = object_getClass(obj);
        if (!cls) {
            return [NSString stringWithFormat:@"<id 0x%llx>", (unsigned long long)rawPtr];
        }
        if ([obj isKindOfClass:NSString.class]) {
            return [NSString stringWithFormat:@"@\"%@\"", LCTTruncateString((NSString *)obj)];
        }
        if ([obj isKindOfClass:NSNumber.class]) {
            return [NSString stringWithFormat:@"@(%@)", LCTTruncateString([(NSNumber *)obj stringValue])];
        }
        if ([obj isKindOfClass:NSURL.class]) {
            NSString *abs = ((NSURL *)obj).absoluteString ?: @"";
            return [NSString stringWithFormat:@"<NSURL %@>", LCTTruncateString(abs)];
        }
        if ([obj isKindOfClass:NSData.class]) {
            return [NSString stringWithFormat:@"<NSData %lu bytes>", (unsigned long)((NSData *)obj).length];
        }
        if ([obj isKindOfClass:NSArray.class]) {
            return [NSString stringWithFormat:@"<NSArray count=%lu>", (unsigned long)((NSArray *)obj).count];
        }
        if ([obj isKindOfClass:NSDictionary.class]) {
            return [NSString stringWithFormat:@"<NSDictionary count=%lu>", (unsigned long)((NSDictionary *)obj).count];
        }
        if ([obj isKindOfClass:NSError.class]) {
            NSError *err = (NSError *)obj;
            return [NSString stringWithFormat:@"<NSError %@:%ld>", LCTTruncateString(err.domain ?: @""), (long)err.code];
        }
        return [NSString stringWithFormat:@"<%@: 0x%llx>", NSStringFromClass(cls) ?: @"Object", (unsigned long long)rawPtr];
    } @catch (__unused NSException *ex) {
        return [NSString stringWithFormat:@"<id 0x%llx>", (unsigned long long)rawPtr];
    }
}

static NSString *LCTFormatValue(uintptr_t raw, LCTraceArgKind kind) {
    switch (kind) {
        case LCTraceArgKindVoid:
            return @"void";
        case LCTraceArgKindObject:
            return LCTFormatSafeObject(raw);
        case LCTraceArgKindClass: {
            if (raw == 0) return @"Nil";
            const char *name = class_getName((__bridge Class)(void *)raw);
            return name ? @(name) : [NSString stringWithFormat:@"<Class 0x%llx>", (unsigned long long)raw];
        }
        case LCTraceArgKindSelector: {
            if (raw == 0) return @"NULL";
            const char *sname = sel_getName((SEL)(void *)raw);
            return sname ? [NSString stringWithFormat:@"@selector(%s)", sname] : @"NULL";
        }
        case LCTraceArgKindCString:
            return LCTFormatSafeCString(raw);
        case LCTraceArgKindPointer:
            return raw ? [NSString stringWithFormat:@"0x%llx", (unsigned long long)raw] : @"NULL";
        case LCTraceArgKindBool:
            return ((raw & 0xFFU) != 0) ? @"YES" : @"NO";
        case LCTraceArgKindChar:
            return [NSString stringWithFormat:@"%d", (int)(signed char)(raw & 0xFFU)];
        case LCTraceArgKindUChar:
            return [NSString stringWithFormat:@"%u", (unsigned int)(unsigned char)(raw & 0xFFU)];
        case LCTraceArgKindShort:
            return [NSString stringWithFormat:@"%d", (int)(int16_t)(raw & 0xFFFFU)];
        case LCTraceArgKindUShort:
            return [NSString stringWithFormat:@"%u", (unsigned int)(uint16_t)(raw & 0xFFFFU)];
        case LCTraceArgKindInt:
            return [NSString stringWithFormat:@"%d", (int)(int32_t)(raw & 0xFFFFFFFFU)];
        case LCTraceArgKindUInt:
            return [NSString stringWithFormat:@"%u", (unsigned int)(uint32_t)(raw & 0xFFFFFFFFU)];
        case LCTraceArgKindInt64:
            return [NSString stringWithFormat:@"%lld", (long long)(int64_t)raw];
        case LCTraceArgKindUInt64:
            return [NSString stringWithFormat:@"%llu", (unsigned long long)raw];
        case LCTraceArgKindUnsupported:
        default:
            return [NSString stringWithFormat:@"0x%llx", (unsigned long long)raw];
    }
}

static NSArray<NSString *> *LCTCaptureTopBacktraceSymbols(void) {
    void *frames[12];
    int count = backtrace(frames, 12);
    if (count <= 0) {
        return @[];
    }
    char **symbols = backtrace_symbols(frames, count);
    if (!symbols) {
        return @[];
    }
    NSMutableArray<NSString *> *result = [NSMutableArray arrayWithCapacity:5];
    // Skip the top 2 internal tracer frames (LCTCaptureTopBacktraceSymbols + trampoline block)
    int startIdx = (count > 2) ? 2 : 0;
    for (int i = startIdx; i < count && result.count < 5; i++) {
        if (symbols[i]) {
            [result addObject:@(symbols[i])];
        }
    }
    free(symbols);
    return result;
}

static NSString *LCTCurrentThreadLabel(void) {
    if (NSThread.isMainThread) {
        return @"main";
    }
    NSString *name = NSThread.currentThread.name;
    if (name.length > 0) {
        return LCTTruncateString(name);
    }
    uint64_t tid = 0;
    pthread_threadid_np(NULL, &tid);
    return [NSString stringWithFormat:@"bg-0x%llx", (unsigned long long)tid];
}

static BOOL LCTIsBlockedSelectorName(NSString *selName) {
    static NSSet<NSString *> *blocked = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        blocked = [NSSet setWithArray:@[
            @"retain",
            @"release",
            @"autorelease",
            @"dealloc",
            @"retainCount",
            @"alloc",
            @"allocWithZone:",
            @"class",
            @"self",
            @"isKindOfClass:",
            @"isMemberOfClass:",
            @"respondsToSelector:",
            @"conformsToProtocol:",
            @"methodSignatureForSelector:",
            @"forwardInvocation:",
            @"forwardingTargetForSelector:",
            @"doesNotRecognizeSelector:"
        ]];
    });
    return [blocked containsObject:selName];
}

static BOOL LCTClassDirectlyImplementsSelector(Class targetCls, SEL sel) {
    unsigned int count = 0;
    Method *list = class_copyMethodList(targetCls, &count);
    if (!list) return NO;
    BOOL found = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(list[i]) == sel) {
            found = YES;
            break;
        }
    }
    free(list);
    return found;
}

// MARK: - Active Trace Entry Model

@interface LCDebugTraceHookRecord : NSObject {
    @public
    _Atomic BOOL active;
    _Atomic int32_t inFlightCount;
    _Atomic uint64_t hitCount;
    _Atomic uint64_t droppedCount;
    _Atomic int64_t rateWindowSecond;
    _Atomic uint32_t rateWindowCount;
    _Atomic uint32_t maxCallsPerSecond;
    _Atomic BOOL rateLimited;
}
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *className;
@property (nonatomic, copy) NSString *selectorName;
@property (nonatomic, copy) NSString *signatureLabel;
@property (nonatomic, copy) NSString *typeEncoding;
@property (nonatomic, assign) BOOL isClassMethod;
@property (nonatomic, assign) Class targetClass;
@property (nonatomic, assign) SEL selector;
@property (nonatomic, assign) Method method;
@property (nonatomic, assign) IMP originalIMP;
@property (nonatomic, assign) IMP trampolineIMP;
@property (nonatomic, assign) CFAbsoluteTime startedAt;
@property (nonatomic, assign) CFAbsoluteTime retiredAt;
@property (nonatomic, copy, nullable) LCDebugTraceEventHandler onEvent;
@end

static inline BOOL LCTTryConsumeRateLimitBudget(LCDebugTraceHookRecord *record) {
    uint32_t limit = atomic_load_explicit(&record->maxCallsPerSecond, memory_order_relaxed);
    if (limit == 0) {
        return YES;
    }
    int64_t nowSec = (int64_t)CFAbsoluteTimeGetCurrent();
    int64_t curSec = atomic_load_explicit(&record->rateWindowSecond, memory_order_relaxed);
    if (nowSec != curSec) {
        if (atomic_compare_exchange_strong_explicit(&record->rateWindowSecond,
                                                    &curSec,
                                                    nowSec,
                                                    memory_order_acq_rel,
                                                    memory_order_relaxed)) {
            atomic_store_explicit(&record->rateWindowCount, 0, memory_order_relaxed);
            atomic_store_explicit(&record->rateLimited, NO, memory_order_relaxed);
        }
    }
    uint32_t seen = atomic_fetch_add_explicit(&record->rateWindowCount, 1, memory_order_relaxed) + 1;
    if (seen > limit) {
        atomic_fetch_add_explicit(&record->droppedCount, 1, memory_order_relaxed);
        atomic_store_explicit(&record->rateLimited, YES, memory_order_relaxed);
        return NO;
    }
    return YES;
}

@implementation LCDebugTraceHookRecord
- (NSDictionary<NSString *, id> *)summaryDictionary {
    return @{
        @"key": self.key ?: @"",
        @"className": self.className ?: @"",
        @"selector": self.selectorName ?: @"",
        @"signature": self.signatureLabel ?: @"",
        @"isClassMethod": @(self.isClassMethod),
        @"typeEncoding": self.typeEncoding ?: @"",
        @"hitCount": @(atomic_load_explicit(&hitCount, memory_order_relaxed)),
        @"droppedCount": @(atomic_load_explicit(&droppedCount, memory_order_relaxed)),
        @"maxCallsPerSecond": @(atomic_load_explicit(&maxCallsPerSecond, memory_order_relaxed)),
        @"rateLimited": @(atomic_load_explicit(&rateLimited, memory_order_relaxed)),
        @"startedAt": @(self.startedAt)
    };
}
@end

// MARK: - LCDebugMethodTracer

@interface LCDebugMethodTracer () {
    _Atomic uint64_t _eventSeq;
    BOOL _retireDrainScheduled;
}
@property (nonatomic, strong) NSMutableDictionary<NSString *, LCDebugTraceHookRecord *> *activeHooks;
@property (nonatomic, strong) NSMutableArray<LCDebugTraceHookRecord *> *retiredHooks;
@property (nonatomic, strong) dispatch_queue_t retireQueue;
@property (nonatomic, strong) NSMutableArray<NSDictionary<NSString *, id> *> *eventRing;
@end

@implementation LCDebugMethodTracer

+ (instancetype)shared {
    static LCDebugMethodTracer *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[LCDebugMethodTracer alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _activeHooks = [NSMutableDictionary dictionaryWithCapacity:kLCDebugMaxActiveTraces];
        _retiredHooks = [NSMutableArray array];
        _retireQueue = dispatch_queue_create("com.livecontainer.debug.tracer.retire", DISPATCH_QUEUE_SERIAL);
        _retireDrainScheduled = NO;
        _eventRing = [NSMutableArray arrayWithCapacity:kLCDebugMaxTraceEvents];
        atomic_init(&_eventSeq, 0);
    }
    return self;
}

- (NSError *)makeErrorWithCode:(NSInteger)code message:(NSString *)message {
    return [NSError errorWithDomain:kLCDebugMethodTracerErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey: message ?: @"Method tracer error" }];
}

- (void)recordEventForRecord:(LCDebugTraceHookRecord *)record
                        args:(NSArray<NSString *> *)formattedArgs
                 returnValue:(NSString *)formattedReturn
                  durationMs:(double)durationMs
                   backtrace:(NSArray<NSString *> *)bt {
    uint64_t seq = atomic_fetch_add(&_eventSeq, 1) + 1;
    NSDictionary<NSString *, id> *event = @{
        @"id": [NSString stringWithFormat:@"tr-%llu", (unsigned long long)seq],
        @"timestamp": @(CFAbsoluteTimeGetCurrent()),
        @"thread": LCTCurrentThreadLabel(),
        @"isMainThread": @(NSThread.isMainThread),
        @"signature": record.signatureLabel ?: @"",
        @"className": record.className ?: @"",
        @"selector": record.selectorName ?: @"",
        @"isClassMethod": @(record.isClassMethod),
        @"args": formattedArgs ?: @[],
        @"returnValue": formattedReturn ?: @"",
        @"durationMs": @(round(durationMs * 1000.0) / 1000.0),
        @"backtrace": bt ?: @[]
    };

    LCDebugTraceEventHandler handler = nil;
    @synchronized(self) {
        [self.eventRing addObject:event];
        if (self.eventRing.count > kLCDebugMaxTraceEvents) {
            [self.eventRing removeObjectAtIndex:0];
        }
        handler = record.onEvent;
    }
    if (handler) {
        handler(event);
    }
}

- (IMP)buildTrampolineForRecord:(LCDebugTraceHookRecord *)record
                      signature:(LCTraceParsedSignature)sig {
    __weak typeof(self) weakSelf = self;
    IMP origIMP = record.originalIMP;
    SEL sel = record.selector;
    NSUInteger argCount = sig.explicitArgCount;
    LCTraceArgKind retKind = sig.returnKind;
    LCTraceArgKind k0 = sig.argKinds[0];
    LCTraceArgKind k1 = sig.argKinds[1];
    LCTraceArgKind k2 = sig.argKinds[2];
    LCTraceArgKind k3 = sig.argKinds[3];

    NSArray<NSString *> *(^formatArgsBlock)(uintptr_t, uintptr_t, uintptr_t, uintptr_t) =
    ^NSArray<NSString *> *(uintptr_t a0, uintptr_t a1, uintptr_t a2, uintptr_t a3) {
        NSMutableArray<NSString *> *arr = [NSMutableArray arrayWithCapacity:argCount];
        if (argCount >= 1) [arr addObject:LCTFormatValue(a0, k0)];
        if (argCount >= 2) [arr addObject:LCTFormatValue(a1, k1)];
        if (argCount >= 3) [arr addObject:LCTFormatValue(a2, k2)];
        if (argCount >= 4) [arr addObject:LCTFormatValue(a3, k3)];
        return arr;
    };

    if (retKind == LCTraceArgKindVoid) {
        switch (argCount) {
            case 0: {
                void (*origFn)(__unsafe_unretained id, SEL) = (void (*)(__unsafe_unretained id, SEL))origIMP;
                id block = ^(__unsafe_unretained id target) {
                    atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    @try {
                        if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                            origFn(target, sel);
                            return;
                        }
                        BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                        gLCTracerDepth++;
                        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                        @try {
                            origFn(target, sel);
                        } @finally {
                            gLCTracerDepth--;
                        }
                        double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                        atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool {
                                    NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                    [weakSelf recordEventForRecord:record args:@[] returnValue:@"void" durationMs:durMs backtrace:bt];
                                }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                    } @finally {
                        atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    }
                };
                return imp_implementationWithBlock(block);
            }
            case 1: {
                void (*origFn)(__unsafe_unretained id, SEL, uintptr_t) = (void (*)(__unsafe_unretained id, SEL, uintptr_t))origIMP;
                id block = ^(__unsafe_unretained id target, uintptr_t a0) {
                    atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    @try {
                        if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                            origFn(target, sel, a0);
                            return;
                        }
                        BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                        NSArray<NSString *> *argsArr = nil;
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool { argsArr = formatArgsBlock(a0, 0, 0, 0); }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                        gLCTracerDepth++;
                        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                        @try {
                            origFn(target, sel, a0);
                        } @finally {
                            gLCTracerDepth--;
                        }
                        double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                        atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool {
                                    NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                    [weakSelf recordEventForRecord:record args:argsArr returnValue:@"void" durationMs:durMs backtrace:bt];
                                }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                    } @finally {
                        atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    }
                };
                return imp_implementationWithBlock(block);
            }
            case 2: {
                void (*origFn)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t) = (void (*)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t))origIMP;
                id block = ^(__unsafe_unretained id target, uintptr_t a0, uintptr_t a1) {
                    atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    @try {
                        if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                            origFn(target, sel, a0, a1);
                            return;
                        }
                        BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                        NSArray<NSString *> *argsArr = nil;
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool { argsArr = formatArgsBlock(a0, a1, 0, 0); }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                        gLCTracerDepth++;
                        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                        @try {
                            origFn(target, sel, a0, a1);
                        } @finally {
                            gLCTracerDepth--;
                        }
                        double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                        atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool {
                                    NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                    [weakSelf recordEventForRecord:record args:argsArr returnValue:@"void" durationMs:durMs backtrace:bt];
                                }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                    } @finally {
                        atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    }
                };
                return imp_implementationWithBlock(block);
            }
            case 3: {
                void (*origFn)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t, uintptr_t) = (void (*)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t, uintptr_t))origIMP;
                id block = ^(__unsafe_unretained id target, uintptr_t a0, uintptr_t a1, uintptr_t a2) {
                    atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    @try {
                        if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                            origFn(target, sel, a0, a1, a2);
                            return;
                        }
                        BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                        NSArray<NSString *> *argsArr = nil;
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool { argsArr = formatArgsBlock(a0, a1, a2, 0); }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                        gLCTracerDepth++;
                        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                        @try {
                            origFn(target, sel, a0, a1, a2);
                        } @finally {
                            gLCTracerDepth--;
                        }
                        double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                        atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool {
                                    NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                    [weakSelf recordEventForRecord:record args:argsArr returnValue:@"void" durationMs:durMs backtrace:bt];
                                }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                    } @finally {
                        atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    }
                };
                return imp_implementationWithBlock(block);
            }
            case 4: {
                void (*origFn)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t) = (void (*)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t))origIMP;
                id block = ^(__unsafe_unretained id target, uintptr_t a0, uintptr_t a1, uintptr_t a2, uintptr_t a3) {
                    atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    @try {
                        if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                            origFn(target, sel, a0, a1, a2, a3);
                            return;
                        }
                        BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                        NSArray<NSString *> *argsArr = nil;
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool { argsArr = formatArgsBlock(a0, a1, a2, a3); }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                        gLCTracerDepth++;
                        CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                        @try {
                            origFn(target, sel, a0, a1, a2, a3);
                        } @finally {
                            gLCTracerDepth--;
                        }
                        double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                        atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                        if (shouldRecord) {
                            gLCTracerSuppressFormat = YES;
                            @try {
                                @autoreleasepool {
                                    NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                    [weakSelf recordEventForRecord:record args:argsArr returnValue:@"void" durationMs:durMs backtrace:bt];
                                }
                            } @finally {
                                gLCTracerSuppressFormat = NO;
                            }
                        }
                    } @finally {
                        atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                    }
                };
                return imp_implementationWithBlock(block);
            }
            default:
                return NULL;
        }
    }

    // Non-void return (id / Class / SEL / pointer / integer scalar) returned bit-for-bit in x0
    // with zero ARC retain/release interference.
    switch (argCount) {
        case 0: {
            uintptr_t (*origFn)(__unsafe_unretained id, SEL) = (uintptr_t (*)(__unsafe_unretained id, SEL))origIMP;
            id block = ^uintptr_t(__unsafe_unretained id target) {
                atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                @try {
                    if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                        return origFn(target, sel);
                    }
                    BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                    gLCTracerDepth++;
                    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                    uintptr_t ret = 0;
                    @try {
                        ret = origFn(target, sel);
                    } @finally {
                        gLCTracerDepth--;
                    }
                    double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                    atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool {
                                NSString *retStr = LCTFormatValue(ret, retKind);
                                NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                [weakSelf recordEventForRecord:record args:@[] returnValue:retStr durationMs:durMs backtrace:bt];
                            }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    return ret;
                } @finally {
                    atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                }
            };
            return imp_implementationWithBlock(block);
        }
        case 1: {
            uintptr_t (*origFn)(__unsafe_unretained id, SEL, uintptr_t) = (uintptr_t (*)(__unsafe_unretained id, SEL, uintptr_t))origIMP;
            id block = ^uintptr_t(__unsafe_unretained id target, uintptr_t a0) {
                atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                @try {
                    if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                        return origFn(target, sel, a0);
                    }
                    BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                    NSArray<NSString *> *argsArr = nil;
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool { argsArr = formatArgsBlock(a0, 0, 0, 0); }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    gLCTracerDepth++;
                    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                    uintptr_t ret = 0;
                    @try {
                        ret = origFn(target, sel, a0);
                    } @finally {
                        gLCTracerDepth--;
                    }
                    double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                    atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool {
                                NSString *retStr = LCTFormatValue(ret, retKind);
                                NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                [weakSelf recordEventForRecord:record args:argsArr returnValue:retStr durationMs:durMs backtrace:bt];
                            }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    return ret;
                } @finally {
                    atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                }
            };
            return imp_implementationWithBlock(block);
        }
        case 2: {
            uintptr_t (*origFn)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t) = (uintptr_t (*)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t))origIMP;
            id block = ^uintptr_t(__unsafe_unretained id target, uintptr_t a0, uintptr_t a1) {
                atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                @try {
                    if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                        return origFn(target, sel, a0, a1);
                    }
                    BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                    NSArray<NSString *> *argsArr = nil;
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool { argsArr = formatArgsBlock(a0, a1, 0, 0); }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    gLCTracerDepth++;
                    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                    uintptr_t ret = 0;
                    @try {
                        ret = origFn(target, sel, a0, a1);
                    } @finally {
                        gLCTracerDepth--;
                    }
                    double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                    atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool {
                                NSString *retStr = LCTFormatValue(ret, retKind);
                                NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                [weakSelf recordEventForRecord:record args:argsArr returnValue:retStr durationMs:durMs backtrace:bt];
                            }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    return ret;
                } @finally {
                    atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                }
            };
            return imp_implementationWithBlock(block);
        }
        case 3: {
            uintptr_t (*origFn)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t, uintptr_t) = (uintptr_t (*)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t, uintptr_t))origIMP;
            id block = ^uintptr_t(__unsafe_unretained id target, uintptr_t a0, uintptr_t a1, uintptr_t a2) {
                atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                @try {
                    if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                        return origFn(target, sel, a0, a1, a2);
                    }
                    BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                    NSArray<NSString *> *argsArr = nil;
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool { argsArr = formatArgsBlock(a0, a1, a2, 0); }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    gLCTracerDepth++;
                    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                    uintptr_t ret = 0;
                    @try {
                        ret = origFn(target, sel, a0, a1, a2);
                    } @finally {
                        gLCTracerDepth--;
                    }
                    double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                    atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool {
                                NSString *retStr = LCTFormatValue(ret, retKind);
                                NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                [weakSelf recordEventForRecord:record args:argsArr returnValue:retStr durationMs:durMs backtrace:bt];
                            }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    return ret;
                } @finally {
                    atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                }
            };
            return imp_implementationWithBlock(block);
        }
        case 4: {
            uintptr_t (*origFn)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t) = (uintptr_t (*)(__unsafe_unretained id, SEL, uintptr_t, uintptr_t, uintptr_t, uintptr_t))origIMP;
            id block = ^uintptr_t(__unsafe_unretained id target, uintptr_t a0, uintptr_t a1, uintptr_t a2, uintptr_t a3) {
                atomic_fetch_add_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                @try {
                    if (gLCTracerSuppressFormat || !atomic_load_explicit(&record->active, memory_order_acquire) || gLCTracerDepth > 32) {
                        return origFn(target, sel, a0, a1, a2, a3);
                    }
                    BOOL shouldRecord = LCTTryConsumeRateLimitBudget(record);
                    NSArray<NSString *> *argsArr = nil;
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool { argsArr = formatArgsBlock(a0, a1, a2, a3); }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    gLCTracerDepth++;
                    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
                    uintptr_t ret = 0;
                    @try {
                        ret = origFn(target, sel, a0, a1, a2, a3);
                    } @finally {
                        gLCTracerDepth--;
                    }
                    double durMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                    atomic_fetch_add_explicit(&record->hitCount, 1, memory_order_relaxed);
                    if (shouldRecord) {
                        gLCTracerSuppressFormat = YES;
                        @try {
                            @autoreleasepool {
                                NSString *retStr = LCTFormatValue(ret, retKind);
                                NSArray<NSString *> *bt = LCTCaptureTopBacktraceSymbols();
                                [weakSelf recordEventForRecord:record args:argsArr returnValue:retStr durationMs:durMs backtrace:bt];
                            }
                        } @finally {
                            gLCTracerSuppressFormat = NO;
                        }
                    }
                    return ret;
                } @finally {
                    atomic_fetch_sub_explicit(&record->inFlightCount, 1, memory_order_acq_rel);
                }
            };
            return imp_implementationWithBlock(block);
        }
        default:
            return NULL;
    }
}

- (nullable NSDictionary<NSString *, id> *)startTracingClassName:(NSString *)className
                                                    selectorName:(NSString *)selectorName
                                                         onEvent:(nullable LCDebugTraceEventHandler)onEvent
                                                           error:(NSError * _Nullable * _Nullable)outError {
    NSString *trimmedClass = [className stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *trimmedSel = [selectorName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmedClass.length == 0 || trimmedSel.length == 0) {
        if (outError) *outError = [self makeErrorWithCode:1 message:@"Both className and selectorName are required."];
        return nil;
    }
    if ([trimmedClass hasPrefix:@"LCDebug"]) {
        if (outError) *outError = [self makeErrorWithCode:2 message:@"Tracing internal LCDebug* classes is disallowed."];
        return nil;
    }

    BOOL forceClass = NO;
    BOOL forceInstance = NO;
    if ([trimmedSel hasPrefix:@"+"]) {
        forceClass = YES;
        trimmedSel = [[trimmedSel substringFromIndex:1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    } else if ([trimmedSel hasPrefix:@"-"]) {
        forceInstance = YES;
        trimmedSel = [[trimmedSel substringFromIndex:1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    }
    if (trimmedSel.length == 0) {
        if (outError) *outError = [self makeErrorWithCode:1 message:@"Selector name cannot be empty."];
        return nil;
    }
    if (LCTIsBlockedSelectorName(trimmedSel)) {
        if (outError) {
            *outError = [self makeErrorWithCode:3 message:[NSString stringWithFormat:@"Tracing core runtime selector '%@' is disallowed for stability.", trimmedSel]];
        }
        return nil;
    }

    Class cls = objc_lookUpClass(trimmedClass.UTF8String);
    if (!cls || !LCDebugIsSafeObjCClass(cls)) {
        if (outError) {
            *outError = [self makeErrorWithCode:4 message:[NSString stringWithFormat:@"Class '%@' was not found or is unsafe for inspection.", trimmedClass]];
        }
        return nil;
    }

    SEL sel = sel_registerName(trimmedSel.UTF8String);
    Method method = NULL;
    BOOL isClassMethod = NO;
    if (forceClass) {
        method = class_getClassMethod(cls, sel);
        isClassMethod = YES;
    } else if (forceInstance) {
        method = class_getInstanceMethod(cls, sel);
        isClassMethod = NO;
    } else {
        method = class_getInstanceMethod(cls, sel);
        if (method) {
            isClassMethod = NO;
        } else {
            method = class_getClassMethod(cls, sel);
            isClassMethod = (method != NULL);
        }
    }

    if (!method) {
        if (outError) {
            *outError = [self makeErrorWithCode:5 message:[NSString stringWithFormat:@"Selector '%@' was not found on class '%@'.", trimmedSel, trimmedClass]];
        }
        return nil;
    }

    const char *rawEncoding = method_getTypeEncoding(method);
    LCTraceParsedSignature parsedSig;
    NSString *parseReason = nil;
    if (!LCTParseMethodTypeEncoding(rawEncoding, &parsedSig, &parseReason)) {
        if (outError) *outError = [self makeErrorWithCode:6 message:parseReason ?: @"Unsupported method signature."];
        return nil;
    }

    NSString *sigLabel = [NSString stringWithFormat:@"%@[%@ %@]", isClassMethod ? @"+" : @"-", trimmedClass, trimmedSel];
    Class targetCls = isClassMethod ? object_getClass((id)cls) : cls;
    if (!targetCls) {
        if (outError) *outError = [self makeErrorWithCode:7 message:@"Failed to resolve target metaclass."];
        return nil;
    }

    @synchronized(self) {
        LCDebugTraceHookRecord *existing = self.activeHooks[sigLabel];
        if (existing) {
            if (onEvent) {
                existing.onEvent = onEvent;
            }
            return [existing summaryDictionary];
        }
        if (self.activeHooks.count >= kLCDebugMaxActiveTraces) {
            if (outError) {
                *outError = [self makeErrorWithCode:8 message:[NSString stringWithFormat:@"Maximum simultaneous traces reached (%lu). Stop an existing trace first.", (unsigned long)kLCDebugMaxActiveTraces]];
            }
            return nil;
        }

        IMP origIMP = method_getImplementation(method);
        if (!origIMP) {
            if (outError) *outError = [self makeErrorWithCode:9 message:@"Target method has a NULL implementation."];
            return nil;
        }

        LCDebugTraceHookRecord *record = [[LCDebugTraceHookRecord alloc] init];
        record.key = sigLabel;
        record.className = trimmedClass;
        record.selectorName = trimmedSel;
        record.signatureLabel = sigLabel;
        record.typeEncoding = rawEncoding ? @(rawEncoding) : @"";
        record.isClassMethod = isClassMethod;
        record.targetClass = targetCls;
        record.selector = sel;
        record.originalIMP = origIMP;
        record.startedAt = CFAbsoluteTimeGetCurrent();
        record.retiredAt = 0;
        record.onEvent = onEvent;
        atomic_init(&record->active, YES);
        atomic_init(&record->inFlightCount, 0);
        atomic_init(&record->hitCount, 0);
        atomic_init(&record->droppedCount, 0);
        atomic_init(&record->rateWindowSecond, (int64_t)record.startedAt);
        atomic_init(&record->rateWindowCount, 0);
        atomic_init(&record->maxCallsPerSecond, kLCDebugDefaultMaxCallsPerSecond);
        atomic_init(&record->rateLimited, NO);

        IMP trampoline = [self buildTrampolineForRecord:record signature:parsedSig];
        if (!trampoline) {
            if (outError) *outError = [self makeErrorWithCode:10 message:@"Failed to allocate imp_implementationWithBlock trampoline."];
            return nil;
        }
        record.trampolineIMP = trampoline;

        if (LCTClassDirectlyImplementsSelector(targetCls, sel)) {
            record.method = method;
            method_setImplementation(method, trampoline);
        } else {
            // Method is inherited from a superclass: add directly on targetCls so we do NOT
            // alter unrelated sibling subclasses or the superclass's Method entry.
            BOOL added = class_addMethod(targetCls, sel, trampoline, rawEncoding);
            Method ownMethod = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
            if (!added || !ownMethod) {
                imp_removeBlock(trampoline);
                if (outError) *outError = [self makeErrorWithCode:11 message:@"Failed to install subclass override for inherited selector."];
                return nil;
            }
            record.method = ownMethod;
        }

        self.activeHooks[sigLabel] = record;
        return [record summaryDictionary];
    }
}

- (void)scheduleDeferredRetireDrainLocked {
    if (_retireDrainScheduled || self.retiredHooks.count == 0) {
        return;
    }
    _retireDrainScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), self.retireQueue, ^{
        [weakSelf drainRetiredHooks];
    });
}

- (void)drainRetiredHooks {
    NSMutableArray<LCDebugTraceHookRecord *> *readyToFree = [NSMutableArray array];
    @synchronized(self) {
        _retireDrainScheduled = NO;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        NSMutableIndexSet *removeIndices = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < self.retiredHooks.count; i++) {
            LCDebugTraceHookRecord *rec = self.retiredHooks[i];
            int32_t inFlight = atomic_load_explicit(&rec->inFlightCount, memory_order_acquire);
            if (inFlight > 0) {
                // Keep pushing retiredAt forward while threads remain in-flight so the full
                // 150ms grace period is measured after the last thread exits the trampoline.
                rec.retiredAt = now;
            } else if ((now - rec.retiredAt) >= kLCDebugRetireGraceSeconds) {
                [readyToFree addObject:rec];
                [removeIndices addIndex:i];
            }
        }
        if (removeIndices.count > 0) {
            [self.retiredHooks removeObjectsAtIndexes:removeIndices];
        }
        if (self.retiredHooks.count > 0) {
            [self scheduleDeferredRetireDrainLocked];
        }
    }
    // Release trampoline blocks only after all in-flight threads have exited and grace window passed.
    for (LCDebugTraceHookRecord *rec in readyToFree) {
        if (rec.trampolineIMP) {
            imp_removeBlock(rec.trampolineIMP);
            rec.trampolineIMP = NULL;
        }
    }
}

- (void)teardownRecordLocked:(LCDebugTraceHookRecord *)record {
    atomic_store_explicit(&record->active, NO, memory_order_release);
    record.onEvent = nil;
    if (record.method && record.originalIMP) {
        method_setImplementation(record.method, record.originalIMP);
    }
    if (record.trampolineIMP) {
        record.retiredAt = CFAbsoluteTimeGetCurrent();
        [self.retiredHooks addObject:record];
        [self scheduleDeferredRetireDrainLocked];
    }
}

- (BOOL)stopTracingClassName:(NSString *)className
                selectorName:(NSString *)selectorName {
    NSString *trimmedClass = [className stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *trimmedSel = [selectorName stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmedClass.length == 0 || trimmedSel.length == 0) {
        return NO;
    }

    NSMutableArray<NSString *> *candidateKeys = [NSMutableArray array];
    if ([trimmedSel hasPrefix:@"+"] || [trimmedSel hasPrefix:@"-"]) {
        NSString *prefix = [trimmedSel substringToIndex:1];
        NSString *bare = [[trimmedSel substringFromIndex:1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [candidateKeys addObject:[NSString stringWithFormat:@"%@[%@ %@]", prefix, trimmedClass, bare]];
    } else {
        [candidateKeys addObject:[NSString stringWithFormat:@"-[%@ %@]", trimmedClass, trimmedSel]];
        [candidateKeys addObject:[NSString stringWithFormat:@"+[%@ %@]", trimmedClass, trimmedSel]];
    }

    @synchronized(self) {
        BOOL stoppedAny = NO;
        for (NSString *key in candidateKeys) {
            LCDebugTraceHookRecord *record = self.activeHooks[key];
            if (record) {
                [self teardownRecordLocked:record];
                [self.activeHooks removeObjectForKey:key];
                stoppedAny = YES;
            }
        }
        return stoppedAny;
    }
}

- (NSUInteger)stopAllTraces {
    @synchronized(self) {
        NSArray<LCDebugTraceHookRecord *> *all = [self.activeHooks allValues];
        for (LCDebugTraceHookRecord *record in all) {
            [self teardownRecordLocked:record];
        }
        [self.activeHooks removeAllObjects];
        return all.count;
    }
}

- (NSArray<NSDictionary<NSString *, id> *> *)snapshotTraceEvents {
    @synchronized(self) {
        return [self.eventRing copy];
    }
}

- (NSArray<NSDictionary<NSString *, id> *> *)activeTracesSummary {
    @synchronized(self) {
        NSMutableArray<NSDictionary<NSString *, id> *> *arr = [NSMutableArray arrayWithCapacity:self.activeHooks.count];
        for (LCDebugTraceHookRecord *rec in self.activeHooks.allValues) {
            [arr addObject:[rec summaryDictionary]];
        }
        [arr sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            NSString *ka = a[@"signature"] ?: @"";
            NSString *kb = b[@"signature"] ?: @"";
            return [ka compare:kb];
        }];
        return arr;
    }
}

- (void)clearTraceEvents {
    @synchronized(self) {
        [self.eventRing removeAllObjects];
    }
}

@end
