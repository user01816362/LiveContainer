//
//  LCDebugDatabaseInspector.h
//  ModuleLoader
//
//  Clean-room AGPL-3.0 sandbox-jailed read-only SQLite database & file inspector.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LCDebugDatabaseInspector : NSObject
+ (NSDictionary *)listSandboxDatabases;
+ (NSDictionary *)executeReadOnlySQL:(NSString *)sql onDatabasePath:(NSString *)path maxRows:(NSUInteger)maxRows;
+ (NSDictionary *)listSandboxDirectoryAtRelativePath:(nullable NSString *)relPath;
+ (NSDictionary *)readSandboxFileAtRelativePath:(NSString *)relPath maxBytes:(NSUInteger)maxBytes;
@end

NS_ASSUME_NONNULL_END
