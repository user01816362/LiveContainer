//
//  CodeSigner.m
//  codesign
//
//  Created by samsam on 1/15/26.
//

#import "CodeSigner.h"
#import <Security/Security.h>
#import "SecCodeSigner.h"
#import "SecStaticCode.h"
#import "LiveContainerSwiftUI-Swift.h"
#import <libkern/OSByteOrder.h>
#import <mach-o/fat.h>
#import <mach-o/loader.h>
#import <errno.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <stdio.h>
#import "AppleCerts.h"
#import "LCMachOUtils.h"

CFArrayRef SecCertificateCopyOrganizationalUnit(SecCertificateRef certificate);
CFAbsoluteTime SecCertificateNotValidAfter(SecCertificateRef certificate);

static NSError *securityError(OSStatus status, NSString *operation) {
    NSString *message = CFBridgingRelease(SecCopyErrorMessageString(status, NULL));
    NSString *description = [NSString stringWithFormat:@"%@ (%@)", operation, message ?: @(status)];
    return [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:@{NSLocalizedDescriptionKey: description}];
}

static _Atomic bool appleG3Installed = false;
static void installAppleDevelopmentIntermediate(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id intermediate;

        CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, Apple_Worldwide_Developer_Relations_Certification_Authority_G3, sizeof(Apple_Worldwide_Developer_Relations_Certification_Authority_G3), kCFAllocatorNull);
        intermediate = CFBridgingRelease(SecCertificateCreateWithData(NULL, data));
        if (data) CFRelease(data);

        if (intermediate) {
            NSDictionary *query = @{
                (__bridge id)kSecClass: (__bridge id)kSecClassCertificate,
                (__bridge id)kSecValueRef: intermediate
            };
            OSStatus status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
            if (status != errSecSuccess && status != errSecDuplicateItem) {
                NSLog(@"[LC] %@", securityError(status, @"Could not import the Apple development intermediate"));
            }
        }
        atomic_store(&appleG3Installed, true);
    });
}

static SecIdentityRef copyPKCS12Identity(NSData *data, NSString *password, NSError **error) CF_RETURNS_RETAINED {
    if (!data.length) {
        if (error) *error = securityError(errSecParam, @"Missing PKCS#12 data");
        return NULL;
    }

    NSError *parseError;
    SecIdentityRef identity = [LCPKCS12Parser identityWithData:data password:password ?: @"" error:&parseError];
    if (!identity && password.length) {
        // Existing certificate imports can have an empty password even when the store provides one.
        identity = [LCPKCS12Parser identityWithData:data password:@"" error:nil];
    }
    if (identity) {
        CFRetain(identity);
    } else if (error) {
        *error = parseError ?: securityError(errSecDecode, @"Could not parse the PKCS#12 signing identity");
    }
    return identity;
}

static BOOL isMachOExecutable(NSURL *url) {
    FILE *file = fopen(url.fileSystemRepresentation, "rb");
    if (!file) return NO;

    struct mach_header_64 header;
    size_t len = fread(&header, 1, sizeof(header), file);
    fclose(file);

    if (len >= sizeof(struct fat_header)) {
        // Distinguish Universal Mach-O binaries from Java .class files, which share 0xCAFEBABE magic
        // but encode minor/major bytecode version (>= 45) in the second 32-bit word.
        if (header.magic == FAT_CIGAM) {
            uint32_t nfatArch = OSSwapBigToHostInt32(((const struct fat_header *)&header)->nfat_arch);
            return nfatArch >= 1 && nfatArch <= 32;
        }
        if (header.magic == FAT_MAGIC) {
            uint32_t nfatArch = ((const struct fat_header *)&header)->nfat_arch;
            return nfatArch >= 1 && nfatArch <= 32;
        }
    }
    // thin 64-bit Mach-O for the CPU only: GPU binaries such as Metal archives (cputype applegpu, 0x01000013) are data, not code, and have no room for a code signature
    return len == sizeof(header) && header.magic == MH_MAGIC_64 && header.cputype == CPU_TYPE_ARM64;
}

static NSSet<NSString *> *nonCodeFileExtensions(void) {
    static NSSet<NSString *> *extensions = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        extensions = [NSSet setWithArray:@[
            @"png", @"jpg", @"jpeg", @"webp", @"gif", @"svg", @"car", @"nib",
            @"storyboardc", @"strings", @"stringsdict", @"plist", @"json", @"xml",
            @"html", @"css", @"js", @"ttf", @"otf", @"woff", @"woff2", @"mp3",
            @"mp4", @"m4a", @"wav", @"caf", @"aac", @"mov", @"pdf", @"txt", @"md",
            @"lproj", @"momd", @"mom", @"omo", @"mlmodelc", @"metallib", @"icns",
            @"ico", @"db", @"sqlite", @"gz", @"zip", @"bin", @"dat"
        ]];
    });
    return extensions;
}

static NSArray<NSURL *> *nestedMachOFiles(NSURL *bundleURL, NSError **error) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSSet<NSString *> *skipExtensions = nonCodeFileExtensions();
    __block NSError *enumerationError;
    NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:bundleURL
                                        includingPropertiesForKeys:@[NSURLIsRegularFileKey, NSURLFileSizeKey]
                                                           options:NSDirectoryEnumerationSkipsHiddenFiles
                                                      errorHandler:^BOOL(__unused NSURL *url, NSError *directoryError) {
        enumerationError = directoryError;
        return NO;
    }];
    NSMutableArray<NSURL *> *files = [NSMutableArray array];
    for (NSURL *url in enumerator) {
        NSNumber *isRegularFile = nil;
        if (![url getResourceValue:&isRegularFile forKey:NSURLIsRegularFileKey error:error]) return nil;
        if (!isRegularFile.boolValue) continue;

        NSString *ext = url.pathExtension.lowercaseString;
        if (ext.length > 0 && [skipExtensions containsObject:ext]) continue;

        NSNumber *fileSize = nil;
        if ([url getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil] &&
            fileSize != nil &&
            fileSize.unsignedLongLongValue < sizeof(struct mach_header_64)) {
            continue;
        }

        if (isMachOExecutable(url)) [files addObject:url];
    }
    if (enumerationError) {
        if (error) *error = enumerationError;
        return nil;
    }

    [files sortUsingComparator:^NSComparisonResult(NSURL *left, NSURL *right) {
        NSComparisonResult depthOrder = [@(right.pathComponents.count) compare:@(left.pathComponents.count)];
        return depthOrder == NSOrderedSame ? [left.path compare:right.path] : depthOrder;
    }];
    return files;
}

static NSError *applySignatureWithSigner(NSURL *url, SecCodeSignerRef signer) {
    SecStaticCodeRef code = NULL;
    OSStatus status = SecStaticCodeCreateWithPathAndAttributes((__bridge CFURLRef)url, kSecCSDefaultFlags, (__bridge CFDictionaryRef)@{}, &code);
    if (status != errSecSuccess) {
        return securityError(status, @"Could not open the executable for signing");
    }

    CFErrorRef signingError = NULL;
    status = SecCodeSignerAddSignatureWithErrors(signer, code, kSecCSDefaultFlags, &signingError);
    if (status == errSecInternalComponent && !atomic_load(&appleG3Installed)) {
        installAppleDevelopmentIntermediate();
        if (signingError) CFRelease(signingError);
        signingError = NULL;
        status = SecCodeSignerAddSignatureWithErrors(signer, code, kSecCSDefaultFlags, &signingError);
    }
    NSError *error = CFBridgingRelease(signingError);
    CFRelease(code);
    return status == errSecSuccess ? nil : (error ?: securityError(status, @"Could not sign the executable"));
}

static NSError *applySignature(NSURL *url, NSDictionary *parameters) {
    SecCodeSignerRef signer = NULL;
    OSStatus status = SecCodeSignerCreate((__bridge CFDictionaryRef)parameters, kSecCSDefaultFlags, &signer);
    if (status != errSecSuccess) return securityError(status, @"Could not create the code signer");

    NSError *error = applySignatureWithSigner(url, signer);
    CFRelease(signer);
    return error;
}

static NSError *signFileWithSigner(NSURL *url, SecCodeSignerRef signer) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *directory = [url.URLByDeletingLastPathComponent URLByAppendingPathComponent:
                        [@".lc-sign-" stringByAppendingString:NSUUID.UUID.UUIDString] isDirectory:YES];
    NSError *error;
    if (![fm createDirectoryAtURL:directory withIntermediateDirectories:NO attributes:nil error:&error]) return error;

    // Replace the original with a newly signed inode so the kernel discards its cached signature.
    NSURL *copy = [directory URLByAppendingPathComponent:url.lastPathComponent isDirectory:NO];
    if ([fm copyItemAtURL:url toURL:copy error:&error]) {
        LCFixMachOCodeSignatureForSigning(copy.fileSystemRepresentation);
        error = applySignatureWithSigner(copy, signer);
        if (!error && rename(copy.fileSystemRepresentation, url.fileSystemRepresentation) != 0) {
            error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        }
    }
    [fm removeItemAtURL:directory error:nil];
    return error;
}

static void signFiles(NSArray<NSURL *> *files, NSData *data, NSString *password, NSProgress *progress,
                      void (^completion)(BOOL, NSError *)) {
    if (!files.count) {
        progress.totalUnitCount = 1;
        progress.completedUnitCount = 1;
        completion(YES, nil);
        return;
    }

    NSError *error;
    SecIdentityRef identity = copyPKCS12Identity(data, password, &error);
    if (!identity) {
        completion(NO, error);
        return;
    }

    NSDictionary *parameters = @{
        (__bridge id)kSecCodeSignerIdentity: CFBridgingRelease(identity),
        (__bridge id)kSecCodeSignerIdentifier: NSBundle.mainBundle.bundleIdentifier
    };
    progress.totalUnitCount = (int64_t)files.count;

    NSUInteger fileCount = files.count;
    NSUInteger workerCount = MIN((NSUInteger)3, fileCount);
    NSMutableArray<NSString *> *failures = [NSMutableArray array];

    if (workerCount == 1) {
        SecCodeSignerRef signer = NULL;
        OSStatus status = SecCodeSignerCreate((__bridge CFDictionaryRef)parameters, kSecCSDefaultFlags, &signer);
        if (status != errSecSuccess) {
            completion(NO, securityError(status, @"Could not create the code signer"));
            return;
        }
        @autoreleasepool {
            NSURL *url = files.firstObject;
            NSError *fileError = signFileWithSigner(url, signer);
            if (fileError) {
                [failures addObject:[NSString stringWithFormat:@"%@: %@", url.path, fileError.localizedDescription]];
            }
            progress.completedUnitCount = 1;
        }
        CFRelease(signer);
    } else {
        _Atomic NSUInteger nextIndex = 0;
        _Atomic NSUInteger *nextIndexPtr = &nextIndex;
        os_unfair_lock stateLock = OS_UNFAIR_LOCK_INIT;
        os_unfair_lock *stateLockPtr = &stateLock;
        dispatch_group_t group = dispatch_group_create();
        dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);

        for (NSUInteger w = 0; w < workerCount; w++) {
            dispatch_group_async(group, queue, ^{
                SecCodeSignerRef signer = NULL;
                OSStatus status = SecCodeSignerCreate((__bridge CFDictionaryRef)parameters, kSecCSDefaultFlags, &signer);
                if (status != errSecSuccess) {
                    NSError *signerError = securityError(status, @"Could not create the code signer");
                    os_unfair_lock_lock(stateLockPtr);
                    [failures addObject:signerError.localizedDescription];
                    os_unfair_lock_unlock(stateLockPtr);
                    return;
                }

                for (;;) {
                    NSUInteger idx = atomic_fetch_add(nextIndexPtr, 1);
                    if (idx >= fileCount) break;
                    @autoreleasepool {
                        NSURL *url = files[idx];
                        NSError *fileError = signFileWithSigner(url, signer);
                        os_unfair_lock_lock(stateLockPtr);
                        if (fileError) {
                            [failures addObject:[NSString stringWithFormat:@"%@: %@", url.path, fileError.localizedDescription]];
                        }
                        progress.completedUnitCount += 1;
                        os_unfair_lock_unlock(stateLockPtr);
                    }
                }
                CFRelease(signer);
            });
        }
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    }

    if (failures.count) {
        completion(NO, [NSError errorWithDomain:NSOSStatusErrorDomain code:errSecCSUnsigned
                                        userInfo:@{NSLocalizedDescriptionKey: [failures componentsJoinedByString:@"\n"]}]);
    } else {
        completion(YES, nil);
    }
}

@implementation SecuritySigner

+ (NSProgress *)signWithAppURL:(NSURL *)appURL key:(NSData *)key pass:(NSString *)pass forceSign:(BOOL)forceSign completionHandler:(void (^)(BOOL, NSError *))completionHandler {
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:1];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error;
        NSArray<NSURL *> *files = nestedMachOFiles(appURL, &error);
        if (!files.count) {
            completionHandler(NO, error ?: securityError(errSecCSNoMainExecutable, @"No Mach-O executables found"));
            return;
        }
        if (!forceSign) {
            NSMutableArray<NSURL *> *unsignedFiles = [NSMutableArray arrayWithCapacity:files.count];
            for (NSURL *url in files) {
                if (!checkCodeSignature(url.fileSystemRepresentation)) {
                    [unsignedFiles addObject:url];
                }
            }
            files = unsignedFiles;
        }
        signFiles(files, key, pass, progress, completionHandler);
    });
    return progress;
}

+ (NSProgress *)signWithAppURL:(NSURL *)appURL key:(NSData *)key pass:(NSString *)pass completionHandler:(void (^)(BOOL, NSError *))completionHandler {
    return [self signWithAppURL:appURL key:key pass:pass forceSign:YES completionHandler:completionHandler];
}

+ (NSProgress *)signWithFileURLs:(NSArray<NSURL *> *)fileURLs key:(NSData *)key pass:(NSString *)pass completionHandler:(void (^)(BOOL, NSError *))completionHandler {
    NSProgress *progress = [NSProgress progressWithTotalUnitCount:fileURLs.count];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        signFiles(fileURLs, key, pass, progress, completionHandler);
    });
    return progress;
}

+ (BOOL)adhocSignMachOAtPath:(NSURL *)fileURL bundleId:(NSString *)bundleId entitlementData:(NSData *)entitlementData {
    uint32_t header[] = {OSSwapHostToBigInt32(0xFADE7171), OSSwapHostToBigInt32((uint32_t)(2 * sizeof(uint32_t) + entitlementData.length))};
    NSMutableData *blob = [NSMutableData dataWithBytes:header length:sizeof(header)];
    [blob appendData:entitlementData];

    LCFixMachOCodeSignatureForSigning(fileURL.fileSystemRepresentation);
    NSError *error = applySignature(fileURL, @{
        (__bridge id)kSecCodeSignerIdentifier: bundleId ?: @"",
        (__bridge id)kSecCodeSignerIdentity: NSNull.null,
        (__bridge id)kSecCodeSignerEntitlements: blob
    });
    if (error) NSLog(@"[LC] %@", error);
    return error == nil;
}

@end

@implementation LCCertWrapper {
    id _certificate;
}

+ (instancetype)certificateWithPKCS12Data:(NSData *)data password:(NSString *)password error:(NSError **)error {
    SecIdentityRef identity = copyPKCS12Identity(data, password, error);
    if (!identity) return nil;

    SecCertificateRef certificate = NULL;
    OSStatus status = SecIdentityCopyCertificate(identity, &certificate);
    CFRelease(identity);
    if (status != errSecSuccess) {
        if (error) *error = securityError(status, @"Could not read the signing certificate");
        return nil;
    }

    id bridgedCertificate = CFBridgingRelease(certificate);
    LCCertWrapper *wrapper = [[self alloc] init];
    if (!wrapper) return nil;
    wrapper->_certificate = bridgedCertificate;
    return wrapper;
}

- (NSString *)organizationalUnit {
    NSArray *units = CFBridgingRelease(SecCertificateCopyOrganizationalUnit((__bridge SecCertificateRef)_certificate));
    return [units.firstObject isKindOfClass:NSString.class] ? units.firstObject : nil;
}

- (NSDate *)notValidAfter {
    return [NSDate dateWithTimeIntervalSinceReferenceDate:SecCertificateNotValidAfter((__bridge SecCertificateRef)_certificate)];
}

- (BOOL)checkValidityWithError:(NSError **)error {
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, Apple_Worldwide_Developer_Relations_Certification_Authority_G3, sizeof(Apple_Worldwide_Developer_Relations_Certification_Authority_G3), kCFAllocatorNull);
    id intermediate = CFBridgingRelease(SecCertificateCreateWithData(NULL, data));
    if (data) CFRelease(data);

    NSArray *certificates = intermediate ? @[_certificate, intermediate] : @[_certificate];
    id basicPolicy = CFBridgingRelease(SecPolicyCreateBasicX509());
    // 1 << 5 = kSecRevocationOnlineCheck
    id revocationPolicy = CFBridgingRelease(SecPolicyCreateRevocation(kSecRevocationRequirePositiveResponse | (1 << 5)));
    NSArray *policies = @[basicPolicy, revocationPolicy];
    SecTrustRef trust = NULL;
    OSStatus status = SecTrustCreateWithCertificates((__bridge CFArrayRef)certificates, (__bridge CFArrayRef)policies, &trust);
    if (status != errSecSuccess) {
        if (error) *error = securityError(status, @"Could not create the signing certificate trust");
        return NO;
    }

    SecTrustSetNetworkFetchAllowed(trust, true);
    CFErrorRef trustError = NULL;
    BOOL valid = SecTrustEvaluateWithError(trust, &trustError);
    NSError *evaluationError = CFBridgingRelease(trustError);
    CFRelease(trust);
    if (!valid && error) {
        OSStatus evalCode = (OSStatus)evaluationError.code;
        BOOL isNetworkOffline = (evalCode == errSecNetworkFailure ||
                                 evalCode == errSecIncompleteCertRevocationCheck ||
                                 evalCode == errSecOCSPUnavailable ||
                                 [evaluationError.domain isEqualToString:NSURLErrorDomain]);
        if (isNetworkOffline && evaluationError) {
            NSString *origMessage = evaluationError.localizedDescription ?: @"Network unavailable";
            NSString *offlineDescription = [NSString stringWithFormat:@"Offline: unable to verify certificate revocation online (%@). Connect to the internet to confirm status.", origMessage];
            *error = [NSError errorWithDomain:evaluationError.domain
                                         code:evaluationError.code
                                     userInfo:@{
                                         NSLocalizedDescriptionKey: offlineDescription,
                                         NSUnderlyingErrorKey: evaluationError
                                     }];
        } else {
            *error = evaluationError;
        }
    }
    return valid;
}

@end
