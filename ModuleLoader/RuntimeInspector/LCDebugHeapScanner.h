//
//  LCDebugHeapScanner.h
//  ModuleLoader
//
//  Clean-room AGPL-3.0 100% JIT-less Darwin malloc-zone heap scanner.
//  Never allocates ObjC/Swift objects while holding malloc zone locks.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCDebugHeapScanner : NSObject
+ (NSDictionary *)findInstancesOfClassNamed:(NSString *)className includeSubclasses:(BOOL)includeSubclasses limit:(NSUInteger)limit;
+ (NSDictionary *)captureHeapSnapshotAppOnly:(BOOL)appOnly limit:(NSUInteger)limit;
+ (NSDictionary *)findReferencesToHandleOrAddress:(NSString *)handleOrAddr limit:(NSUInteger)limit;
@end

NS_ASSUME_NONNULL_END
