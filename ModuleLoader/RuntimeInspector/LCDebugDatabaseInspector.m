//
//  LCDebugDatabaseInspector.m
//  ModuleLoader
//
//  Clean-room AGPL-3.0 sandbox-jailed read-only SQLite database & file inspector.
//  Uses standard Darwin libsqlite3 dynamically via dlopen/dlsym so ModuleLoader
//  requires no additional linker flags.
//

@import Foundation;

#import "LCDebugDatabaseInspector.h"
#import "../NetworkEngine/LCDebugNetworkTypes.h"

#include <ctype.h>
#include <dlfcn.h>
#include <limits.h>
#include <math.h>
#include <os/lock.h>
#include <sqlite3.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static const NSUInteger kLCDBDefaultMaxRows = 50;
static const NSUInteger kLCDBHardMaxRows = 200;
static const NSUInteger kLCDBMaxDirEntries = 300;
static const NSUInteger kLCDBDefaultMaxFileBytes = 65536;
static const NSUInteger kLCDBHardMaxFileBytes = 262144;
static const NSUInteger kLCDBMaxDatabases = 100;
static const NSUInteger kLCDBMaxFilesScanned = 5000;
static const double kLCDBQueryTimeoutSeconds = 3.0;

// MARK: - Dynamic libsqlite3 Dispatch Table

typedef struct {
    BOOL loaded;
    int (*open_v2)(const char *, sqlite3 **, int, const char *);
    int (*close_v2)(sqlite3 *);
    int (*close)(sqlite3 *);
    int (*prepare_v2)(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
    int (*step)(sqlite3_stmt *);
    int (*finalize)(sqlite3_stmt *);
    int (*column_count)(sqlite3_stmt *);
    const char *(*column_name)(sqlite3_stmt *, int);
    int (*column_type)(sqlite3_stmt *, int);
    sqlite3_int64 (*column_int64)(sqlite3_stmt *, int);
    double (*column_double)(sqlite3_stmt *, int);
    const unsigned char *(*column_text)(sqlite3_stmt *, int);
    const void *(*column_blob)(sqlite3_stmt *, int);
    int (*column_bytes)(sqlite3_stmt *, int);
    const char *(*errmsg)(sqlite3 *);
    int (*busy_timeout)(sqlite3 *, int);
    void (*interrupt)(sqlite3 *);
    int (*set_authorizer)(sqlite3 *, int (*)(void *, int, const char *, const char *, const char *, const char *), void *);
    int (*exec)(sqlite3 *, const char *, int (*)(void *, int, char **, char **), void *, char **);
    void (*free_fn)(void *);
} LCDBSQLiteAPI;

static const LCDBSQLiteAPI *LCDBLoadSQLiteAPI(void) {
    static LCDBSQLiteAPI api;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        memset(&api, 0, sizeof(api));
        void *handle = dlopen("/usr/lib/libsqlite3.dylib", RTLD_LAZY);
        if (!handle) {
            handle = RTLD_DEFAULT;
        }
        api.open_v2 = (int (*)(const char *, sqlite3 **, int, const char *))dlsym(handle, "sqlite3_open_v2");
        api.close_v2 = (int (*)(sqlite3 *))dlsym(handle, "sqlite3_close_v2");
        api.close = (int (*)(sqlite3 *))dlsym(handle, "sqlite3_close");
        api.prepare_v2 = (int (*)(sqlite3 *, const char *, int, sqlite3_stmt **, const char **))dlsym(handle, "sqlite3_prepare_v2");
        api.step = (int (*)(sqlite3_stmt *))dlsym(handle, "sqlite3_step");
        api.finalize = (int (*)(sqlite3_stmt *))dlsym(handle, "sqlite3_finalize");
        api.column_count = (int (*)(sqlite3_stmt *))dlsym(handle, "sqlite3_column_count");
        api.column_name = (const char *(*)(sqlite3_stmt *, int))dlsym(handle, "sqlite3_column_name");
        api.column_type = (int (*)(sqlite3_stmt *, int))dlsym(handle, "sqlite3_column_type");
        api.column_int64 = (sqlite3_int64 (*)(sqlite3_stmt *, int))dlsym(handle, "sqlite3_column_int64");
        api.column_double = (double (*)(sqlite3_stmt *, int))dlsym(handle, "sqlite3_column_double");
        api.column_text = (const unsigned char *(*)(sqlite3_stmt *, int))dlsym(handle, "sqlite3_column_text");
        api.column_blob = (const void *(*)(sqlite3_stmt *, int))dlsym(handle, "sqlite3_column_blob");
        api.column_bytes = (int (*)(sqlite3_stmt *, int))dlsym(handle, "sqlite3_column_bytes");
        api.errmsg = (const char *(*)(sqlite3 *))dlsym(handle, "sqlite3_errmsg");
        api.busy_timeout = (int (*)(sqlite3 *, int))dlsym(handle, "sqlite3_busy_timeout");
        api.interrupt = (void (*)(sqlite3 *))dlsym(handle, "sqlite3_interrupt");
        api.set_authorizer = (int (*)(sqlite3 *, int (*)(void *, int, const char *, const char *, const char *, const char *), void *))dlsym(handle, "sqlite3_set_authorizer");
        api.exec = (int (*)(sqlite3 *, const char *, int (*)(void *, int, char **, char **), void *, char **))dlsym(handle, "sqlite3_exec");
        api.free_fn = (void (*)(void *))dlsym(handle, "sqlite3_free");

        api.loaded = (api.open_v2 != NULL &&
                      (api.close_v2 != NULL || api.close != NULL) &&
                      api.prepare_v2 != NULL &&
                      api.step != NULL &&
                      api.finalize != NULL &&
                      api.column_count != NULL &&
                      api.column_name != NULL &&
                      api.column_type != NULL);
    });
    return &api;
}

static void LCDBCloseDB(const LCDBSQLiteAPI *api, sqlite3 *db) {
    if (!api || !db) return;
    if (api->close_v2) {
        api->close_v2(db);
    } else if (api->close) {
        api->close(db);
    }
}

// MARK: - Sandbox Jailing & Path Helpers

static NSString *LCDBCanonicalHomePath(void) {
    const char *homeEnv = getenv("HOME");
    NSString *rawHome = (homeEnv && homeEnv[0] != '\0') ? @(homeEnv) : NSHomeDirectory();
    if (rawHome.length == 0) {
        return @"";
    }
    char resolved[PATH_MAX];
    if (realpath(rawHome.fileSystemRepresentation, resolved) != NULL) {
        NSString *realStr = [NSString stringWithUTF8String:resolved];
        if (realStr.length > 1 && [realStr hasSuffix:@"/"]) {
            realStr = [realStr substringToIndex:realStr.length - 1];
        }
        return realStr ?: rawHome;
    }
    NSString *std = [rawHome stringByStandardizingPath];
    if (std.length > 1 && [std hasSuffix:@"/"]) {
        std = [std substringToIndex:std.length - 1];
    }
    return std;
}

static NSString * _Nullable LCDBResolveJailedPath(NSString * _Nullable inputPath,
                                                  NSString * _Nullable __autoreleasing *outHomeReal,
                                                  NSString * _Nullable __autoreleasing *outRelPath,
                                                  NSString * _Nullable __autoreleasing *outError) {
    NSString *homeReal = LCDBCanonicalHomePath();
    if (outHomeReal) *outHomeReal = homeReal;
    if (homeReal.length == 0) {
        if (outError) *outError = @"Unable to determine sandbox home directory.";
        return nil;
    }

    NSString *trimmed = inputPath ? [inputPath stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
    NSString *candidate = nil;
    if (trimmed.length == 0 || [trimmed isEqualToString:@"."] || [trimmed isEqualToString:@"/"]) {
        candidate = homeReal;
    } else if ([trimmed hasPrefix:@"/"]) {
        candidate = trimmed;
    } else {
        candidate = [homeReal stringByAppendingPathComponent:trimmed];
    }

    char resolvedBuf[PATH_MAX];
    if (realpath(candidate.fileSystemRepresentation, resolvedBuf) == NULL) {
        if (outError) *outError = @"Path does not exist or cannot be resolved inside the app sandbox.";
        return nil;
    }

    NSString *resolved = [NSString stringWithUTF8String:resolvedBuf];
    if (resolved.length == 0) {
        if (outError) *outError = @"Resolved path is invalid.";
        return nil;
    }
    if (resolved.length > 1 && [resolved hasSuffix:@"/"]) {
        resolved = [resolved substringToIndex:resolved.length - 1];
    }

    NSString *homePrefix = [homeReal isEqualToString:@"/"] ? @"/" : [homeReal stringByAppendingString:@"/"];
    BOOL insideSandbox = [resolved isEqualToString:homeReal] || [resolved hasPrefix:homePrefix];
    if (!insideSandbox) {
        if (outError) *outError = @"Access denied: path escapes the app sandbox home directory.";
        return nil;
    }

    if (outRelPath) {
        if ([resolved isEqualToString:homeReal]) {
            *outRelPath = @"";
        } else {
            *outRelPath = [resolved substringFromIndex:homePrefix.length];
        }
    }
    return resolved;
}

static NSString *LCDBFormatISO8601Date(NSDate * _Nullable date) {
    if (![date isKindOfClass:NSDate.class]) return @"";
    static NSISO8601DateFormatter *fmt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fmt = [[NSISO8601DateFormatter alloc] init];
    });
    @synchronized(fmt) {
        return [fmt stringFromDate:date] ?: @"";
    }
}

static id LCDBSanitizeJSONValue(id _Nullable obj, NSUInteger depth) {
    if (!obj || obj == (id)kCFNull) return NSNull.null;
    if (depth > 10) return @"<MaxDepth>";
    if ([obj isKindOfClass:NSString.class]) return obj;
    if ([obj isKindOfClass:NSNumber.class]) {
        double d = ((NSNumber *)obj).doubleValue;
        return (isnan(d) || isinf(d)) ? @(0) : obj;
    }
    if ([obj isKindOfClass:NSDate.class]) {
        return LCDBFormatISO8601Date((NSDate *)obj);
    }
    if ([obj isKindOfClass:NSData.class]) {
        NSData *d = (NSData *)obj;
        return [NSString stringWithFormat:@"<Data %lu bytes: %@>", (unsigned long)d.length, LCDebugFormatHexPreview(d, 32)];
    }
    if ([obj isKindOfClass:NSArray.class]) {
        NSArray *src = (NSArray *)obj;
        NSMutableArray *arr = [NSMutableArray arrayWithCapacity:MIN(src.count, (NSUInteger)250)];
        NSUInteger count = 0;
        for (id item in src) {
            if (count >= 250) break;
            [arr addObject:LCDBSanitizeJSONValue(item, depth + 1)];
            count++;
        }
        return arr;
    }
    if ([obj isKindOfClass:NSDictionary.class]) {
        NSDictionary *src = (NSDictionary *)obj;
        NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithCapacity:MIN(src.count, (NSUInteger)250)];
        __block NSUInteger count = 0;
        [src enumerateKeysAndObjectsUsingBlock:^(id key, id val, BOOL *stop) {
            if (count >= 250) {
                *stop = YES;
                return;
            }
            NSString *k = [key isKindOfClass:NSString.class] ? (NSString *)key : [key description];
            if (k) {
                dict[k] = LCDBSanitizeJSONValue(val, depth + 1);
                count++;
            }
        }];
        return dict;
    }
    return [obj description] ?: @"";
}

// MARK: - SQLite Read-Only Validation & Authorizer

static int LCDBReadOnlyAuthorizer(void *userData,
                                  int actionCode,
                                  const char *arg1,
                                  const char *arg2,
                                  const char *dbName,
                                  const char *triggerName) {
    (void)userData;
    (void)arg1;
    (void)dbName;
    (void)triggerName;
    switch (actionCode) {
        case SQLITE_SELECT:
        case SQLITE_READ:
        case SQLITE_FUNCTION:
            return SQLITE_OK;
        case SQLITE_PRAGMA:
            // Allow read-only PRAGMAs (no value assignment in arg2).
            return (arg2 == NULL) ? SQLITE_OK : SQLITE_DENY;
        default:
            return SQLITE_DENY;
    }
}

static BOOL LCDBValidateReadOnlySQL(NSString *sql, NSString * _Nullable __autoreleasing *outError) {
    NSString *trimmed = [sql stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0) {
        if (outError) *outError = @"SQL query cannot be empty.";
        return NO;
    }
    if (trimmed.length > 16384) {
        if (outError) *outError = @"SQL query exceeds maximum length (16 KB).";
        return NO;
    }

    const char *s = trimmed.UTF8String;
    if (!s) {
        if (outError) *outError = @"Invalid UTF-8 SQL string.";
        return NO;
    }

    // Skip leading whitespace and SQL comments (-- ... \n or /* ... */)
    const char *p = s;
    while (*p != '\0') {
        while (*p && isspace((unsigned char)*p)) p++;
        if (p[0] == '-' && p[1] == '-') {
            p += 2;
            while (*p && *p != '\n') p++;
        } else if (p[0] == '/' && p[1] == '*') {
            p += 2;
            while (*p && !(p[0] == '*' && p[1] == '/')) p++;
            if (p[0] == '*' && p[1] == '/') p += 2;
        } else {
            break;
        }
    }

    // Extract first keyword
    char kw[32];
    size_t klen = 0;
    while (p[klen] && isalpha((unsigned char)p[klen]) && klen < sizeof(kw) - 1) {
        kw[klen] = (char)toupper((unsigned char)p[klen]);
        klen++;
    }
    kw[klen] = '\0';

    BOOL allowedPrefix = (strcmp(kw, "SELECT") == 0 ||
                          strcmp(kw, "PRAGMA") == 0 ||
                          strcmp(kw, "EXPLAIN") == 0);
    if (!allowedPrefix) {
        if (outError) {
            *outError = @"Only read-only SELECT, PRAGMA, and EXPLAIN statements are permitted.";
        }
        return NO;
    }

    // Reject multi-statement queries (semicolon followed by any non-whitespace outside quotes).
    BOOL inSingle = NO;
    BOOL inDouble = NO;
    for (const char *q = p; *q != '\0'; q++) {
        char c = *q;
        if (c == '\'' && !inDouble) {
            inSingle = !inSingle;
        } else if (c == '"' && !inSingle) {
            inDouble = !inDouble;
        } else if (c == ';' && !inSingle && !inDouble) {
            const char *after = q + 1;
            while (*after && isspace((unsigned char)*after)) after++;
            if (*after != '\0') {
                if (outError) *outError = @"Multiple SQL statements are not permitted.";
                return NO;
            }
        }
    }

    // Reject PRAGMA assignment syntax (e.g. PRAGMA journal_mode = WAL)
    if (strcmp(kw, "PRAGMA") == 0) {
        inSingle = NO;
        inDouble = NO;
        for (const char *q = p + klen; *q != '\0'; q++) {
            char c = *q;
            if (c == '\'' && !inDouble) inSingle = !inSingle;
            else if (c == '"' && !inSingle) inDouble = !inDouble;
            else if (c == '=' && !inSingle && !inDouble) {
                if (outError) *outError = @"Modifying PRAGMA values is not permitted in read-only mode.";
                return NO;
            }
        }
    }

    return YES;
}

static BOOL LCDBHasSQLiteMagicHeader(NSString *fullPath) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:fullPath];
    if (!fh) return NO;
    NSData *header = [fh readDataOfLength:16];
    [fh closeFile];
    if (header.length < 16) return NO;
    return (memcmp(header.bytes, "SQLite format 3\0", 16) == 0);
}

static NSArray<NSString *> *LCDBReadTableNames(const LCDBSQLiteAPI *api, NSString *fullPath) {
    if (!api || !api->loaded) return @[];
    sqlite3 *db = NULL;
    if (api->open_v2(fullPath.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, NULL) != SQLITE_OK || !db) {
        if (db) LCDBCloseDB(api, db);
        return @[];
    }
    if (api->busy_timeout) {
        api->busy_timeout(db, 250);
    }
    NSMutableArray<NSString *> *tables = [NSMutableArray array];
    sqlite3_stmt *stmt = NULL;
    const char *q = "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name LIMIT 50;";
    if (api->prepare_v2(db, q, -1, &stmt, NULL) == SQLITE_OK && stmt) {
        while (api->step(stmt) == SQLITE_ROW) {
            const unsigned char *txt = api->column_text(stmt, 0);
            if (txt) {
                [tables addObject:@((const char *)txt)];
            }
        }
        api->finalize(stmt);
    }
    LCDBCloseDB(api, db);
    return tables;
}

// MARK: - Interrupt Guard Helper

@interface LCDBInterruptGuard : NSObject {
    @public
    os_unfair_lock lock;
    sqlite3 *db;
    BOOL closed;
    BOOL timedOut;
}
@end

@implementation LCDBInterruptGuard
@end

// MARK: - LCDebugDatabaseInspector

@implementation LCDebugDatabaseInspector

+ (NSDictionary *)listSandboxDatabases {
    NSString *homeReal = LCDBCanonicalHomePath();
    if (homeReal.length == 0) {
        return @{ @"ok": @NO, @"error": @"Unable to locate sandbox home directory." };
    }

    const LCDBSQLiteAPI *api = LCDBLoadSQLiteAPI();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *homeURL = [NSURL fileURLWithPath:homeReal isDirectory:YES];
    NSDirectoryEnumerator<NSURL *> *enumerator = [fm enumeratorAtURL:homeURL
                                          includingPropertiesForKeys:@[NSURLIsDirectoryKey, NSURLFileSizeKey, NSURLContentModificationDateKey]
                                                             options:0
                                                        errorHandler:^BOOL(NSURL *url, NSError *error) {
        (void)url; (void)error;
        return YES;
    }];

    NSSet<NSString *> *dbExtensions = [NSSet setWithArray:@[@"sqlite", @"sqlite3", @"db", @"storedata", @"sqlitedb"]];
    NSString *homePrefix = [homeReal isEqualToString:@"/"] ? @"/" : [homeReal stringByAppendingString:@"/"];

    NSMutableArray<NSDictionary<NSString *, id> *> *databases = [NSMutableArray array];
    NSUInteger scanned = 0;

    for (NSURL *fileURL in enumerator) {
        scanned++;
        if (scanned > kLCDBMaxFilesScanned || databases.count >= kLCDBMaxDatabases) {
            break;
        }
        NSNumber *isDir = nil;
        [fileURL getResourceValue:&isDir forKey:NSURLIsDirectoryKey error:nil];
        if (isDir.boolValue) continue;

        NSString *ext = fileURL.pathExtension.lowercaseString;
        if (!ext || ![dbExtensions containsObject:ext]) continue;

        NSString *relPath = nil;
        NSString *resolved = LCDBResolveJailedPath(fileURL.path, NULL, &relPath, NULL);
        if (!resolved) continue;

        NSNumber *fileSize = nil;
        NSDate *modDate = nil;
        [fileURL getResourceValue:&fileSize forKey:NSURLFileSizeKey error:nil];
        [fileURL getResourceValue:&modDate forKey:NSURLContentModificationDateKey error:nil];

        BOOL validHeader = LCDBHasSQLiteMagicHeader(resolved);
        NSArray<NSString *> *tables = validHeader ? LCDBReadTableNames(api, resolved) : @[];
        BOOL hasWAL = [fm fileExistsAtPath:[resolved stringByAppendingString:@"-wal"]];

        NSString *safeRel = relPath ?: ([resolved hasPrefix:homePrefix] ? [resolved substringFromIndex:homePrefix.length] : resolved.lastPathComponent);
        [databases addObject:@{
            @"relativePath": safeRel ?: @"",
            @"name": resolved.lastPathComponent ?: @"",
            @"size": fileSize ?: @(0),
            @"modifiedAt": LCDBFormatISO8601Date(modDate),
            @"isValidSQLiteHeader": @(validHeader),
            @"hasWAL": @(hasWAL),
            @"tableCount": @(tables.count),
            @"tables": tables
        }];
    }

    [databases sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"relativePath"] localizedCaseInsensitiveCompare:b[@"relativePath"]];
    }];

    return @{
        @"ok": @YES,
        @"sandboxHome": homeReal,
        @"count": @(databases.count),
        @"databases": databases
    };
}

+ (NSDictionary *)executeReadOnlySQL:(NSString *)sql
                      onDatabasePath:(NSString *)path
                             maxRows:(NSUInteger)maxRows {
    const LCDBSQLiteAPI *api = LCDBLoadSQLiteAPI();
    if (!api || !api->loaded) {
        return @{ @"ok": @NO, @"error": @"SQLite3 runtime library is unavailable." };
    }

    NSString *sqlErr = nil;
    if (!LCDBValidateReadOnlySQL(sql ?: @"", &sqlErr)) {
        return @{ @"ok": @NO, @"error": sqlErr ?: @"Invalid SQL query." };
    }

    NSString *relPath = nil;
    NSString *pathErr = nil;
    NSString *resolved = LCDBResolveJailedPath(path, NULL, &relPath, &pathErr);
    if (!resolved) {
        return @{ @"ok": @NO, @"error": pathErr ?: @"Invalid database path." };
    }

    BOOL isDir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:resolved isDirectory:&isDir] || isDir) {
        return @{ @"ok": @NO, @"error": @"Database path does not point to a regular file." };
    }

    NSUInteger rowLimit = (maxRows == 0) ? kLCDBDefaultMaxRows : MIN(maxRows, kLCDBHardMaxRows);
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();

    sqlite3 *db = NULL;
    int openRc = api->open_v2(resolved.fileSystemRepresentation,
                              &db,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX,
                              NULL);
    if (openRc != SQLITE_OK || !db) {
        NSString *msg = (db && api->errmsg) ? @(api->errmsg(db)) : @"Failed to open SQLite database read-only.";
        if (db) LCDBCloseDB(api, db);
        return @{ @"ok": @NO, @"error": msg };
    }

    if (api->busy_timeout) {
        api->busy_timeout(db, 1000);
    }
    if (api->exec) {
        char *errBuf = NULL;
        api->exec(db, "PRAGMA query_only = ON;", NULL, NULL, &errBuf);
        if (errBuf && api->free_fn) api->free_fn(errBuf);
    }
    if (api->set_authorizer) {
        api->set_authorizer(db, LCDBReadOnlyAuthorizer, NULL);
    }

    // Install sqlite3_interrupt watchdog timer (3.0s).
    LCDBInterruptGuard *guard = [[LCDBInterruptGuard alloc] init];
    guard->lock = OS_UNFAIR_LOCK_INIT;
    guard->db = db;
    guard->closed = NO;
    guard->timedOut = NO;

    dispatch_source_t timer = NULL;
    if (api->interrupt) {
        timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLCDBQueryTimeoutSeconds * NSEC_PER_SEC)),
                                  DISPATCH_TIME_FOREVER,
                                  (uint64_t)(50 * NSEC_PER_MSEC));
        dispatch_source_set_event_handler(timer, ^{
            os_unfair_lock_lock(&guard->lock);
            if (!guard->closed && guard->db) {
                guard->timedOut = YES;
                api->interrupt(guard->db);
            }
            os_unfair_lock_unlock(&guard->lock);
        });
        dispatch_resume(timer);
    }

    sqlite3_stmt *stmt = NULL;
    int prepRc = api->prepare_v2(db, sql.UTF8String, -1, &stmt, NULL);
    if (prepRc != SQLITE_OK || !stmt) {
        NSString *msg = api->errmsg ? @(api->errmsg(db)) : @"Failed to prepare SQL statement.";
        if (timer) dispatch_source_cancel(timer);
        os_unfair_lock_lock(&guard->lock);
        guard->closed = YES;
        guard->db = NULL;
        os_unfair_lock_unlock(&guard->lock);
        LCDBCloseDB(api, db);
        return @{ @"ok": @NO, @"error": msg };
    }

    int colCount = api->column_count(stmt);
    NSMutableArray<NSString *> *columns = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(colCount, 0)];
    for (int c = 0; c < colCount; c++) {
        const char *cname = api->column_name(stmt, c);
        [columns addObject:cname ? @(cname) : [NSString stringWithFormat:@"col_%d", c]];
    }

    NSMutableArray<NSArray<id> *> *rows = [NSMutableArray arrayWithCapacity:MIN(rowLimit, (NSUInteger)64)];
    BOOL truncated = NO;
    NSString *stepError = nil;

    while (YES) {
        int rc = api->step(stmt);
        if (rc == SQLITE_ROW) {
            if (rows.count >= rowLimit) {
                truncated = YES;
                break;
            }
            NSMutableArray<id> *row = [NSMutableArray arrayWithCapacity:(NSUInteger)MAX(colCount, 0)];
            for (int c = 0; c < colCount; c++) {
                int ctype = api->column_type(stmt, c);
                switch (ctype) {
                    case SQLITE_NULL:
                        [row addObject:NSNull.null];
                        break;
                    case SQLITE_INTEGER:
                        [row addObject:@(api->column_int64(stmt, c))];
                        break;
                    case SQLITE_FLOAT: {
                        double dv = api->column_double(stmt, c);
                        [row addObject:(isnan(dv) || isinf(dv)) ? @(0) : @(dv)];
                        break;
                    }
                    case SQLITE_TEXT: {
                        const unsigned char *txt = api->column_text(stmt, c);
                        int len = api->column_bytes(stmt, c);
                        if (!txt || len <= 0) {
                            [row addObject:@""];
                        } else {
                            int safeLen = MIN(len, 4096);
                            NSString *s = [[NSString alloc] initWithBytes:txt length:(NSUInteger)safeLen encoding:NSUTF8StringEncoding];
                            if (!s) {
                                s = [NSString stringWithFormat:@"<non-UTF8 text %d bytes>", len];
                            } else if (len > safeLen) {
                                s = [s stringByAppendingString:@"…"];
                            }
                            [row addObject:s];
                        }
                        break;
                    }
                    case SQLITE_BLOB: {
                        const void *blob = api->column_blob(stmt, c);
                        int len = api->column_bytes(stmt, c);
                        if (!blob || len <= 0) {
                            [row addObject:@"<BLOB 0 bytes>"];
                        } else {
                            NSData *previewData = [NSData dataWithBytes:blob length:(NSUInteger)MIN(len, 64)];
                            [row addObject:[NSString stringWithFormat:@"<BLOB %d bytes: %@>", len, LCDebugFormatHexPreview(previewData, 64)]];
                        }
                        break;
                    }
                    default:
                        [row addObject:NSNull.null];
                        break;
                }
            }
            [rows addObject:row];
        } else if (rc == SQLITE_DONE) {
            break;
        } else if (rc == SQLITE_INTERRUPT) {
            stepError = @"Query interrupted after timeout (3.0s).";
            break;
        } else {
            stepError = api->errmsg ? @(api->errmsg(db)) : [NSString stringWithFormat:@"SQLite step error (%d).", rc];
            break;
        }
    }

    api->finalize(stmt);
    if (timer) dispatch_source_cancel(timer);
    BOOL didTimeout = NO;
    os_unfair_lock_lock(&guard->lock);
    didTimeout = guard->timedOut;
    guard->closed = YES;
    guard->db = NULL;
    os_unfair_lock_unlock(&guard->lock);
    LCDBCloseDB(api, db);

    double durationMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
    if (stepError) {
        return @{
            @"ok": @NO,
            @"error": stepError,
            @"timedOut": @(didTimeout),
            @"durationMs": @(round(durationMs * 1000.0) / 1000.0)
        };
    }

    return @{
        @"ok": @YES,
        @"path": relPath ?: @"",
        @"columns": columns,
        @"rows": rows,
        @"rowCount": @(rows.count),
        @"truncated": @(truncated),
        @"durationMs": @(round(durationMs * 1000.0) / 1000.0)
    };
}

+ (NSDictionary *)listSandboxDirectoryAtRelativePath:(nullable NSString *)relPath {
    NSString *homeReal = nil;
    NSString *normRel = nil;
    NSString *pathErr = nil;
    NSString *resolved = LCDBResolveJailedPath(relPath, &homeReal, &normRel, &pathErr);
    if (!resolved) {
        return @{ @"ok": @NO, @"error": pathErr ?: @"Invalid sandbox directory path." };
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:resolved isDirectory:&isDir] || !isDir) {
        return @{ @"ok": @NO, @"error": @"Target path is not an existing directory inside the sandbox." };
    }

    NSError *listErr = nil;
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:resolved error:&listErr];
    if (listErr) {
        return @{ @"ok": @NO, @"error": listErr.localizedDescription ?: @"Failed to list directory." };
    }

    NSArray<NSString *> *sortedNames = [names sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    BOOL truncated = sortedNames.count > kLCDBMaxDirEntries;
    NSUInteger countToRead = MIN(sortedNames.count, kLCDBMaxDirEntries);

    NSMutableArray<NSDictionary<NSString *, id> *> *entries = [NSMutableArray arrayWithCapacity:countToRead];
    for (NSUInteger i = 0; i < countToRead; i++) {
        NSString *name = sortedNames[i];
        NSString *childFull = [resolved stringByAppendingPathComponent:name];
        NSString *childRel = normRel.length > 0 ? [normRel stringByAppendingPathComponent:name] : name;
        NSDictionary<NSFileAttributeKey, id> *attrs = [fm attributesOfItemAtPath:childFull error:nil];
        NSString *ftype = attrs[NSFileType];
        NSString *kind = @"file";
        if ([ftype isEqualToString:NSFileTypeDirectory]) kind = @"dir";
        else if ([ftype isEqualToString:NSFileTypeSymbolicLink]) kind = @"symlink";

        [entries addObject:@{
            @"name": name,
            @"relativePath": childRel,
            @"type": kind,
            @"size": attrs[NSFileSize] ?: @(0),
            @"modifiedAt": LCDBFormatISO8601Date(attrs[NSFileModificationDate]),
            @"isReadable": @([fm isReadableFileAtPath:childFull])
        }];
    }

    [entries sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL aDir = [a[@"type"] isEqualToString:@"dir"];
        BOOL bDir = [b[@"type"] isEqualToString:@"dir"];
        if (aDir != bDir) return aDir ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];

    return @{
        @"ok": @YES,
        @"sandboxHome": homeReal ?: @"",
        @"relativePath": normRel ?: @"",
        @"count": @(entries.count),
        @"totalCount": @(sortedNames.count),
        @"truncated": @(truncated),
        @"entries": entries
    };
}

+ (NSDictionary *)readSandboxFileAtRelativePath:(NSString *)relPath maxBytes:(NSUInteger)maxBytes {
    NSString *normRel = nil;
    NSString *pathErr = nil;
    NSString *resolved = LCDBResolveJailedPath(relPath, NULL, &normRel, &pathErr);
    if (!resolved) {
        return @{ @"ok": @NO, @"error": pathErr ?: @"Invalid sandbox file path." };
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:resolved isDirectory:&isDir] || isDir) {
        return @{ @"ok": @NO, @"error": @"Target path is a directory or does not exist." };
    }

    NSUInteger readCap = (maxBytes == 0) ? kLCDBDefaultMaxFileBytes : MIN(maxBytes, kLCDBHardMaxFileBytes);
    NSDictionary *attrs = [fm attributesOfItemAtPath:resolved error:nil];
    unsigned long long totalSize = [attrs[NSFileSize] unsignedLongLongValue];

    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:resolved];
    if (!fh) {
        return @{ @"ok": @NO, @"error": @"Unable to open file for reading." };
    }
    NSData *data = [fh readDataOfLength:readCap];
    [fh closeFile];

    BOOL truncated = (totalSize > (unsigned long long)data.length);
    NSMutableDictionary<NSString *, id> *res = [@{
        @"ok": @YES,
        @"relativePath": normRel ?: @"",
        @"totalSize": @(totalSize),
        @"bytesRead": @(data.length),
        @"truncated": @(truncated)
    } mutableCopy];

    // 1. Auto-decode binary plists cleanly (magic "bplist00")
    if (data.length >= 8 && memcmp(data.bytes, "bplist00", 8) == 0) {
        if (!truncated) {
            NSError *plistErr = nil;
            NSPropertyListFormat fmt = NSPropertyListBinaryFormat_v1_0;
            id plistObj = [NSPropertyListSerialization propertyListWithData:data
                                                                    options:NSPropertyListImmutable
                                                                     format:&fmt
                                                                      error:&plistErr];
            if (plistObj && !plistErr) {
                id sanitized = LCDBSanitizeJSONValue(plistObj, 0);
                res[@"format"] = @"bplist";
                res[@"decoded"] = sanitized;
                if ([NSJSONSerialization isValidJSONObject:sanitized]) {
                    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:sanitized
                                                                       options:NSJSONWritingPrettyPrinted
                                                                         error:nil];
                    if (jsonData) {
                        res[@"text"] = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"";
                    }
                }
                return res;
            }
        }
        res[@"format"] = @"bplist-truncated";
        res[@"hexPreview"] = LCDebugFormatHexPreview(data, MIN(data.length, (NSUInteger)4096));
        return res;
    }

    // 2. Check UTF-8 text (no embedded NUL bytes)
    BOOL hasNul = (data.length > 0 && memchr(data.bytes, '\0', data.length) != NULL);
    if (!hasNul) {
        NSString *utf8 = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (utf8) {
            res[@"format"] = @"utf8";
            res[@"text"] = utf8;
            return res;
        }
    }

    // 3. Fallback binary hex preview
    res[@"format"] = @"binary";
    res[@"hexPreview"] = LCDebugFormatHexPreview(data, MIN(data.length, (NSUInteger)4096));
    return res;
}

@end
