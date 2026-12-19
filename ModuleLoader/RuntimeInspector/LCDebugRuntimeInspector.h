//
//  LCDebugRuntimeInspector.h
//  ModuleLoader
//
//  100% JIT-less read-only runtime, dyld, Objective-C metadata, and sandbox/keychain
//  diagnostics inspector for LiveContainer Debug Agent.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCDebugRuntimeInspector : NSObject

/// Captures loaded Mach-O images with base address, ASLR slide, LC_UUID, path, name, and isSystem flag.
+ (NSArray<NSDictionary<NSString *, id> *> *)captureLoadedDylibs;

/// Searches Objective-C classes matching an optional case-insensitive name substring and optional
/// image path substring filter (via `class_getImageName`), capped cleanly.
+ (NSArray<NSString *> *)searchObjCClassesWithQuery:(nullable NSString *)query
                                        imageFilter:(nullable NSString *)imageFilter;

/// Searches Objective-C classes with an explicit result limit (1...1000).
+ (NSArray<NSString *> *)searchObjCClassesWithQuery:(nullable NSString *)query
                                        imageFilter:(nullable NSString *)imageFilter
                                              limit:(NSUInteger)limit;

/// Inspects an Objective-C class, returning both instance (`-`) and class (`+`) methods with
/// selector, typeEncoding, IMP hex address, dladdr image/offset/symbol, protocols, properties
/// (with attributes), and ivars (with typeEncoding and byte offset).
+ (NSDictionary<NSString *, id> *)inspectObjCClassWithName:(NSString *)className;

/// Captures read-only runtime diagnostics across all 5 Keychain item classes, cookies, URLCache,
/// UIPasteboard metadata (metadata-only, no content snooping), NSBundle.mainBundle info summary,
/// and NSProcessInfo telemetry.
+ (NSDictionary<NSString *, id> *)captureRuntimeDiagnosticsRedacted:(BOOL)redact;

/// Captures the upgraded `/api/sandbox` summary (home, files, UserDefaults, all 5 Keychain classes,
/// plus cookies, URLCache, pasteboard metadata, bundleInfo, and processInfo).
+ (NSDictionary<NSString *, id> *)captureSandboxSummaryRedacted:(BOOL)redact;

/// Captures a rich view hierarchy across all visible guest UIWindows on the main queue,
/// registering UIViews and owning UIViewControllers in LCDebugObjectRegistry.
+ (NSDictionary *)captureRichViewHierarchyWithMaxDepth:(NSInteger)maxDepth;

@end

NS_ASSUME_NONNULL_END
