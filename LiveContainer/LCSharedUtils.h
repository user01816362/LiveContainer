@import Foundation;

NS_ASSUME_NONNULL_BEGIN

@interface LCSharedUtils : NSObject
+ (nullable NSString *)teamIdentifier;
+ (nullable NSString *)appGroupID;
+ (nullable NSURL *)appGroupPath;
+ (nullable NSString *)hostKeychainAccessGroup;
+ (nullable NSData *)certificateData;
+ (nullable NSString *)certificatePassword;
+ (BOOL)isJITLessConfigured;
+ (void)saveCertificateData:(NSData *)certData password:(NSString *)password;
+ (void)clearCertificateData;
+ (void)migrateCertificateToHostKeychainIfNeeded;
+ (nullable NSUUID *)webKitStoreIdentifierForContainerUUID:(NSString *)dataUUID;
+ (void)removeWebKitDataStoreForContainerUUID:(NSString *)dataUUID;
+ (void)removeKeychainItemsForContainerUUID:(NSString *)dataUUID
                            keychainGroupId:(NSInteger)keychainGroupId
                            wipeEntireGroup:(BOOL)wipeEntireGroup;
+ (BOOL)launchToGuestAppWithClassicMode:(NSUInteger)classicMode;
+ (BOOL)launchToGuestAppWithURL:(NSURL *)url;
+ (void)setWebPageUrlForNextLaunch:(nullable NSString *)urlString;
+ (BOOL)isLCSchemeInUse:(NSString *)lc;
+ (nullable NSString *)getContainerUsingLCSchemeWithFolderName:(nullable NSString *)folderName;
+ (void)setContainerUsingByLC:(NSString *)lc folderName:(NSString *)folderName auditToken:(uint64_t)val57;
+ (void)moveSharedAppFolderBack;
+ (nullable NSBundle *)findBundleWithBundleId:(NSString *)bundleId isSharedAppOut:(nullable bool *)isSharedAppOut;
+ (void)dumpPreferenceToPath:(NSString *)plistLocationTo dataUUID:(NSString *)dataUUID;
+ (nullable NSString *)findDefaultContainerWithBundleId:(NSString *)bundleId;
+ (nullable NSArray<NSString *> *)lcUnorderedUrlSchemes;
+ (nullable NSArray<NSString *> *)lcUrlSchemes;
+ (void)cacheProcessEnvironmentPaths;
+ (nullable NSString *)cachedLcHomePath;
+ (nullable NSString *)cachedLpHomePath;
+ (nullable NSString *)cachedGlobalModulesFolderPath;
+ (void)ensureContainerDirectoriesAtPath:(nullable NSString *)containerPath;
+ (void)wipeStrictContainerIfNeededAtPath:(nullable NSString *)containerPath force:(BOOL)force;
+ (void)wipeStrictContainerForDataUUIDIfNeeded:(nullable NSString *)dataUUID;
+ (nullable NSDictionary *)containerInfoForDataUUID:(NSString *)dataUUID;
@end

NS_ASSUME_NONNULL_END
