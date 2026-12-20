#import <Foundation/Foundation.h>
#include "client/client_internal.hpp"
#include "lc_store_native_download.h"
#include <memory>
#include <mutex>
#include <atomic>

@interface LCStoreDownloadRedirectDelegate : NSObject <NSURLSessionTaskDelegate>
@end

@implementation LCStoreDownloadRedirectDelegate
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    (void)session;
    (void)task;
    (void)response;
    NSURL *url = request.URL;
    NSString *scheme = url.scheme.lowercaseString;
    NSString *host = url.host.lowercaseString;
    BOOL allowedHost = [host hasSuffix:@".apple.com"] ||
                       [host hasSuffix:@".cdn-apple.com"] ||
                       [host hasSuffix:@".mzstatic.com"];
    completionHandler([scheme isEqualToString:@"https"] && allowedHost ? request : nil);
}
@end

namespace {
std::mutex transferLock;
int64_t receivedBytes = 0;
int64_t totalBytes = 0;
int transferPhase = 0;
std::atomic<bool> transferCancelled{false};
std::mutex activeTaskLock;
__strong NSURLSessionDownloadTask *activeTask = nil;

void updateTransfer(int phase, int64_t received, int64_t total) {
    std::lock_guard guard(transferLock);
    transferPhase = phase;
    receivedBytes = received;
    totalBytes = total;
}

void setActiveTask(NSURLSessionDownloadTask *task) {
    std::lock_guard guard(activeTaskLock);
    activeTask = task;
}

NSURLSessionDownloadTask *getActiveTask() {
    std::lock_guard guard(activeTaskLock);
    return activeTask;
}
}

extern "C" void LCStoreNativeResetDownloadProgress() {
    transferCancelled.store(false, std::memory_order_release);
    updateTransfer(0, 0, 0);
}

extern "C" int LCStoreNativeDownloadProgress(int64_t *received, int64_t *total) {
    std::lock_guard guard(transferLock);
    *received = receivedBytes;
    *total = totalBytes;
    return transferPhase;
}

extern "C" void LCStoreNativeCancelDownload() {
    transferCancelled.store(true, std::memory_order_release);
    NSURLSessionDownloadTask *task = getActiveTask();
    [task cancel];
}

namespace apple_auth::netdetail {
std::uint64_t download_file(const std::string& url, const Path& destination) {
    @autoreleasepool {
        require(!transferCancelled.load(std::memory_order_acquire), "IPA download cancelled");
        require(url.starts_with("https://"), "Only HTTPS downloads are supported");
        require(!std::filesystem::exists(destination), "Download output already exists");
        NSURL *remote = [NSURL URLWithString:[NSString stringWithUTF8String:url.c_str()]];
        NSURL *local = [NSURL fileURLWithPath:[NSString stringWithUTF8String:destination.c_str()]];
        require(remote && local, "Invalid download URL");
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.HTTPShouldSetCookies = NO;
        configuration.HTTPCookieStorage = nil;
        configuration.URLCredentialStorage = nil;
        configuration.timeoutIntervalForRequest = 30;
        configuration.timeoutIntervalForResource = 600;
        LCStoreDownloadRedirectDelegate *redirectDelegate = [LCStoreDownloadRedirectDelegate new];
        NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration
                                                               delegate:redirectDelegate
                                                          delegateQueue:nil];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block std::uint64_t length = 0;
        __block NSString *failure = nil;
        NSURLSessionDownloadTask *task = [session downloadTaskWithURL:remote completionHandler:
          ^(NSURL *file, NSURLResponse *response, NSError *error) {
            NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
            NSError *fileError = nil;
            NSNumber *size = nil;
            if (error || !file || !http || http.statusCode != 200 || ![http.URL.scheme isEqualToString:@"https"]) {
                failure = [NSString stringWithFormat:@"IPA download failed (HTTP %ld, network error %ld)", (long)http.statusCode, (long)error.code];
            } else if (![file getResourceValue:&size forKey:NSURLFileSizeKey error:&fileError] ||
                       !size.unsignedLongLongValue || size.unsignedLongLongValue > (1ull << 34) ||
                       (http.expectedContentLength > 0 && size.unsignedLongLongValue != (std::uint64_t)http.expectedContentLength)) {
                failure = @"Invalid IPA transfer size";
            } else if (![[NSFileManager defaultManager] moveItemAtURL:file toURL:local error:&fileError]) {
                failure = @"Cannot write the IPA to disk";
            } else {
                length = size.unsignedLongLongValue;
            }
            dispatch_semaphore_signal(done);
        }];
        setActiveTask(task);
        if (transferCancelled.load(std::memory_order_acquire)) {
            [task cancel];
        }
        [task resume];
        while (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC)) != 0) {
            if (transferCancelled.load(std::memory_order_acquire)) {
                [task cancel];
            }
            updateTransfer(1, task.countOfBytesReceived, task.countOfBytesExpectedToReceive);
        }
        setActiveTask(nil);
        [session finishTasksAndInvalidate];
        if (transferCancelled.load(std::memory_order_acquire)) {
            updateTransfer(3, task.countOfBytesReceived, task.countOfBytesExpectedToReceive);
            throw std::runtime_error("IPA download cancelled");
        }
        if (failure) {
            updateTransfer(3, task.countOfBytesReceived, task.countOfBytesExpectedToReceive);
            throw std::runtime_error(failure.UTF8String);
        }
        updateTransfer(2, static_cast<int64_t>(length), static_cast<int64_t>(length));
        return length;
    }
}
}
