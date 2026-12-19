//
//  LCDebugMethodTracer.h
//  ModuleLoader
//
//  100% JIT-less, read-only Objective-C method call tracer for LiveContainer Debug Agent.
//  Uses imp_implementationWithBlock with strict type-encoding validation (void/id/integer
//  returns and 0..4 pointer/scalar args) and never alters call semantics or return values.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^LCDebugTraceEventHandler)(NSDictionary<NSString *, id> *event);

@interface LCDebugMethodTracer : NSObject

+ (instancetype)shared;

/// Starts a read-only trace hook on `className` and `selectorName` (optionally prefixed with
/// `-` for instance method or `+` for class method). Returns metadata about the installed trace
/// on success, or nil with `outError` populated on failure.
- (nullable NSDictionary<NSString *, id> *)startTracingClassName:(NSString *)className
                                                    selectorName:(NSString *)selectorName
                                                         onEvent:(nullable LCDebugTraceEventHandler)onEvent
                                                           error:(NSError * _Nullable * _Nullable)outError;

/// Stops a specific trace hook and restores its original IMP. Returns YES if a matching hook was stopped.
- (BOOL)stopTracingClassName:(NSString *)className
                selectorName:(NSString *)selectorName;

/// Stops all active trace hooks and restores their original IMPs. Returns the number of hooks stopped.
- (NSUInteger)stopAllTraces;

/// Returns a thread-safe snapshot of recent trace events (ring buffer, up to 250 entries).
- (NSArray<NSDictionary<NSString *, id> *> *)snapshotTraceEvents;

/// Returns a thread-safe summary of currently active trace hooks.
- (NSArray<NSDictionary<NSString *, id> *> *)activeTracesSummary;

/// Clears the buffered trace event ring buffer without stopping active hooks.
- (void)clearTraceEvents;

@end

NS_ASSUME_NONNULL_END
