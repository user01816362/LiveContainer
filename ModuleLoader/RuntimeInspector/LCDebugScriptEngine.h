//
//  LCDebugScriptEngine.h
//  ModuleLoader
//
//  100% JIT-less JavaScriptCore (LLInt) developer scripting engine for LiveContainer Debug Agent.
//  Bridges legitimate read-only runtime, heap, database, notification, UI, and method-tracing
//  inspection primitives to sandboxed JSContexts with a two-layer execution watchdog.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^LCDebugScriptEventHandler)(NSDictionary *event);

@interface LCDebugScriptEngine : NSObject

+ (instancetype)shared;

- (void)configureUIHandlersWithDriveBlock:(NSDictionary *(^)(NSDictionary *payload))driveBlock
                          screenshotBlock:(NSDictionary *(^)(NSDictionary *options))screenshotBlock
                              networkBlock:(NSArray *(^)(NSUInteger limit))networkBlock;

- (NSDictionary *)evaluateScript:(NSString *)source
                    persistHooks:(BOOL)persistHooks
                  timeoutSeconds:(NSTimeInterval)timeoutSeconds
                         onEvent:(nullable LCDebugScriptEventHandler)onEvent;

- (NSDictionary *)startPersistentScript:(NSString *)source
                         timeoutSeconds:(NSTimeInterval)timeoutSeconds
                                onEvent:(nullable LCDebugScriptEventHandler)onEvent;

- (NSDictionary *)listActiveScripts;

- (NSDictionary *)stopScriptWithID:(nullable NSString *)scriptID stopAll:(BOOL)stopAll;

@end

NS_ASSUME_NONNULL_END
