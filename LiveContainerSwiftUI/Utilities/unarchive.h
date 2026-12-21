#import <Foundation/Foundation.h>
#include <stdint.h>

typedef NS_OPTIONS(NSUInteger, LCArchiveExtractOptions) {
    LCArchiveExtractOptionNone                 = 0,
    LCArchiveExtractOptionSkipUnsafeLinks      = 1 << 0,
    LCArchiveExtractOptionStripLeadingSlashes  = 1 << 1,
    LCArchiveExtractOptionNormalizePermissions = 1 << 2,
    LCArchiveExtractOptionRejectDuplicatePaths = 1 << 3,
};

extern int extract(NSString* _Nonnull fileToExtract, NSString* _Nonnull extractionPath, NSProgress* _Nullable progress);

/// Extracts an archive using libarchive with configurable symlink/path safety,
/// leading-slash stripping (common in `.deb` tarballs), writable permission normalization,
/// `NSProgress.isCancelled` polling, and explicit error diagnostics.
/// Returns `nil` on success, or a localized error message string on failure.
extern NSString * _Nullable LCExtractArchiveAtPath(
    NSString * _Nonnull fileToExtract,
    NSString * _Nonnull extractionPath,
    LCArchiveExtractOptions options,
    NSProgress * _Nullable progress
);

/// Extracts an archive with explicit expansion and entry-count limits. The
/// limits cover declared entry sizes and streamed data, preventing archive
/// bombs from exhausting the caller's container.
extern NSString * _Nullable LCExtractArchiveAtPathWithLimits(
    NSString * _Nonnull fileToExtract,
    NSString * _Nonnull extractionPath,
    LCArchiveExtractOptions options,
    uint64_t maximumExpandedBytes,
    uint64_t maximumEntries,
    NSProgress * _Nullable progress
);

/// Creates a standard ZIP archive using libarchive with streaming deflate compression.
///
/// Each dictionary in `rootMappings` supports:
/// - `"sourcePath"` (`NSString *`): directory or regular file path to archive
/// - `"archivePrefix"` (`NSString *`, optional): path prefix inside the ZIP (e.g. `"Payload/App.app"`)
/// - `"skipSymlinks"` (`NSNumber *` BOOL, optional): omit symlinks when `@YES`
/// - `"excludedNames"` (`NSArray<NSString *> *`, optional): filenames to exclude at any depth
///
/// Returns `nil` on success, or a localized error message string on failure.
extern NSString * _Nullable LCCreateZipArchive(
    NSString * _Nonnull destinationPath,
    NSArray<NSDictionary<NSString *, id> *> * _Nonnull rootMappings
);

/// Creates a ZIP archive and checks `progress.isCancelled` between entries and
/// streamed file chunks. The progress total should be the sum of regular-file
/// bytes in the selected mappings.
extern NSString * _Nullable LCCreateZipArchiveWithProgress(
    NSString * _Nonnull destinationPath,
    NSArray<NSDictionary<NSString *, id> *> * _Nonnull rootMappings,
    NSProgress * _Nullable progress
);
