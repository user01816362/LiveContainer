//
//  LCDebugScriptEngine.m
//  ModuleLoader
//
//  100% JIT-less JavaScriptCore (LLInt) developer scripting engine for LiveContainer Debug Agent.
//  Runs every script on a dedicated serial queue inside its own JSVirtualMachine + JSContext,
//  enforcing both JSC's preemptive execution time limit and cooperative host-callback deadlines.
//

@import Foundation;
@import JavaScriptCore;

#import "LCDebugScriptEngine.h"
#import "LCDebugDatabaseInspector.h"
#import "LCDebugHeapScanner.h"
#import "LCDebugMemoryPeek.h"
#import "LCDebugMethodTracer.h"
#import "LCDebugNotificationRegistry.h"
#import "LCDebugObjectRegistry.h"
#import "LCDebugRuntimeInspector.h"

#include <dlfcn.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>

// MARK: - Constants & Watchdog Symbols

static const NSTimeInterval kLCScriptDefaultTimeoutSeconds = 5.0;
static const NSTimeInterval kLCScriptMinTimeoutSeconds = 0.1;
static const NSTimeInterval kLCScriptMaxTimeoutSeconds = 30.0;
static const NSTimeInterval kLCScriptCallbackTimeoutSeconds = 2.0;
static const NSUInteger kLCScriptMaxSourceLength = 256 * 1024;
static const NSUInteger kLCScriptMaxConsoleEntries = 500;
static const NSUInteger kLCScriptMaxActiveSessions = 16;
static const NSInteger kLCScriptMaxSanitizeDepth = 12;

typedef bool (*LCJSShouldTerminateCallback)(JSContextRef ctx, void *context);
typedef void (*LCJSContextGroupSetExecutionTimeLimitFn)(JSContextGroupRef group,
                                                        double limit,
                                                        LCJSShouldTerminateCallback callback,
                                                        void *context);
typedef void (*LCJSContextGroupClearExecutionTimeLimitFn)(JSContextGroupRef group);

static LCJSContextGroupSetExecutionTimeLimitFn gLCJSSetExecutionTimeLimit = NULL;
static LCJSContextGroupClearExecutionTimeLimitFn gLCJSClearExecutionTimeLimit = NULL;

static void LCScriptResolveWatchdogSymbolsOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLCJSSetExecutionTimeLimit = (LCJSContextGroupSetExecutionTimeLimitFn)dlsym(RTLD_DEFAULT, "JSContextGroupSetExecutionTimeLimit");
        gLCJSClearExecutionTimeLimit = (LCJSContextGroupClearExecutionTimeLimitFn)dlsym(RTLD_DEFAULT, "JSContextGroupClearExecutionTimeLimit");
    });
}

static bool LCScriptWatchdogShouldTerminate(JSContextRef ctx, void *context) {
    (void)ctx;
    if (context) {
        _Atomic BOOL *timedOutFlag = (_Atomic BOOL *)context;
        atomic_store(timedOutFlag, YES);
    }
    return true;
}

// MARK: - JSON & JS Value Helpers

static id LCScriptSanitizeJSONValue(id obj, NSInteger depth) {
    if (!obj || obj == (id)kCFNull || obj == NSNull.null) {
        return NSNull.null;
    }
    if (depth >= kLCScriptMaxSanitizeDepth) {
        return [NSString stringWithFormat:@"<%@>", NSStringFromClass([obj class]) ?: @"Object"];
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
        return [NSString stringWithFormat:@"<Data %lu bytes>", (unsigned long)((NSData *)obj).length];
    }
    if ([obj isKindOfClass:NSURL.class]) {
        return ((NSURL *)obj).absoluteString ?: @"";
    }
    if ([obj isKindOfClass:NSArray.class]) {
        NSArray *arr = (NSArray *)obj;
        NSMutableArray *outArr = [NSMutableArray arrayWithCapacity:arr.count];
        for (id item in arr) {
            [outArr addObject:LCScriptSanitizeJSONValue(item, depth + 1)];
        }
        return outArr;
    }
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSMutableDictionary *outDict = [NSMutableDictionary dictionaryWithCapacity:dict.count];
        [dict enumerateKeysAndObjectsUsingBlock:^(id key, id val, __unused BOOL *stop) {
            NSString *keyStr = [key isKindOfClass:NSString.class] ? key : [key description];
            if (keyStr) {
                outDict[keyStr] = LCScriptSanitizeJSONValue(val, depth + 1);
            }
        }];
        return outDict;
    }
    return [obj description] ?: @"";
}

static NSString * _Nullable LCJSOptionalString(JSValue * _Nullable val) {
    if (!val || val.isUndefined || val.isNull) {
        return nil;
    }
    NSString *s = [val toString];
    return s;
}

static NSString * _Nullable LCJSHandleOrAddressString(JSValue * _Nullable val) {
    if (!val || val.isUndefined || val.isNull) {
        return nil;
    }
    if (val.isNumber) {
        double d = [val toDouble];
        if (isnan(d) || isinf(d) || d < 0) {
            return nil;
        }
        return [NSString stringWithFormat:@"0x%llx", (unsigned long long)d];
    }
    NSString *s = [[val toString] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return s.length > 0 ? s : nil;
}

static NSInteger LCJSOptionalInt(JSValue * _Nullable val, NSInteger defaultVal) {
    if (!val || val.isUndefined || val.isNull || !val.isNumber) {
        return defaultVal;
    }
    double d = [val toDouble];
    if (isnan(d) || isinf(d)) {
        return defaultVal;
    }
    return (NSInteger)llround(d);
}

static NSDictionary * _Nullable LCJSOptionalDict(JSValue * _Nullable val) {
    if (!val || val.isUndefined || val.isNull || !val.isObject) {
        return nil;
    }
    id obj = [val toObject];
    return [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
}

static NSString *LCJSFormatConsoleArgument(JSValue *arg) {
    if (!arg || arg.isUndefined) return @"undefined";
    if (arg.isNull) return @"null";
    if (arg.isString) return [arg toString] ?: @"";
    if (arg.isBoolean) return [arg toBool] ? @"true" : @"false";
    if (arg.isNumber) return [arg toString] ?: @"0";
    if (arg.isObject) {
        id obj = [arg toObject];
        if ([obj isKindOfClass:NSDictionary.class] || [obj isKindOfClass:NSArray.class]) {
            id safe = LCScriptSanitizeJSONValue(obj, 0);
            if ([NSJSONSerialization isValidJSONObject:safe]) {
                NSData *data = [NSJSONSerialization dataWithJSONObject:safe options:0 error:nil];
                if (data.length > 0) {
                    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                    if (json) return json;
                }
            }
        }
    }
    return [arg toString] ?: @"";
}

static NSString *LCJSFormatException(JSValue * _Nullable exc) {
    if (!exc || exc.isUndefined || exc.isNull) {
        return @"Unknown JavaScript error";
    }
    NSString *base = [exc toString] ?: @"JavaScript error";
    JSValue *lineVal = exc[@"line"];
    JSValue *colVal = exc[@"column"];
    JSValue *stackVal = exc[@"stack"];
    NSMutableString *msg = [base mutableCopy];
    if (lineVal && !lineVal.isUndefined && lineVal.isNumber) {
        if (colVal && !colVal.isUndefined && colVal.isNumber) {
            [msg appendFormat:@" (line %ld:%ld)", (long)[lineVal toInt32], (long)[colVal toInt32]];
        } else {
            [msg appendFormat:@" (line %ld)", (long)[lineVal toInt32]];
        }
    }
    if (stackVal && !stackVal.isUndefined && !stackVal.isNull) {
        NSString *stack = [stackVal toString];
        if (stack.length > 0 && ![stack isEqualToString:base]) {
            [msg appendFormat:@"\n%@", stack];
        }
    }
    return [msg copy];
}

// MARK: - Script Hook Record & Session

@interface LCDebugScriptHookEntry : NSObject
@property (nonatomic, copy) NSString *hookID;
@property (nonatomic, copy) NSString *className;
@property (nonatomic, copy) NSString *selectorName;
@property (nonatomic, assign) BOOL stopped;
@property (nonatomic, strong, nullable) JSManagedValue *onEnter;
@property (nonatomic, strong, nullable) JSManagedValue *onLeave;
@end

@implementation LCDebugScriptHookEntry
- (NSDictionary *)summaryDictionary {
    return @{
        @"hookId": self.hookID ?: @"",
        @"className": self.className ?: @"",
        @"selector": self.selectorName ?: @""
    };
}
@end

@interface LCDebugScriptSession : NSObject {
@public
    _Atomic BOOL _timedOutAtomic;
    _Atomic BOOL _stoppedAtomic;
    _Atomic NSUInteger _eventCountAtomic;
    os_unfair_lock _sessionLock;
}
@property (nonatomic, copy) NSString *scriptID;
@property (nonatomic, strong, nullable) JSVirtualMachine *vm;
@property (nonatomic, strong, nullable) JSContext *context;
@property (nonatomic, assign) CFAbsoluteTime startedAt;
@property (nonatomic, assign) CFAbsoluteTime deadline;
@property (nonatomic, assign) BOOL persistent;
@property (nonatomic, copy) NSString *sourcePreview;
@property (nonatomic, copy, nullable) NSString *lastException;
@property (nonatomic, copy, nullable) LCDebugScriptEventHandler onEvent;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *consoleOutput;
@property (nonatomic, strong) NSMutableArray<LCDebugScriptHookEntry *> *ownedHooks;

- (BOOL)checkDeadlineInContext:(JSContext *)ctx;
- (NSUInteger)stopOwnedHooks;
- (void)teardownJSOnScriptQueue;
- (NSArray<NSDictionary *> *)hookSummaries;
- (NSDictionary *)summaryDictionary;
@end

@implementation LCDebugScriptSession

- (instancetype)initWithScriptID:(NSString *)scriptID
                          source:(NSString *)source
                      persistent:(BOOL)persistent
                         onEvent:(nullable LCDebugScriptEventHandler)onEvent {
    self = [super init];
    if (self) {
        _sessionLock = OS_UNFAIR_LOCK_INIT;
        atomic_init(&_timedOutAtomic, NO);
        atomic_init(&_stoppedAtomic, NO);
        atomic_init(&_eventCountAtomic, 0);
        _scriptID = [scriptID copy];
        _startedAt = CFAbsoluteTimeGetCurrent();
        _deadline = 0;
        _persistent = persistent;
        _onEvent = [onEvent copy];
        _consoleOutput = [NSMutableArray array];
        _ownedHooks = [NSMutableArray array];

        NSString *trimmed = [source stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] ?: @"";
        if (trimmed.length > 160) {
            _sourcePreview = [[trimmed substringToIndex:160] stringByAppendingString:@"..."];
        } else {
            _sourcePreview = [trimmed copy];
        }
    }
    return self;
}

- (BOOL)checkDeadlineInContext:(JSContext *)ctx {
    if (atomic_load(&_stoppedAtomic)) {
        if (ctx) {
            ctx.exception = [JSValue valueWithNewErrorFromMessage:@"Script execution stopped" inContext:ctx];
        }
        return NO;
    }
    if (atomic_load(&_timedOutAtomic) || (self.deadline > 0 && CFAbsoluteTimeGetCurrent() > self.deadline)) {
        atomic_store(&_timedOutAtomic, YES);
        if (ctx) {
            ctx.exception = [JSValue valueWithNewErrorFromMessage:@"Script execution timed out" inContext:ctx];
        }
        return NO;
    }
    return YES;
}

- (void)armWatchdogForTimeout:(NSTimeInterval)timeoutSeconds {
    atomic_store(&_timedOutAtomic, NO);
    self.deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds;
    JSContext *ctx = self.context;
    if (!ctx) return;
    JSContextGroupRef group = JSContextGetGroup(ctx.JSGlobalContextRef);
    if (group && gLCJSSetExecutionTimeLimit) {
        gLCJSSetExecutionTimeLimit(group, (double)timeoutSeconds, LCScriptWatchdogShouldTerminate, &_timedOutAtomic);
    }
}

- (void)clearWatchdog {
    self.deadline = 0;
    JSContext *ctx = self.context;
    if (!ctx) return;
    JSContextGroupRef group = JSContextGetGroup(ctx.JSGlobalContextRef);
    if (group && gLCJSClearExecutionTimeLimit) {
        gLCJSClearExecutionTimeLimit(group);
    } else if (group && gLCJSSetExecutionTimeLimit) {
        gLCJSSetExecutionTimeLimit(group, 1e9, NULL, NULL);
    }
}

- (NSUInteger)stopOwnedHooks {
    NSMutableArray<LCDebugScriptHookEntry *> *hooksToStop = [NSMutableArray array];
    os_unfair_lock_lock(&_sessionLock);
    // Keep entries in ownedHooks until teardownJSOnScriptQueue removes their JSManagedValue references.
    for (LCDebugScriptHookEntry *entry in self.ownedHooks) {
        if (!entry.stopped) {
            entry.stopped = YES;
            [hooksToStop addObject:entry];
        }
    }
    os_unfair_lock_unlock(&_sessionLock);

    NSUInteger stopped = 0;
    LCDebugMethodTracer *tracer = [LCDebugMethodTracer shared];
    for (LCDebugScriptHookEntry *entry in hooksToStop) {
        if (entry.className.length > 0 && entry.selectorName.length > 0) {
            if ([tracer stopTracingClassName:entry.className selectorName:entry.selectorName]) {
                stopped++;
            }
        }
    }
    return stopped;
}

- (void)teardownJSOnScriptQueue {
    atomic_store(&_stoppedAtomic, YES);
    [self clearWatchdog];

    JSVirtualMachine *vm = self.vm;
    os_unfair_lock_lock(&_sessionLock);
    NSArray<LCDebugScriptHookEntry *> *remaining = [self.ownedHooks copy];
    os_unfair_lock_unlock(&_sessionLock);

    // Always remove all JSManagedValue references from vm BEFORE clearing self.ownedHooks.
    if (vm) {
        for (LCDebugScriptHookEntry *entry in remaining) {
            if (entry.onEnter) {
                [vm removeManagedReference:entry.onEnter withOwner:self];
                entry.onEnter = nil;
            }
            if (entry.onLeave) {
                [vm removeManagedReference:entry.onLeave withOwner:self];
                entry.onLeave = nil;
            }
        }
    }

    os_unfair_lock_lock(&_sessionLock);
    [self.ownedHooks removeAllObjects];
    os_unfair_lock_unlock(&_sessionLock);

    self.onEvent = nil;
    self.context = nil;
    self.vm = nil;
}

- (NSArray<NSDictionary *> *)hookSummaries {
    os_unfair_lock_lock(&_sessionLock);
    NSArray<LCDebugScriptHookEntry *> *copy = [self.ownedHooks copy];
    os_unfair_lock_unlock(&_sessionLock);
    NSMutableArray<NSDictionary *> *outArr = [NSMutableArray arrayWithCapacity:copy.count];
    for (LCDebugScriptHookEntry *entry in copy) {
        if (!entry.stopped) {
            [outArr addObject:[entry summaryDictionary]];
        }
    }
    return outArr;
}

- (NSDictionary *)summaryDictionary {
    NSArray<NSDictionary *> *hooks = [self hookSummaries];
    return @{
        @"scriptId": self.scriptID ?: @"",
        @"startedAt": @(self.startedAt),
        @"persistent": @(self.persistent),
        @"hookCount": @(hooks.count),
        @"hooks": hooks,
        @"eventCount": @(atomic_load(&_eventCountAtomic)),
        @"sourcePreview": self.sourcePreview ?: @""
    };
}

@end

// MARK: - LCDebugScriptEngine

@interface LCDebugScriptEngine () {
    os_unfair_lock _stateLock;
    _Atomic uint64_t _scriptSeq;
    _Atomic uint64_t _hookSeq;
}
@property (nonatomic, strong) dispatch_queue_t scriptQueue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, LCDebugScriptSession *> *activeSessions;
@property (nonatomic, copy, nullable) NSDictionary *(^driveBlock)(NSDictionary *payload);
@property (nonatomic, copy, nullable) NSDictionary *(^screenshotBlock)(NSDictionary *options);
@property (nonatomic, copy, nullable) NSArray *(^networkBlock)(NSUInteger limit);
@end

@implementation LCDebugScriptEngine

+ (instancetype)shared {
    static LCDebugScriptEngine *instance = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[LCDebugScriptEngine alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        LCScriptResolveWatchdogSymbolsOnce();
        _stateLock = OS_UNFAIR_LOCK_INIT;
        atomic_init(&_scriptSeq, 0);
        atomic_init(&_hookSeq, 0);
        _scriptQueue = dispatch_queue_create("com.kdt.livecontainer.debug.script", DISPATCH_QUEUE_SERIAL);
        _activeSessions = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)configureUIHandlersWithDriveBlock:(NSDictionary *(^)(NSDictionary *payload))driveBlock
                          screenshotBlock:(NSDictionary *(^)(NSDictionary *options))screenshotBlock
                              networkBlock:(NSArray *(^)(NSUInteger limit))networkBlock {
    os_unfair_lock_lock(&_stateLock);
    self.driveBlock = [driveBlock copy];
    self.screenshotBlock = [screenshotBlock copy];
    self.networkBlock = [networkBlock copy];
    os_unfair_lock_unlock(&_stateLock);
}

// MARK: - Bridge Installation

- (void)installBridgeInContext:(JSContext *)ctx session:(LCDebugScriptSession *)session {
    __weak typeof(self) weakSelf = self;
    __weak LCDebugScriptSession *weakSession = session;

    ctx.exceptionHandler = ^(JSContext *context, JSValue *exception) {
        (void)context;
        LCDebugScriptSession *s = weakSession;
        if (!s) return;
        s.lastException = LCJSFormatException(exception);
    };

    // 1. Console / console
    JSValue *consoleNS = [JSValue valueWithNewObjectInContext:ctx];
    void (^emitConsole)(NSString *level) = ^(NSString *level) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return;
        NSArray<JSValue *> *args = [JSContext currentArguments];
        NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:args.count];
        for (JSValue *arg in args) {
            [parts addObject:LCJSFormatConsoleArgument(arg)];
        }
        NSString *message = [parts componentsJoinedByString:@" "] ?: @"";
        CFAbsoluteTime ts = CFAbsoluteTimeGetCurrent();
        NSDictionary *entry = @{
            @"level": level ?: @"log",
            @"message": message,
            @"timestamp": @(ts)
        };
        os_unfair_lock_lock(&s->_sessionLock);
        if (s.consoleOutput.count < kLCScriptMaxConsoleEntries) {
            [s.consoleOutput addObject:entry];
        }
        os_unfair_lock_unlock(&s->_sessionLock);

        LCDebugScriptEventHandler handler = s.onEvent;
        if (handler) {
            atomic_fetch_add(&s->_eventCountAtomic, 1);
            handler(@{
                @"type": @"console",
                @"scriptId": s.scriptID ?: @"",
                @"level": level ?: @"log",
                @"message": message,
                @"timestamp": @(ts)
            });
        }
    };
    consoleNS[@"log"] = ^{ emitConsole(@"log"); };
    consoleNS[@"warn"] = ^{ emitConsole(@"warn"); };
    consoleNS[@"error"] = ^{ emitConsole(@"error"); };
    ctx[@"Console"] = consoleNS;
    ctx[@"console"] = consoleNS;

    // 2. ObjC namespace
    JSValue *objcNS = [JSValue valueWithNewObjectInContext:ctx];

    objcNS[@"classes"] = ^id(JSValue *queryVal, JSValue *imageFilterVal, JSValue *limitVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *query = LCJSOptionalString(queryVal);
        NSString *imageFilter = LCJSOptionalString(imageFilterVal);
        NSInteger rawLimit = LCJSOptionalInt(limitVal, 250);
        NSUInteger limit = (NSUInteger)MAX(1, MIN(1000, rawLimit));
        return [LCDebugRuntimeInspector searchObjCClassesWithQuery:query imageFilter:imageFilter limit:limit] ?: @[];
    };

    objcNS[@"inspectClass"] = ^id(JSValue *classNameVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *clsName = LCJSOptionalString(classNameVal);
        if (clsName.length == 0) {
            return @{ @"ok": @NO, @"error": @"className is required" };
        }
        return [LCDebugRuntimeInspector inspectObjCClassWithName:clsName] ?: @{};
    };

    objcNS[@"choose"] = ^id(JSValue *classNameVal, JSValue *optsVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *clsName = LCJSOptionalString(classNameVal);
        if (clsName.length == 0) {
            return @{ @"ok": @NO, @"error": @"className is required" };
        }
        BOOL includeSubclasses = NO;
        NSInteger rawLimit = 50;
        if (optsVal && !optsVal.isUndefined && !optsVal.isNull) {
            if (optsVal.isNumber) {
                rawLimit = LCJSOptionalInt(optsVal, 50);
            } else if (optsVal.isObject) {
                NSDictionary *opts = LCJSOptionalDict(optsVal);
                if (opts[@"subclasses"] != nil) {
                    includeSubclasses = [opts[@"subclasses"] boolValue];
                } else if (opts[@"includeSubclasses"] != nil) {
                    includeSubclasses = [opts[@"includeSubclasses"] boolValue];
                }
                if ([opts[@"limit"] isKindOfClass:NSNumber.class]) {
                    rawLimit = [opts[@"limit"] integerValue];
                }
            }
        }
        NSUInteger limit = (NSUInteger)MAX(1, MIN(500, rawLimit));
        return [LCDebugHeapScanner findInstancesOfClassNamed:clsName includeSubclasses:includeSubclasses limit:limit] ?: @{};
    };

    objcNS[@"inspect"] = ^id(JSValue *handleOrPtrVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *key = LCJSHandleOrAddressString(handleOrPtrVal);
        if (key.length == 0) {
            return @{ @"ok": @NO, @"error": @"handle or pointer address is required" };
        }
        return [[LCDebugObjectRegistry shared] inspectObjectForHandleOrAddress:key] ?: @{};
    };

    objcNS[@"get"] = ^id(JSValue *handleOrPtrVal, JSValue *keyPathVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *key = LCJSHandleOrAddressString(handleOrPtrVal);
        NSString *keyPath = LCJSOptionalString(keyPathVal);
        if (key.length == 0 || keyPath.length == 0) {
            return @{ @"ok": @NO, @"error": @"handle/address and keyPath are required" };
        }
        return [[LCDebugObjectRegistry shared] evaluateKVCPath:keyPath onHandleOrAddress:key] ?: @{};
    };

    objcNS[@"trace"] = ^id(JSValue *classNameVal, JSValue *selectorVal, JSValue *optsVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        LCDebugScriptEngine *engine = weakSelf;
        if (!s || !engine || ![s checkDeadlineInContext:curCtx]) return nil;

        NSString *clsName = LCJSOptionalString(classNameVal);
        NSString *selName = LCJSOptionalString(selectorVal);
        if (clsName.length == 0 || selName.length == 0) {
            return @{ @"ok": @NO, @"error": @"className and selector are required" };
        }

        JSValue *onEnterFn = nil;
        JSValue *onLeaveFn = nil;
        if (optsVal && !optsVal.isUndefined && !optsVal.isNull && optsVal.isObject) {
            JSValue *enterProp = optsVal[@"onEnter"];
            JSValue *leaveProp = optsVal[@"onLeave"];
            if (enterProp && !enterProp.isUndefined && !enterProp.isNull && enterProp.isObject) {
                onEnterFn = enterProp;
            }
            if (leaveProp && !leaveProp.isUndefined && !leaveProp.isNull && leaveProp.isObject) {
                onLeaveFn = leaveProp;
            }
        }

        uint64_t seq = atomic_fetch_add(&engine->_hookSeq, 1) + 1;
        NSString *hookID = [NSString stringWithFormat:@"hook-%llu", (unsigned long long)seq];

        LCDebugScriptHookEntry *entry = [[LCDebugScriptHookEntry alloc] init];
        entry.hookID = hookID;
        entry.className = clsName;
        entry.selectorName = selName;
        if (onEnterFn && s.vm) {
            JSManagedValue *mv = [JSManagedValue managedValueWithValue:onEnterFn];
            [s.vm addManagedReference:mv withOwner:s];
            entry.onEnter = mv;
        }
        if (onLeaveFn && s.vm) {
            JSManagedValue *mv = [JSManagedValue managedValueWithValue:onLeaveFn];
            [s.vm addManagedReference:mv withOwner:s];
            entry.onLeave = mv;
        }

        __weak LCDebugScriptSession *hookSession = s;
        __weak LCDebugScriptHookEntry *weakEntry = entry;
        __weak typeof(engine) hookEngine = engine;
        NSError *err = nil;
        NSDictionary *installed = [[LCDebugMethodTracer shared] startTracingClassName:clsName
                                                                         selectorName:selName
                                                                              onEvent:^(NSDictionary<NSString *, id> *event) {
            LCDebugScriptSession *liveSession = hookSession;
            LCDebugScriptEngine *liveEngine = hookEngine;
            if (!liveSession || !liveEngine || atomic_load(&liveSession->_stoppedAtomic)) {
                return;
            }
            LCDebugScriptEventHandler handler = liveSession.onEvent;
            if (handler) {
                atomic_fetch_add(&liveSession->_eventCountAtomic, 1);
                handler(@{
                    @"type": @"trace",
                    @"scriptId": liveSession.scriptID ?: @"",
                    @"hookId": hookID,
                    @"trace": event ?: @{},
                    @"timestamp": @(CFAbsoluteTimeGetCurrent())
                });
            }

            LCDebugScriptHookEntry *liveEntry = weakEntry;
            if (!liveEntry || (!liveEntry.onEnter && !liveEntry.onLeave)) {
                return;
            }
            // NEVER run user JS synchronously on the traced thread (which may be main thread).
            dispatch_async(liveEngine.scriptQueue, ^{
                if (atomic_load(&liveSession->_stoppedAtomic)) return;
                JSContext *cbCtx = liveSession.context;
                if (!cbCtx) return;

                liveSession.lastException = nil;
                [liveSession armWatchdogForTimeout:kLCScriptCallbackTimeoutSeconds];
                @autoreleasepool {
                    JSValue *enterVal = liveEntry.onEnter.value;
                    if (enterVal && !enterVal.isUndefined && !enterVal.isNull) {
                        [enterVal callWithArguments:@[ event ?: @{} ]];
                    }
                    if (!atomic_load(&liveSession->_timedOutAtomic) && !atomic_load(&liveSession->_stoppedAtomic)) {
                        JSValue *leaveVal = liveEntry.onLeave.value;
                        if (leaveVal && !leaveVal.isUndefined && !leaveVal.isNull) {
                            [leaveVal callWithArguments:@[ event ?: @{} ]];
                        }
                    }
                }
                [liveSession clearWatchdog];

                NSString *cbErr = liveSession.lastException;
                if (cbErr.length > 0) {
                    liveSession.lastException = nil;
                    cbCtx.exception = nil;
                    LCDebugScriptEventHandler errHandler = liveSession.onEvent;
                    if (errHandler) {
                        errHandler(@{
                            @"type": @"error",
                            @"scriptId": liveSession.scriptID ?: @"",
                            @"hookId": hookID,
                            @"error": cbErr,
                            @"timestamp": @(CFAbsoluteTimeGetCurrent())
                        });
                    }
                }
            });
        }
                                                                                error:&err];
        if (!installed) {
            if (s.vm) {
                if (entry.onEnter) [s.vm removeManagedReference:entry.onEnter withOwner:s];
                if (entry.onLeave) [s.vm removeManagedReference:entry.onLeave withOwner:s];
            }
            return @{
                @"ok": @NO,
                @"error": err.localizedDescription ?: @"Failed to install trace hook"
            };
        }

        os_unfair_lock_lock(&s->_sessionLock);
        [s.ownedHooks addObject:entry];
        os_unfair_lock_unlock(&s->_sessionLock);

        return @{
            @"ok": @YES,
            @"hookId": hookID,
            @"trace": installed
        };
    };

    objcNS[@"untrace"] = ^id(JSValue *classNameVal, JSValue *selectorVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *clsName = LCJSOptionalString(classNameVal);
        NSString *selName = LCJSOptionalString(selectorVal);
        if (clsName.length == 0 || selName.length == 0) {
            return @{ @"ok": @NO, @"error": @"className and selector are required" };
        }
        BOOL stopped = [[LCDebugMethodTracer shared] stopTracingClassName:clsName selectorName:selName];
        os_unfair_lock_lock(&s->_sessionLock);
        NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
        for (NSUInteger i = 0; i < s.ownedHooks.count; i++) {
            LCDebugScriptHookEntry *e = s.ownedHooks[i];
            if ([e.className isEqualToString:clsName] && [e.selectorName isEqualToString:selName]) {
                if (s.vm) {
                    if (e.onEnter) [s.vm removeManagedReference:e.onEnter withOwner:s];
                    if (e.onLeave) [s.vm removeManagedReference:e.onLeave withOwner:s];
                }
                [toRemove addIndex:i];
            }
        }
        if (toRemove.count > 0) {
            [s.ownedHooks removeObjectsAtIndexes:toRemove];
        }
        os_unfair_lock_unlock(&s->_sessionLock);
        return @{
            @"ok": @(stopped),
            @"className": clsName,
            @"selector": selName
        };
    };

    ctx[@"ObjC"] = objcNS;

    // 3. UI namespace
    JSValue *uiNS = [JSValue valueWithNewObjectInContext:ctx];

    uiNS[@"tree"] = ^id(JSValue *maxDepthVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSInteger depth = LCJSOptionalInt(maxDepthVal, 18);
        depth = MAX(1, MIN(32, depth));
        return [LCDebugRuntimeInspector captureRichViewHierarchyWithMaxDepth:depth] ?: @{};
    };

    uiNS[@"find"] = ^id(JSValue *queryVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        LCDebugScriptEngine *engine = weakSelf;
        if (!s || !engine || ![s checkDeadlineInContext:curCtx]) return nil;
        NSDictionary *(^shotBlock)(NSDictionary *) = nil;
        os_unfair_lock_lock(&engine->_stateLock);
        shotBlock = engine.screenshotBlock;
        os_unfair_lock_unlock(&engine->_stateLock);
        if (!shotBlock) return @[];

        NSDictionary *snap = shotBlock(@{ @"tree": @YES, @"image": @NO });
        NSArray *elements = [snap[@"elements"] isKindOfClass:NSArray.class] ? snap[@"elements"] : @[];
        NSString *query = [LCJSOptionalString(queryVal) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (query.length == 0) {
            return elements;
        }
        NSMutableArray *matches = [NSMutableArray array];
        for (id item in elements) {
            if (![item isKindOfClass:NSDictionary.class]) continue;
            NSDictionary *el = (NSDictionary *)item;
            NSString *label = [el[@"label"] isKindOfClass:NSString.class] ? el[@"label"] : @"";
            NSString *ident = [el[@"identifier"] isKindOfClass:NSString.class] ? el[@"identifier"] : @"";
            NSString *role = [el[@"role"] isKindOfClass:NSString.class] ? el[@"role"] : @"";
            NSString *val = [el[@"value"] isKindOfClass:NSString.class] ? el[@"value"] : @"";
            if ([label localizedCaseInsensitiveContainsString:query] ||
                [ident localizedCaseInsensitiveContainsString:query] ||
                [role localizedCaseInsensitiveContainsString:query] ||
                [val localizedCaseInsensitiveContainsString:query]) {
                [matches addObject:el];
            }
        }
        return matches;
    };

    uiNS[@"tap"] = ^id(JSValue *xVal, JSValue *yVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        LCDebugScriptEngine *engine = weakSelf;
        if (!s || !engine || ![s checkDeadlineInContext:curCtx]) return nil;
        if (!xVal || !xVal.isNumber || !yVal || !yVal.isNumber) {
            return @{ @"ok": @NO, @"error": @"Numeric x and y coordinates are required" };
        }
        NSDictionary *(^drive)(NSDictionary *) = nil;
        os_unfair_lock_lock(&engine->_stateLock);
        drive = engine.driveBlock;
        os_unfair_lock_unlock(&engine->_stateLock);
        if (!drive) return @{ @"ok": @NO, @"error": @"UI drive handler not configured" };
        return drive(@{ @"steps": @[ @{ @"action": @"tap_xy", @"x": @([xVal toDouble]), @"y": @([yVal toDouble]) } ] }) ?: @{};
    };

    uiNS[@"tapElement"] = ^id(JSValue *labelVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        LCDebugScriptEngine *engine = weakSelf;
        if (!s || !engine || ![s checkDeadlineInContext:curCtx]) return nil;
        NSDictionary *(^drive)(NSDictionary *) = nil;
        os_unfair_lock_lock(&engine->_stateLock);
        drive = engine.driveBlock;
        os_unfair_lock_unlock(&engine->_stateLock);
        if (!drive) return @{ @"ok": @NO, @"error": @"UI drive handler not configured" };
        NSDictionary *step = nil;
        if (labelVal && labelVal.isNumber) {
            step = @{ @"action": @"tap", @"index": @(LCJSOptionalInt(labelVal, -1)) };
        } else {
            NSString *label = LCJSOptionalString(labelVal);
            if (label.length == 0) return @{ @"ok": @NO, @"error": @"label or element index is required" };
            step = @{ @"action": @"tap", @"label": label };
        }
        return drive(@{ @"steps": @[ step ] }) ?: @{};
    };

    uiNS[@"type"] = ^id(JSValue *textVal, JSValue *targetVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        LCDebugScriptEngine *engine = weakSelf;
        if (!s || !engine || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *text = LCJSOptionalString(textVal);
        if (!text) return @{ @"ok": @NO, @"error": @"text string is required" };
        NSDictionary *(^drive)(NSDictionary *) = nil;
        os_unfair_lock_lock(&engine->_stateLock);
        drive = engine.driveBlock;
        os_unfair_lock_unlock(&engine->_stateLock);
        if (!drive) return @{ @"ok": @NO, @"error": @"UI drive handler not configured" };
        NSMutableDictionary *step = [@{ @"action": @"type", @"text": text } mutableCopy];
        if (targetVal && !targetVal.isUndefined && !targetVal.isNull) {
            if (targetVal.isNumber) {
                step[@"index"] = @(LCJSOptionalInt(targetVal, -1));
            } else if (targetVal.isString) {
                step[@"label"] = [targetVal toString];
            } else if (targetVal.isObject) {
                NSDictionary *opts = LCJSOptionalDict(targetVal);
                if (opts[@"label"]) step[@"label"] = opts[@"label"];
                if (opts[@"index"]) step[@"index"] = opts[@"index"];
                if (opts[@"clear"]) step[@"clear"] = opts[@"clear"];
            }
        }
        return drive(@{ @"steps": @[ step ] }) ?: @{};
    };

    uiNS[@"scroll"] = ^id(JSValue *dirVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        LCDebugScriptEngine *engine = weakSelf;
        if (!s || !engine || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *dir = LCJSOptionalString(dirVal) ?: @"down";
        NSDictionary *(^drive)(NSDictionary *) = nil;
        os_unfair_lock_lock(&engine->_stateLock);
        drive = engine.driveBlock;
        os_unfair_lock_unlock(&engine->_stateLock);
        if (!drive) return @{ @"ok": @NO, @"error": @"UI drive handler not configured" };
        return drive(@{ @"steps": @[ @{ @"action": @"scroll", @"direction": dir } ] }) ?: @{};
    };

    uiNS[@"screenshot"] = ^id(JSValue *optsVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        LCDebugScriptEngine *engine = weakSelf;
        if (!s || !engine || ![s checkDeadlineInContext:curCtx]) return nil;
        NSDictionary *(^shotBlock)(NSDictionary *) = nil;
        os_unfair_lock_lock(&engine->_stateLock);
        shotBlock = engine.screenshotBlock;
        os_unfair_lock_unlock(&engine->_stateLock);
        if (!shotBlock) return @{ @"ok": @NO, @"error": @"UI screenshot handler not configured" };
        NSDictionary *opts = LCJSOptionalDict(optsVal) ?: @{};
        return shotBlock(opts) ?: @{};
    };

    ctx[@"UI"] = uiNS;

    // 4. Memory namespace (read-only)
    JSValue *memoryNS = [JSValue valueWithNewObjectInContext:ctx];

    memoryNS[@"read"] = ^id(JSValue *addrVal, JSValue *lenVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *addr = LCJSHandleOrAddressString(addrVal);
        if (addr.length == 0) {
            return @{ @"ok": @NO, @"error": @"address is required" };
        }
        NSInteger len = LCJSOptionalInt(lenVal, 64);
        return [LCDebugMemoryPeek peekWithAddressString:addr imageName:nil unslidOffsetString:nil length:len] ?: @{};
    };

    memoryNS[@"peekImage"] = ^id(JSValue *imageVal, JSValue *offsetVal, JSValue *lenVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *image = LCJSOptionalString(imageVal);
        NSString *offset = LCJSHandleOrAddressString(offsetVal);
        if (image.length == 0 || offset.length == 0) {
            return @{ @"ok": @NO, @"error": @"image and unslidOffset are required" };
        }
        NSInteger len = LCJSOptionalInt(lenVal, 64);
        return [LCDebugMemoryPeek peekWithAddressString:nil imageName:image unslidOffsetString:offset length:len] ?: @{};
    };

    ctx[@"Memory"] = memoryNS;

    // 5. Modules namespace
    JSValue *modulesNS = [JSValue valueWithNewObjectInContext:ctx];

    modulesNS[@"list"] = ^id(void) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        return [LCDebugRuntimeInspector captureLoadedDylibs] ?: @[];
    };

    modulesNS[@"find"] = ^id(JSValue *nameVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *query = [LCJSOptionalString(nameVal) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (query.length == 0) return nil;
        NSArray<NSDictionary *> *images = [LCDebugRuntimeInspector captureLoadedDylibs];
        NSDictionary *substringMatch = nil;
        for (NSDictionary *img in images) {
            NSString *name = [img[@"name"] isKindOfClass:NSString.class] ? img[@"name"] : @"";
            NSString *path = [img[@"path"] isKindOfClass:NSString.class] ? img[@"path"] : @"";
            if ([name caseInsensitiveCompare:query] == NSOrderedSame) {
                return img;
            }
            if (!substringMatch &&
                ([name localizedCaseInsensitiveContainsString:query] || [path localizedCaseInsensitiveContainsString:query])) {
                substringMatch = img;
            }
        }
        return substringMatch;
    };

    ctx[@"Modules"] = modulesNS;

    // 6. Net namespace
    JSValue *netNS = [JSValue valueWithNewObjectInContext:ctx];

    netNS[@"recent"] = ^id(JSValue *limitVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        LCDebugScriptEngine *engine = weakSelf;
        if (!s || !engine || ![s checkDeadlineInContext:curCtx]) return nil;
        NSArray *(^netBlock)(NSUInteger) = nil;
        os_unfair_lock_lock(&engine->_stateLock);
        netBlock = engine.networkBlock;
        os_unfair_lock_unlock(&engine->_stateLock);
        if (!netBlock) return @[];
        NSInteger rawLimit = LCJSOptionalInt(limitVal, 50);
        NSUInteger limit = (NSUInteger)MAX(1, MIN(1000, rawLimit));
        return netBlock(limit) ?: @[];
    };

    ctx[@"Net"] = netNS;

    // 7. Notifications namespace
    JSValue *notifNS = [JSValue valueWithNewObjectInContext:ctx];

    notifNS[@"observers"] = ^id(JSValue *optsVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSDictionary *opts = LCJSOptionalDict(optsVal);
        BOOL appOnly = (opts[@"appOnly"] != nil) ? [opts[@"appOnly"] boolValue] : YES;
        BOOL leakedOnly = (opts[@"leakedOnly"] != nil) ? [opts[@"leakedOnly"] boolValue] : NO;
        NSInteger rawLimit = [opts[@"limit"] isKindOfClass:NSNumber.class] ? [opts[@"limit"] integerValue] : 100;
        NSUInteger limit = (NSUInteger)MAX(1, MIN(1000, rawLimit));
        return [LCDebugNotificationRegistry captureObserversAppOnly:appOnly leakedOnly:leakedOnly limit:limit] ?: @{};
    };

    ctx[@"Notifications"] = notifNS;

    // 8. DB namespace
    JSValue *dbNS = [JSValue valueWithNewObjectInContext:ctx];

    dbNS[@"list"] = ^id(void) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        return [LCDebugDatabaseInspector listSandboxDatabases] ?: @{};
    };

    dbNS[@"query"] = ^id(JSValue *pathVal, JSValue *sqlVal, JSValue *maxRowsVal) {
        JSContext *curCtx = [JSContext currentContext];
        LCDebugScriptSession *s = weakSession;
        if (!s || ![s checkDeadlineInContext:curCtx]) return nil;
        NSString *dbPath = LCJSOptionalString(pathVal);
        NSString *sql = LCJSOptionalString(sqlVal);
        if (dbPath.length == 0 || sql.length == 0) {
            return @{ @"ok": @NO, @"error": @"database path and sql query are required" };
        }
        NSInteger rawMax = LCJSOptionalInt(maxRowsVal, 100);
        NSUInteger maxRows = (NSUInteger)MAX(1, MIN(1000, rawMax));
        return [LCDebugDatabaseInspector executeReadOnlySQL:sql onDatabasePath:dbPath maxRows:maxRows] ?: @{};
    };

    ctx[@"DB"] = dbNS;
}

// MARK: - Evaluation & Lifecycle

- (NSDictionary *)evaluateScript:(NSString *)source
                    persistHooks:(BOOL)persistHooks
                  timeoutSeconds:(NSTimeInterval)timeoutSeconds
                         onEvent:(nullable LCDebugScriptEventHandler)onEvent {
    if (![source isKindOfClass:NSString.class] || source.length == 0) {
        return @{ @"ok": @NO, @"error": @"Script source cannot be empty" };
    }
    if (source.length > kLCScriptMaxSourceLength) {
        return @{ @"ok": @NO, @"error": @"Script source exceeds 256 KB size limit" };
    }
    if (NSThread.isMainThread) {
        return @{ @"ok": @NO, @"error": @"Script engine cannot execute synchronously on the main thread" };
    }

    NSTimeInterval clampedTimeout = timeoutSeconds;
    if (isnan(clampedTimeout) || isinf(clampedTimeout) || clampedTimeout <= 0) {
        clampedTimeout = kLCScriptDefaultTimeoutSeconds;
    }
    clampedTimeout = MAX(kLCScriptMinTimeoutSeconds, MIN(kLCScriptMaxTimeoutSeconds, clampedTimeout));

    if (persistHooks) {
        os_unfair_lock_lock(&_stateLock);
        NSUInteger activeCount = self.activeSessions.count;
        os_unfair_lock_unlock(&_stateLock);
        if (activeCount >= kLCScriptMaxActiveSessions) {
            return @{
                @"ok": @NO,
                @"error": [NSString stringWithFormat:@"Maximum active persistent scripts (%lu) reached. Stop an existing script first.", (unsigned long)kLCScriptMaxActiveSessions]
            };
        }
    }

    uint64_t seq = atomic_fetch_add(&_scriptSeq, 1) + 1;
    NSString *scriptID = [NSString stringWithFormat:@"scr-%llu", (unsigned long long)seq];
    LCDebugScriptSession *session = [[LCDebugScriptSession alloc] initWithScriptID:scriptID
                                                                            source:source
                                                                        persistent:persistHooks
                                                                           onEvent:onEvent];

    __block NSDictionary *response = nil;
    dispatch_sync(self.scriptQueue, ^{
        @autoreleasepool {
            CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();

            JSVirtualMachine *vm = [[JSVirtualMachine alloc] init];
            JSContext *ctx = [[JSContext alloc] initWithVirtualMachine:vm];
            session.vm = vm;
            session.context = ctx;
            [self installBridgeInContext:ctx session:session];

            [session armWatchdogForTimeout:clampedTimeout];
            JSValue *evalResult = [ctx evaluateScript:source];
            [session clearWatchdog];

            double elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
            BOOL timedOut = atomic_load(&session->_timedOutAtomic);
            NSString *errorMsg = session.lastException;
            if (timedOut && errorMsg.length == 0) {
                errorMsg = [NSString stringWithFormat:@"Script execution timed out after %.1fs", clampedTimeout];
            }

            id sanitizedResult = NSNull.null;
            if (!timedOut && errorMsg.length == 0 && evalResult && !evalResult.isUndefined && !evalResult.isNull) {
                sanitizedResult = LCScriptSanitizeJSONValue([evalResult toObject], 0);
            }

            os_unfair_lock_lock(&session->_sessionLock);
            NSArray<NSDictionary *> *consoleCopy = [session.consoleOutput copy];
            os_unfair_lock_unlock(&session->_sessionLock);

            BOOL ok = (!timedOut && errorMsg.length == 0);
            BOOL keptAlive = NO;
            NSArray<NSDictionary *> *hooksSummary = [session hookSummaries];

            if (persistHooks && ok) {
                os_unfair_lock_lock(&self->_stateLock);
                self.activeSessions[scriptID] = session;
                os_unfair_lock_unlock(&self->_stateLock);
                keptAlive = YES;
            } else {
                // Automatic hook cleanup for one-shot eval or failed persistent start.
                [session stopOwnedHooks];
                [session teardownJSOnScriptQueue];
            }

            NSMutableDictionary *res = [@{
                @"ok": @(ok),
                @"scriptId": scriptID,
                @"persistent": @(keptAlive),
                @"timedOut": @(timedOut),
                @"durationMs": @(round(elapsedMs * 1000.0) / 1000.0),
                @"result": sanitizedResult ?: NSNull.null,
                @"console": consoleCopy ?: @[],
                @"hooks": keptAlive ? hooksSummary : @[]
            } mutableCopy];
            if (errorMsg.length > 0) {
                res[@"error"] = errorMsg;
            }
            response = [res copy];
        }
    });

    return response ?: @{ @"ok": @NO, @"error": @"Script evaluation failed" };
}

- (NSDictionary *)startPersistentScript:(NSString *)source
                         timeoutSeconds:(NSTimeInterval)timeoutSeconds
                                onEvent:(nullable LCDebugScriptEventHandler)onEvent {
    return [self evaluateScript:source persistHooks:YES timeoutSeconds:timeoutSeconds onEvent:onEvent];
}

- (NSDictionary *)listActiveScripts {
    os_unfair_lock_lock(&_stateLock);
    NSArray<LCDebugScriptSession *> *sessions = [self.activeSessions.allValues copy];
    os_unfair_lock_unlock(&_stateLock);

    NSArray<LCDebugScriptSession *> *sorted = [sessions sortedArrayUsingComparator:^NSComparisonResult(LCDebugScriptSession *a, LCDebugScriptSession *b) {
        if (a.startedAt < b.startedAt) return NSOrderedAscending;
        if (a.startedAt > b.startedAt) return NSOrderedDescending;
        return NSOrderedSame;
    }];

    NSMutableArray<NSDictionary *> *list = [NSMutableArray arrayWithCapacity:sorted.count];
    for (LCDebugScriptSession *s in sorted) {
        [list addObject:[s summaryDictionary]];
    }
    return @{
        @"ok": @YES,
        @"count": @(list.count),
        @"scripts": list
    };
}

- (NSDictionary *)stopScriptWithID:(nullable NSString *)scriptID stopAll:(BOOL)stopAll {
    NSMutableArray<LCDebugScriptSession *> *targets = [NSMutableArray array];
    NSUInteger remaining = 0;

    os_unfair_lock_lock(&_stateLock);
    if (stopAll || scriptID.length == 0) {
        [targets addObjectsFromArray:self.activeSessions.allValues];
        [self.activeSessions removeAllObjects];
    } else {
        LCDebugScriptSession *found = self.activeSessions[scriptID];
        if (found) {
            [targets addObject:found];
            [self.activeSessions removeObjectForKey:scriptID];
        }
    }
    remaining = self.activeSessions.count;
    os_unfair_lock_unlock(&_stateLock);

    NSUInteger stoppedHooks = 0;
    for (LCDebugScriptSession *session in targets) {
        atomic_store(&session->_stoppedAtomic, YES);
        stoppedHooks += [session stopOwnedHooks];
    }

    if (targets.count > 0) {
        dispatch_async(self.scriptQueue, ^{
            for (LCDebugScriptSession *session in targets) {
                [session teardownJSOnScriptQueue];
            }
        });
    }

    return @{
        @"ok": @YES,
        @"stoppedScripts": @(targets.count),
        @"stoppedHooks": @(stoppedHooks),
        @"activeCount": @(remaining)
    };
}

@end
