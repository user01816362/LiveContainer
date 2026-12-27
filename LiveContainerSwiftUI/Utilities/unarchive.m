#import "unarchive.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "archive.h"
#include "archive_entry.h"

static BOOL LCIsResolvedPathWithinRoot(NSString *resolvedPath, NSString *canonicalRoot, NSString *rootPrefix) {
    if (resolvedPath.length == 0 || canonicalRoot.length == 0) {
        return NO;
    }
    return [resolvedPath isEqualToString:canonicalRoot] || [resolvedPath hasPrefix:rootPrefix];
}

static BOOL LCFileHasZstdMagic(NSString *path) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) {
        return NO;
    }
    uint8_t magic[4] = {0};
    ssize_t n = read(fd, magic, sizeof(magic));
    close(fd);
    return n == 4 && magic[0] == 0x28 && magic[1] == 0xB5 && magic[2] == 0x2F && magic[3] == 0xFD;
}

static NSString *LCRelativeStringFromCStr(const char *cStr, BOOL stripLeadingSlashes) {
    if (!cStr || cStr[0] == '\0') {
        return nil;
    }
    size_t len = strlen(cStr);
    NSString *str = [NSFileManager.defaultManager stringWithFileSystemRepresentation:cStr length:len];
    if (!stripLeadingSlashes || str.length == 0) {
        return str;
    }
    while (YES) {
        if ([str hasPrefix:@"/"]) {
            str = [str substringFromIndex:1];
        } else if ([str hasPrefix:@"./"]) {
            str = [str substringFromIndex:2];
        } else {
            break;
        }
    }
    return str;
}

static BOOL LCEnsureExistingAncestorWithinRoot(NSString *candidateParentDir, NSString *canonicalRoot, NSString *rootPrefix) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *probe = candidateParentDir;
    while (probe.length > canonicalRoot.length) {
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:probe isDirectory:&isDir]) {
            NSString *resolvedAncestor = [NSURL fileURLWithPath:probe isDirectory:isDir].URLByResolvingSymlinksInPath.path;
            return LCIsResolvedPathWithinRoot(resolvedAncestor, canonicalRoot, rootPrefix);
        }
        NSString *next = probe.stringByDeletingLastPathComponent;
        if (next.length == 0 || [next isEqualToString:probe]) {
            break;
        }
        probe = next;
    }
    return LCIsResolvedPathWithinRoot(probe, canonicalRoot, rootPrefix);
}

static void LCUpdateProgressFromArchive(
    struct archive *a,
    NSProgress *progress,
    int64_t totalBytes,
    int64_t *lastReportedUnits,
    CFAbsoluteTime *lastReportTime
) {
    if (!progress || !a || totalBytes <= 0) {
        return;
    }
    la_int64_t bytesRead = archive_filter_bytes(a, -1);
    int64_t clamped = bytesRead > 0 ? (int64_t)bytesRead : 0;
    if (clamped > totalBytes) {
        clamped = totalBytes;
    }
    int64_t prevUnits = lastReportedUnits ? *lastReportedUnits : progress.completedUnitCount;
    if (clamped <= prevUnits) {
        return;
    }
    int64_t minDelta = totalBytes / 100;
    if (minDelta < 1) {
        minDelta = 1;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL deltaReached = (clamped - prevUnits) >= minDelta;
    BOOL timeReached = !lastReportTime || (now - *lastReportTime) >= 0.05;
    BOOL isFinal = (clamped >= totalBytes);
    if (deltaReached || timeReached || isFinal) {
        progress.completedUnitCount = clamped;
        if (lastReportedUnits) {
            *lastReportedUnits = clamped;
        }
        if (lastReportTime) {
            *lastReportTime = now;
        }
    }
}

static int copy_data(
    struct archive *ar,
    struct archive *aw,
    NSProgress *progress,
    int64_t totalBytes,
    int64_t *lastReportedUnits,
    CFAbsoluteTime *lastReportTime,
    uint64_t maximumExpandedBytes,
    uint64_t *expandedBytes,
    uint64_t declaredEntrySize,
    BOOL hasDeclaredEntrySize,
    BOOL *outCancelled,
    NSString **outErrorMessage
) {
    int r;
    const void *buff;
    size_t size;
    la_int64_t offset;

    for (;;) {
        if (progress && progress.isCancelled) {
            if (outCancelled) {
                *outCancelled = YES;
            }
            return ARCHIVE_FAILED;
        }
        r = archive_read_data_block(ar, &buff, &size, &offset);
        if (r == ARCHIVE_EOF) {
            LCUpdateProgressFromArchive(ar, progress, totalBytes, lastReportedUnits, lastReportTime);
            return ARCHIVE_OK;
        }
        if (r < ARCHIVE_OK) {
            const char *errC = archive_error_string(ar);
            if (errC && outErrorMessage && !*outErrorMessage) {
                *outErrorMessage = [NSString stringWithUTF8String:errC];
            }
            return r;
        }
        if (offset < 0 || (uint64_t)size > UINT64_MAX - (uint64_t)offset) {
            if (outErrorMessage && !*outErrorMessage) {
                *outErrorMessage = @"Archive entry has an invalid data offset.";
            }
            return ARCHIVE_FAILED;
        }
        uint64_t endOffset = (uint64_t)offset + (uint64_t)size;
        if ((hasDeclaredEntrySize && endOffset > declaredEntrySize) ||
            endOffset > maximumExpandedBytes ||
            !expandedBytes || (uint64_t)size > maximumExpandedBytes - *expandedBytes) {
            if (outErrorMessage && !*outErrorMessage) {
                *outErrorMessage = @"Archive exceeds the configured expanded-size limit.";
            }
            return ARCHIVE_FAILED;
        }
        la_ssize_t writeResult = archive_write_data_block(aw, buff, size, offset);
        if (writeResult < ARCHIVE_OK) {
            const char *errC = archive_error_string(aw);
            fprintf(stderr, "%s\n", errC ?: "archive_write_data_block failed");
            if (errC && outErrorMessage && !*outErrorMessage) {
                *outErrorMessage = [NSString stringWithUTF8String:errC];
            }
            return (int)writeResult;
        }
        *expandedBytes += (uint64_t)size;
        LCUpdateProgressFromArchive(ar, progress, totalBytes, lastReportedUnits, lastReportTime);
    }
}

static NSString * _Nullable LCExtractArchiveAtPathInternal(
    NSString * _Nonnull fileToExtract,
    NSString * _Nonnull extractionPath,
    LCArchiveExtractOptions options,
    uint64_t maximumExpandedBytes,
    uint64_t maximumEntries,
    BOOL enforceLimits,
    NSProgress * _Nullable progress
) {
    if (fileToExtract.length == 0 || extractionPath.length == 0) {
        return @"Invalid archive or destination path.";
    }
    if (progress && progress.isCancelled) {
        return @"Extraction cancelled.";
    }

    NSError *dirError = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:extractionPath
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:&dirError]) {
        return [NSString stringWithFormat:@"Failed to create extraction root: %@", dirError.localizedDescription ?: @"unknown error"];
    }

    NSURL *rootURL = [NSURL fileURLWithPath:extractionPath isDirectory:YES].URLByStandardizingPath.URLByResolvingSymlinksInPath;
    NSString *canonicalRoot = rootURL.path;
    if (canonicalRoot.length == 0) {
        return @"Failed to resolve extraction destination directory.";
    }
    NSString *rootPrefix = [canonicalRoot hasSuffix:@"/"] ? canonicalRoot : [canonicalRoot stringByAppendingString:@"/"];

    BOOL isZstdMagic = LCFileHasZstdMagic(fileToExtract);
    BOOL skipUnsafeLinks = (options & LCArchiveExtractOptionSkipUnsafeLinks) != 0;
    BOOL stripLeadingSlashes = (options & LCArchiveExtractOptionStripLeadingSlashes) != 0;
    BOOL normalizePermissions = (options & LCArchiveExtractOptionNormalizePermissions) != 0;
    BOOL rejectDuplicatePaths = (options & LCArchiveExtractOptionRejectDuplicatePaths) != 0;
    NSMutableSet<NSString *> *seenPaths = rejectDuplicatePaths ? [NSMutableSet set] : nil;

    struct stat st;
    int64_t totalBytes = (stat(fileToExtract.fileSystemRepresentation, &st) == 0 && st.st_size > 0) ? (int64_t)st.st_size : 1;
    if (progress) {
        progress.totalUnitCount = totalBytes;
        progress.completedUnitCount = 0;
    }

    struct archive *a = archive_read_new();
    struct archive *ext = archive_write_disk_new();
    if (!a || !ext) {
        if (a) archive_read_free(a);
        if (ext) archive_write_free(ext);
        return @"Unable to allocate libarchive reader or writer.";
    }

    int flags = ARCHIVE_EXTRACT_TIME;
    if (!normalizePermissions) {
        flags |= ARCHIVE_EXTRACT_PERM;
    }
#ifdef ARCHIVE_EXTRACT_SECURE_NODOTDOT
    flags |= ARCHIVE_EXTRACT_SECURE_NODOTDOT;
#endif

    archive_read_support_format_all(a);
    archive_read_support_filter_all(a);
    archive_write_disk_set_options(ext, flags);
    archive_write_disk_set_standard_lookup(ext);

    int r = archive_read_open_filename(a, fileToExtract.fileSystemRepresentation, 131072);
    if (r != ARCHIVE_OK) {
        const char *openErr = archive_error_string(a);
        NSString *errorMessage = isZstdMagic
            ? @"This archive uses Zstandard (.zst) compression, which is not supported by iOS system libarchive. Repackage with gzip/xz or import the extracted .dylib/.framework."
            : [NSString stringWithFormat:@"Failed to open archive: %s", openErr ?: "unknown error"];
        archive_read_free(a);
        archive_write_free(ext);
        return errorMessage;
    }

    NSString *errorMessage = nil;
    struct archive_entry *entry = NULL;
    int64_t lastReportedUnits = 0;
    CFAbsoluteTime lastReportTime = CFAbsoluteTimeGetCurrent();
    uint64_t entryCount = 0;
    uint64_t declaredExpandedBytes = 0;
    uint64_t streamedExpandedBytes = 0;

    for (;;) {
        if (progress && progress.isCancelled) {
            errorMessage = @"Extraction cancelled.";
            break;
        }

        r = archive_read_next_header(a, &entry);
        if (r == ARCHIVE_EOF) {
            break;
        }
        if (r < ARCHIVE_OK) {
            fprintf(stderr, "%s\n", archive_error_string(a) ?: "archive_read_next_header warning");
        }
        if (r < ARCHIVE_WARN) {
            const char *readErr = archive_error_string(a);
            errorMessage = isZstdMagic
                ? @"This archive uses Zstandard (.zst) compression, which is not supported by iOS system libarchive. Repackage with gzip/xz or import the extracted .dylib/.framework."
                : [NSString stringWithFormat:@"Failed while reading archive header: %s", readErr ?: "corrupt or unsupported archive format"];
            break;
        }

        if (enforceLimits) {
            if (entryCount >= maximumEntries) {
                errorMessage = @"Archive exceeds the configured entry-count limit.";
                break;
            }
            entryCount++;
            if (archive_entry_filetype(entry) == AE_IFREG && archive_entry_size_is_set(entry)) {
                la_int64_t entrySize = archive_entry_size(entry);
                if (entrySize < 0 || (uint64_t)entrySize > maximumExpandedBytes ||
                    (uint64_t)entrySize > maximumExpandedBytes - declaredExpandedBytes) {
                    errorMessage = @"Archive exceeds the configured expanded-size limit.";
                    break;
                }
                declaredExpandedBytes += (uint64_t)entrySize;
            }
        }

        const char *entryPathC = archive_entry_pathname(entry);
        if (!entryPathC || entryPathC[0] == '\0' || (!stripLeadingSlashes && entryPathC[0] == '/')) {
            errorMessage = [NSString stringWithFormat:@"Rejected invalid archive entry path: %s", entryPathC ?: "(null)"];
            break;
        }

        NSString *relPath = LCRelativeStringFromCStr(entryPathC, stripLeadingSlashes);
        if (relPath.length == 0 || [relPath.pathComponents containsObject:@".."]) {
            if (stripLeadingSlashes && relPath.length == 0) {
                archive_read_data_skip(a);
                continue;
            }
            errorMessage = [NSString stringWithFormat:@"Rejected path traversal archive entry: %s", entryPathC];
            break;
        }
        if ([relPath isEqualToString:@"."] || [relPath isEqualToString:@"./"]) {
            archive_read_data_skip(a);
            continue;
        }

        NSString *candidatePath = [canonicalRoot stringByAppendingPathComponent:relPath];
        NSString *resolvedDest = [NSURL fileURLWithPath:candidatePath].URLByStandardizingPath.path;
        if ([resolvedDest isEqualToString:canonicalRoot]) {
            archive_read_data_skip(a);
            continue;
        }
        if (!LCIsResolvedPathWithinRoot(resolvedDest, canonicalRoot, rootPrefix) ||
            !LCEnsureExistingAncestorWithinRoot(resolvedDest.stringByDeletingLastPathComponent, canonicalRoot, rootPrefix)) {
            errorMessage = [NSString stringWithFormat:@"Rejected escaping archive path: %s", entryPathC];
            break;
        }
        if (seenPaths) {
            if ([seenPaths containsObject:resolvedDest]) {
                errorMessage = @"Archive contains duplicate entry paths.";
                break;
            }
            [seenPaths addObject:resolvedDest];
        }

        // Validate symlink targets against the entry's directory so relative framework symlinks work
        // while absolute or escaping symlinks in `.deb` tarballs can either be skipped safely or rejected.
        const char *symlinkC = archive_entry_symlink(entry);
        if (symlinkC && symlinkC[0] != '\0') {
            BOOL unsafeSymlink = NO;
            if (symlinkC[0] == '/') {
                unsafeSymlink = YES;
            } else {
                NSString *symlinkRel = LCRelativeStringFromCStr(symlinkC, NO);
                NSString *parentDir = resolvedDest.stringByDeletingLastPathComponent;
                NSString *resolvedTarget = symlinkRel ? [NSURL fileURLWithPath:[parentDir stringByAppendingPathComponent:symlinkRel]].URLByStandardizingPath.path : nil;
                if (!LCIsResolvedPathWithinRoot(resolvedTarget, canonicalRoot, rootPrefix)) {
                    unsafeSymlink = YES;
                }
            }
            if (unsafeSymlink) {
                if (skipUnsafeLinks) {
                    archive_read_data_skip(a);
                    continue;
                }
                errorMessage = [NSString stringWithFormat:@"Rejected unsafe symlink target: %s -> %s", entryPathC, symlinkC];
                break;
            }
        }

        // Validate hardlink targets relative to canonicalRoot.
        const char *hardlinkC = archive_entry_hardlink(entry);
        if (hardlinkC && hardlinkC[0] != '\0') {
            NSString *hardlinkRel = (hardlinkC[0] == '/' && !stripLeadingSlashes) ? nil : LCRelativeStringFromCStr(hardlinkC, stripLeadingSlashes);
            NSString *resolvedHardlink = nil;
            if (hardlinkRel.length > 0 && ![hardlinkRel.pathComponents containsObject:@".."]) {
                resolvedHardlink = [NSURL fileURLWithPath:[canonicalRoot stringByAppendingPathComponent:hardlinkRel]].URLByStandardizingPath.path;
            }
            if (!LCIsResolvedPathWithinRoot(resolvedHardlink, canonicalRoot, rootPrefix)) {
                if (skipUnsafeLinks) {
                    archive_read_data_skip(a);
                    continue;
                }
                errorMessage = [NSString stringWithFormat:@"Rejected escaping hardlink target: %s -> %s", entryPathC, hardlinkC];
                break;
            }
            archive_entry_set_hardlink(entry, resolvedHardlink.fileSystemRepresentation);
        }

        if (normalizePermissions) {
            mode_t mode = archive_entry_perm(entry);
            mode_t filetype = archive_entry_filetype(entry);
            if (filetype == AE_IFDIR) {
                archive_entry_set_perm(entry, (mode | 0700) & 0777);
            } else if (filetype == AE_IFREG) {
                archive_entry_set_perm(entry, (mode | 0600) & 0777);
            }
        }

        archive_entry_set_pathname(entry, resolvedDest.fileSystemRepresentation);

        r = archive_write_header(ext, entry);
        if (r < ARCHIVE_OK) {
            fprintf(stderr, "%s\n", archive_error_string(ext) ?: "archive_write_header warning");
        }
        if (r < ARCHIVE_WARN) {
            const char *writeErr = archive_error_string(ext);
            errorMessage = [NSString stringWithFormat:@"Failed writing entry %@: %s", relPath, writeErr ?: "write header error"];
            break;
        }

        if (archive_entry_size(entry) > 0) {
            BOOL cancelled = NO;
            NSString *copyErr = nil;
            BOOL hasDeclaredSize = archive_entry_size_is_set(entry);
            uint64_t declaredSize = hasDeclaredSize && archive_entry_size(entry) >= 0
                ? (uint64_t)archive_entry_size(entry) : maximumExpandedBytes;
            r = copy_data(a, ext, progress, totalBytes, &lastReportedUnits, &lastReportTime,
                          maximumExpandedBytes, &streamedExpandedBytes, declaredSize, hasDeclaredSize,
                          &cancelled, &copyErr);
            if (cancelled) {
                errorMessage = @"Extraction cancelled.";
                break;
            }
            if (r < ARCHIVE_WARN) {
                errorMessage = copyErr ?: [NSString stringWithFormat:@"Failed extracting data for %@", relPath];
                break;
            }
        } else {
            LCUpdateProgressFromArchive(a, progress, totalBytes, &lastReportedUnits, &lastReportTime);
        }

        r = archive_write_finish_entry(ext);
        if (r < ARCHIVE_OK) {
            fprintf(stderr, "%s\n", archive_error_string(ext) ?: "archive_write_finish_entry warning");
        }
        if (r < ARCHIVE_WARN) {
            const char *finishErr = archive_error_string(ext);
            errorMessage = [NSString stringWithFormat:@"Failed finishing entry %@: %s", relPath, finishErr ?: "finish entry error"];
            break;
        }
    }

    if (errorMessage == nil && progress) {
        progress.completedUnitCount = totalBytes;
    }

    archive_read_close(a);
    archive_read_free(a);
    archive_write_close(ext);
    archive_write_free(ext);

    return errorMessage;
}

NSString * _Nullable LCExtractArchiveAtPath(
    NSString * _Nonnull fileToExtract,
    NSString * _Nonnull extractionPath,
    LCArchiveExtractOptions options,
    NSProgress * _Nullable progress
) {
    return LCExtractArchiveAtPathInternal(fileToExtract, extractionPath, options, UINT64_MAX, UINT64_MAX, NO, progress);
}

NSString * _Nullable LCExtractArchiveAtPathWithLimits(
    NSString * _Nonnull fileToExtract,
    NSString * _Nonnull extractionPath,
    LCArchiveExtractOptions options,
    uint64_t maximumExpandedBytes,
    uint64_t maximumEntries,
    NSProgress * _Nullable progress
) {
    if (maximumExpandedBytes == 0 || maximumEntries == 0) {
        return @"Archive extraction limits must be positive.";
    }
    return LCExtractArchiveAtPathInternal(fileToExtract, extractionPath, options,
                                          maximumExpandedBytes, maximumEntries, YES, progress);
}

int extract(NSString *fileToExtract, NSString *extractionPath, NSProgress *progress) {
    NSString *error = LCExtractArchiveAtPath(fileToExtract, extractionPath, LCArchiveExtractOptionNone, progress);
    if (error) {
        fprintf(stderr, "%s\n", error.UTF8String);
        return 1;
    }
    return 0;
}

// MARK: - Streaming libarchive ZIP Writer

static const NSUInteger kLCMaxZipDepth = 64;
static const size_t kLCZipCopyBufferSize = 64 * 1024;

static NSString *LCTrimSlashes(NSString *path) {
    if (path.length == 0) {
        return @"";
    }
    return [path stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"/"]];
}

static BOOL LCShouldSkipEntryName(NSString *name, NSSet<NSString *> *excludedNames) {
    if (name.length == 0 || [name isEqualToString:@"."] || [name isEqualToString:@".."]) {
        return YES;
    }
    if ([name isEqualToString:@".DS_Store"] || [name isEqualToString:@"__MACOSX"] || [name hasPrefix:@"._"]) {
        return YES;
    }
    if (excludedNames && [excludedNames containsObject:name]) {
        return YES;
    }
    return NO;
}

static BOOL LCIsSafeRelativeSymlinkTarget(NSString *target, NSString *relParentPath) {
    if (target.length == 0 || [target hasPrefix:@"/"]) {
        return NO;
    }
    NSInteger depth = 0;
    for (NSString *comp in relParentPath.pathComponents) {
        if (comp.length > 0 && ![comp isEqualToString:@"."] && ![comp isEqualToString:@"/"]) {
            depth++;
        }
    }
    for (NSString *comp in target.pathComponents) {
        if (comp.length == 0 || [comp isEqualToString:@"."]) {
            continue;
        }
        if ([comp isEqualToString:@".."]) {
            depth--;
            if (depth < 0) {
                return NO;
            }
        } else {
            depth++;
        }
    }
    return YES;
}

static NSString *LCWriteArchiveEntry(
    struct archive *aw,
    NSString *fsPath,
    NSString *archivePath,
    NSString *relPathInsideMapping,
    BOOL skipSymlinks,
    NSSet<NSString *> *excludedNames,
    NSProgress *progress,
    uint8_t *copyBuffer,
    NSUInteger depth
) {
    if (progress && progress.isCancelled) {
        return @"Archive creation cancelled.";
    }
    if (depth > kLCMaxZipDepth) {
        return [NSString stringWithFormat:@"Directory nesting exceeds maximum depth (%lu) at %@", (unsigned long)kLCMaxZipDepth, relPathInsideMapping];
    }

    const char *cFsPath = fsPath.fileSystemRepresentation;
    if (!cFsPath) {
        return [NSString stringWithFormat:@"Invalid filesystem path: %@", fsPath];
    }

    struct stat st;
    if (lstat(cFsPath, &st) != 0) {
        int err = errno;
        if (err == ENOENT) {
            return nil;
        }
        return [NSString stringWithFormat:@"Unable to inspect %@: %s", fsPath.lastPathComponent, strerror(err)];
    }

    // Skip special files (sockets, FIFOs, device nodes) silently
    if (S_ISSOCK(st.st_mode) || S_ISFIFO(st.st_mode) || S_ISCHR(st.st_mode) || S_ISBLK(st.st_mode)) {
        return nil;
    }

    if (S_ISLNK(st.st_mode)) {
        if (skipSymlinks || archivePath.length == 0) {
            return nil;
        }
        char linkBuf[PATH_MAX + 1];
        ssize_t linkLen = readlink(cFsPath, linkBuf, PATH_MAX);
        if (linkLen <= 0 || linkLen >= PATH_MAX) {
            return nil;
        }
        linkBuf[linkLen] = '\0';
        NSString *target = [NSFileManager.defaultManager stringWithFileSystemRepresentation:linkBuf length:(NSUInteger)linkLen];
        NSString *relParent = relPathInsideMapping.stringByDeletingLastPathComponent;
        if (!LCIsSafeRelativeSymlinkTarget(target, relParent)) {
            return nil;
        }

        struct archive_entry *entry = archive_entry_new();
        if (!entry) {
            return @"Out of memory allocating archive symlink entry.";
        }
        archive_entry_set_pathname_utf8(entry, archivePath.UTF8String);
        archive_entry_set_filetype(entry, AE_IFLNK);
        archive_entry_set_perm(entry, 0777);
        archive_entry_set_mtime(entry, st.st_mtime, 0);
        archive_entry_set_symlink_utf8(entry, target.UTF8String);

        int r = archive_write_header(aw, entry);
        archive_entry_free(entry);
        if (r < ARCHIVE_WARN) {
            return [NSString stringWithFormat:@"Failed to write symlink header (%@): %s", archivePath, archive_error_string(aw) ?: "unknown error"];
        }
        int finishR = archive_write_finish_entry(aw);
        if (finishR < ARCHIVE_WARN) {
            return [NSString stringWithFormat:@"Failed to finish symlink entry (%@): %s", archivePath, archive_error_string(aw) ?: "unknown error"];
        }
        return nil;
    }

    if (S_ISREG(st.st_mode)) {
        if (archivePath.length == 0) {
            return @"Regular file archive mapping requires a non-empty archive prefix.";
        }
        int fd = open(cFsPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0) {
            int err = errno;
            if (err == ENOENT || err == EPERM || err == EACCES || err == ELOOP) {
                return nil;
            }
            return [NSString stringWithFormat:@"Failed to open %@: %s", fsPath.lastPathComponent, strerror(err)];
        }
        struct stat fdStat;
        if (fstat(fd, &fdStat) != 0 || !S_ISREG(fdStat.st_mode)) {
            close(fd);
            return nil;
        }

        struct archive_entry *entry = archive_entry_new();
        if (!entry) {
            close(fd);
            return @"Out of memory allocating archive file entry.";
        }
        archive_entry_set_pathname_utf8(entry, archivePath.UTF8String);
        archive_entry_set_filetype(entry, AE_IFREG);
        archive_entry_set_perm(entry, fdStat.st_mode & 07777);
        archive_entry_set_size(entry, (la_int64_t)fdStat.st_size);
        archive_entry_set_mtime(entry, fdStat.st_mtime, 0);

        int headerR = archive_write_header(aw, entry);
        archive_entry_free(entry);
        if (headerR < ARCHIVE_WARN) {
            close(fd);
            return [NSString stringWithFormat:@"Failed to write header for %@: %s", archivePath, archive_error_string(aw) ?: "unknown error"];
        }

        off_t remaining = fdStat.st_size;
        while (remaining > 0) {
            if (progress && progress.isCancelled) {
                close(fd);
                return @"Archive creation cancelled.";
            }
            size_t toRead = (size_t)(remaining > (off_t)kLCZipCopyBufferSize ? kLCZipCopyBufferSize : (size_t)remaining);
            ssize_t nRead = read(fd, copyBuffer, toRead);
            if (nRead > 0) {
                size_t totalWritten = 0;
                while (totalWritten < (size_t)nRead) {
                    if (progress && progress.isCancelled) {
                        close(fd);
                        return @"Archive creation cancelled.";
                    }
                    la_ssize_t written = archive_write_data(aw, copyBuffer + totalWritten, (size_t)nRead - totalWritten);
                    if (written < 0) {
                        close(fd);
                        return [NSString stringWithFormat:@"Failed writing %@ to archive: %s", archivePath, archive_error_string(aw) ?: "write error"];
                    }
                    if (written == 0) {
                        close(fd);
                        return [NSString stringWithFormat:@"Unexpected short write archiving %@", archivePath];
                    }
                    totalWritten += (size_t)written;
                }
                if (progress) {
                    progress.completedUnitCount += nRead;
                }
                remaining -= (off_t)nRead;
            } else if (nRead == 0) {
                close(fd);
                return [NSString stringWithFormat:@"File changed size while archiving %@", fsPath.lastPathComponent];
            } else if (errno == EINTR) {
                continue;
            } else {
                int err = errno;
                close(fd);
                return [NSString stringWithFormat:@"Failed reading %@: %s", fsPath.lastPathComponent, strerror(err)];
            }
        }
        close(fd);

        int finishR = archive_write_finish_entry(aw);
        if (finishR < ARCHIVE_WARN) {
            return [NSString stringWithFormat:@"Failed finalizing %@: %s", archivePath, archive_error_string(aw) ?: "unknown error"];
        }
        return nil;
    }

    if (S_ISDIR(st.st_mode)) {
        if (archivePath.length > 0) {
            NSString *dirArchivePath = [archivePath hasSuffix:@"/"] ? archivePath : [archivePath stringByAppendingString:@"/"];
            struct archive_entry *entry = archive_entry_new();
            if (!entry) {
                return @"Out of memory allocating archive directory entry.";
            }
            archive_entry_set_pathname_utf8(entry, dirArchivePath.UTF8String);
            archive_entry_set_filetype(entry, AE_IFDIR);
            archive_entry_set_perm(entry, st.st_mode & 07777);
            archive_entry_set_mtime(entry, st.st_mtime, 0);

            int headerR = archive_write_header(aw, entry);
            archive_entry_free(entry);
            if (headerR < ARCHIVE_WARN) {
                return [NSString stringWithFormat:@"Failed writing directory %@: %s", dirArchivePath, archive_error_string(aw) ?: "unknown error"];
            }
            int finishR = archive_write_finish_entry(aw);
            if (finishR < ARCHIVE_WARN) {
                return [NSString stringWithFormat:@"Failed finalizing directory %@: %s", dirArchivePath, archive_error_string(aw) ?: "unknown error"];
            }
        }

        int dirFD = open(cFsPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        if (dirFD < 0) {
            int err = errno;
            if (err == ENOENT || err == EPERM || err == EACCES || err == ELOOP) {
                return nil;
            }
            return [NSString stringWithFormat:@"Failed to open directory %@: %s", fsPath.lastPathComponent, strerror(err)];
        }
        DIR *dir = fdopendir(dirFD);
        if (!dir) {
            int err = errno;
            close(dirFD);
            return [NSString stringWithFormat:@"Failed to read directory %@: %s", fsPath.lastPathComponent, strerror(err)];
        }

        NSMutableArray<NSString *> *childNames = [NSMutableArray array];
        struct dirent *dp = NULL;
        while ((dp = readdir(dir)) != NULL) {
            NSString *childName = [NSFileManager.defaultManager stringWithFileSystemRepresentation:dp->d_name length:strlen(dp->d_name)];
            if (!LCShouldSkipEntryName(childName, excludedNames)) {
                [childNames addObject:childName];
            }
        }
        closedir(dir);

        [childNames sortUsingSelector:@selector(compare:)];

        for (NSString *childName in childNames) {
            @autoreleasepool {
                NSString *childFsPath = [fsPath stringByAppendingPathComponent:childName];
                NSString *childArchivePath = archivePath.length > 0
                    ? [archivePath stringByAppendingPathComponent:childName]
                    : childName;
                NSString *childRelPath = relPathInsideMapping.length > 0
                    ? [relPathInsideMapping stringByAppendingPathComponent:childName]
                    : childName;

                NSString *childError = LCWriteArchiveEntry(
                    aw,
                    childFsPath,
                    childArchivePath,
                    childRelPath,
                    skipSymlinks,
                    excludedNames,
                    progress,
                    copyBuffer,
                    depth + 1
                );
                if (childError) {
                    return childError;
                }
            }
        }
        return nil;
    }

    return nil;
}

/// Deflate level for every ZIP this writer produces, including IPA export.
/// libarchive treats anything outside 0–9 as level 6 without reporting it, so
/// the value is clamped here. 0 stores uncompressed; 6 matches zlib's default.
@interface NSUserDefaults (LCArchiveCompression)
+ (instancetype)lcSharedDefaults;
@end

static int LCArchiveCompressionLevel(void) {
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    if (!defaults || ![defaults objectForKey:@"LCArchiveCompressionLevel"]) {
        return 6;
    }
    NSInteger level = [defaults integerForKey:@"LCArchiveCompressionLevel"];
    if (level < 0) { return 0; }
    if (level > 9) { return 9; }
    return (int)level;
}

static NSString *LCCreateZipArchiveInternal(
    NSString *destinationPath,
    NSArray<NSDictionary<NSString *, id> *> *rootMappings,
    NSProgress *progress
) {
    if (destinationPath.length == 0 || rootMappings.count == 0) {
        return @"Invalid archive destination or empty input mappings.";
    }
    if (progress) {
        progress.completedUnitCount = 0;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *parentDir = destinationPath.stringByDeletingLastPathComponent;
    NSError *dirError = nil;
    if (parentDir.length > 0 && ![fm createDirectoryAtPath:parentDir withIntermediateDirectories:YES attributes:nil error:&dirError]) {
        return dirError.localizedDescription ?: @"Unable to create archive output directory.";
    }
    if ([fm fileExistsAtPath:destinationPath]) {
        [fm removeItemAtPath:destinationPath error:nil];
    }

    uint8_t *copyBuffer = (uint8_t *)malloc(kLCZipCopyBufferSize);
    if (!copyBuffer) {
        return @"Out of memory allocating archive buffer.";
    }

    struct archive *aw = archive_write_new();
    if (!aw) {
        free(copyBuffer);
        return @"Unable to initialize libarchive writer.";
    }

    NSString *errorMessage = nil;
    if (archive_write_set_format_zip(aw) != ARCHIVE_OK) {
        errorMessage = [NSString stringWithFormat:@"Failed to configure ZIP format: %s", archive_error_string(aw) ?: "unknown"];
    } else if (archive_write_zip_set_compression_deflate(aw) != ARCHIVE_OK) {
        errorMessage = [NSString stringWithFormat:@"Failed to enable deflate compression: %s", archive_error_string(aw) ?: "unknown"];
    } else if (archive_write_set_options(aw, [[NSString stringWithFormat:@"zip:compression-level=%d", LCArchiveCompressionLevel()] UTF8String]) != ARCHIVE_OK) {
        errorMessage = [NSString stringWithFormat:@"Failed to set ZIP compression level: %s", archive_error_string(aw) ?: "unknown"];
    } else if (archive_write_set_options(aw, "zip:hdrcharset=UTF-8") != ARCHIVE_OK) {
        errorMessage = [NSString stringWithFormat:@"Failed to set ZIP UTF-8 header charset: %s", archive_error_string(aw) ?: "unknown"];
    } else if (archive_write_open_filename(aw, destinationPath.fileSystemRepresentation) != ARCHIVE_OK) {
        errorMessage = [NSString stringWithFormat:@"Failed to create ZIP at %@: %s", destinationPath.lastPathComponent, archive_error_string(aw) ?: "unknown"];
    }

    if (!errorMessage) {
        NSMutableSet<NSString *> *emittedParentDirs = [NSMutableSet set];
        for (NSDictionary<NSString *, id> *mapping in rootMappings) {
            if (progress && progress.isCancelled) {
                errorMessage = @"Archive creation cancelled.";
                break;
            }
            NSString *sourcePath = mapping[@"sourcePath"];
            if (![sourcePath isKindOfClass:NSString.class] || sourcePath.length == 0) {
                errorMessage = @"Archive mapping missing sourcePath.";
                break;
            }
            NSString *rawPrefix = [mapping[@"archivePrefix"] isKindOfClass:NSString.class] ? mapping[@"archivePrefix"] : @"";
            NSString *archivePrefix = LCTrimSlashes(rawPrefix);
            BOOL skipSymlinks = [mapping[@"skipSymlinks"] respondsToSelector:@selector(boolValue)] ? [mapping[@"skipSymlinks"] boolValue] : NO;
            NSArray<NSString *> *excludedArr = [mapping[@"excludedNames"] isKindOfClass:NSArray.class] ? mapping[@"excludedNames"] : nil;
            NSSet<NSString *> *excludedSet = excludedArr ? [NSSet setWithArray:excludedArr] : nil;

            // Emit any intermediate parent directory entries (e.g. "Payload/" before "Payload/App.app/")
            // so strict ZIP directory-table inspectors see every path component explicitly.
            NSArray<NSString *> *prefixComponents = archivePrefix.length > 0 ? archivePrefix.pathComponents : @[];
            if (prefixComponents.count > 1) {
                NSString *running = @"";
                for (NSUInteger i = 0; i + 1 < prefixComponents.count; i++) {
                    NSString *comp = prefixComponents[i];
                    if (comp.length == 0 || [comp isEqualToString:@"/"]) {
                        continue;
                    }
                    running = running.length > 0 ? [running stringByAppendingPathComponent:comp] : comp;
                    NSString *dirPath = [running stringByAppendingString:@"/"];
                    if (![emittedParentDirs containsObject:dirPath]) {
                        [emittedParentDirs addObject:dirPath];
                        struct archive_entry *parentEntry = archive_entry_new();
                        if (!parentEntry) {
                            errorMessage = @"Out of memory allocating parent directory entry.";
                            break;
                        }
                        archive_entry_set_pathname_utf8(parentEntry, dirPath.UTF8String);
                        archive_entry_set_filetype(parentEntry, AE_IFDIR);
                        archive_entry_set_perm(parentEntry, 0755);
                        int hdrR = archive_write_header(aw, parentEntry);
                        archive_entry_free(parentEntry);
                        if (hdrR < ARCHIVE_WARN || archive_write_finish_entry(aw) < ARCHIVE_WARN) {
                            errorMessage = [NSString stringWithFormat:@"Failed writing directory %@: %s", dirPath, archive_error_string(aw) ?: "unknown error"];
                            break;
                        }
                    }
                }
                if (errorMessage) {
                    break;
                }
            }

            errorMessage = LCWriteArchiveEntry(
                aw,
                sourcePath,
                archivePrefix,
                @"",
                skipSymlinks,
                excludedSet,
                progress,
                copyBuffer,
                0
            );
            if (errorMessage) {
                break;
            }
        }
    }

    int closeR = archive_write_close(aw);
    if (!errorMessage && closeR != ARCHIVE_OK) {
        errorMessage = [NSString stringWithFormat:@"Failed to finalize ZIP archive: %s", archive_error_string(aw) ?: "unknown"];
    }
    archive_write_free(aw);
    free(copyBuffer);

    if (!errorMessage && progress) {
        progress.completedUnitCount = progress.totalUnitCount;
    }
    if (errorMessage) {
        [fm removeItemAtPath:destinationPath error:nil];
    }
    return errorMessage;
}

NSString *LCCreateZipArchive(
    NSString *destinationPath,
    NSArray<NSDictionary<NSString *, id> *> *rootMappings
) {
    return LCCreateZipArchiveInternal(destinationPath, rootMappings, nil);
}

NSString *LCCreateZipArchiveWithProgress(
    NSString *destinationPath,
    NSArray<NSDictionary<NSString *, id> *> *rootMappings,
    NSProgress *progress
) {
    return LCCreateZipArchiveInternal(destinationPath, rootMappings, progress);
}
