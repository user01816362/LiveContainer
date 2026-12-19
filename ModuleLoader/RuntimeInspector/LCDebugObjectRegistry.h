//
//  LCDebugObjectRegistry.h
//  ModuleLoader
//
//  Clean-room AGPL-3.0 runtime object validation, bounded handle registry,
//  live ivar/property inspection, and safe read-only KVC traversal.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT BOOL LCDebugIsValidObjCObject(const void * _Nullable ptr);

@interface LCDebugObjectRegistry : NSObject
+ (instancetype)shared;
- (NSString *)registerObject:(id)obj;
- (nullable id)objectForHandle:(NSString *)handle;
- (nullable id)resolveHandleOrAddress:(NSString *)handleOrAddr;
- (NSDictionary *)inspectObjectForHandleOrAddress:(NSString *)handleOrAddr;
- (NSDictionary *)evaluateKVCPath:(NSString *)keyPath onHandleOrAddress:(NSString *)handleOrAddr;
@end

NS_ASSUME_NONNULL_END
