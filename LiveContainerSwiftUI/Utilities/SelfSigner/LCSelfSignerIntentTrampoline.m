//
//  LCSelfSignerIntentTrampoline.m
//  LiveContainerSwiftUI
//
//  C-ABI trampoline resolved via dlsym from LiveContainer's main binary to invoke
//  LCSelfSignerIntentBridge without linking LiveContainerSwiftUI or UIKit at launch.
//

#import <Foundation/Foundation.h>
#import <stdbool.h>

typedef void (*LCSelfSignerIntentProgressCallback)(void * _Nullable context, double fraction, const char * _Nonnull status);
typedef void (*LCSelfSignerIntentCompleteCallback)(
    void * _Nullable context,
    bool succeeded,
    int refreshedCount,
    int failedCount,
    double durationSeconds,
    const char * _Nullable errorCode,
    const char * _Nullable message
);

@protocol LCSelfSignerIntentBridgeDispatch <NSObject>
+ (void)executeAction:(NSString * _Nonnull)action
             latitude:(double)latitude
            longitude:(double)longitude
                label:(NSString * _Nullable)label
           onProgress:(void (^ _Nonnull)(double fraction, NSString * _Nonnull status))onProgress
           onComplete:(void (^ _Nonnull)(
               BOOL succeeded,
               NSInteger refreshedCount,
               NSInteger failedCount,
               double durationSeconds,
               NSString * _Nullable errorCode,
               NSString * _Nullable message
           ))onComplete;
+ (void)cancelActive;
@end

__attribute__((visibility("default"), used))
void LCSelfSignerIntentExecute(
    const char * _Nonnull action,
    double latitude,
    double longitude,
    const char * _Nullable label,
    void * _Nullable context,
    void (* _Nullable onProgress)(void * _Nullable context, double fraction, const char * _Nonnull status),
    void (* _Nullable onComplete)(
        void * _Nullable context,
        bool succeeded,
        int refreshedCount,
        int failedCount,
        double durationSeconds,
        const char * _Nullable errorCode,
        const char * _Nullable message
    )
);

__attribute__((visibility("default"), used))
void LCSelfSignerIntentCancel(void);

__attribute__((visibility("default"), used))
void LCSelfSignerIntentExecute(
    const char * _Nonnull action,
    double latitude,
    double longitude,
    const char * _Nullable label,
    void * _Nullable context,
    void (* _Nullable onProgress)(void * _Nullable context, double fraction, const char * _Nonnull status),
    void (* _Nullable onComplete)(
        void * _Nullable context,
        bool succeeded,
        int refreshedCount,
        int failedCount,
        double durationSeconds,
        const char * _Nullable errorCode,
        const char * _Nullable message
    )
) {
    NSString *actionString = action != NULL ? [NSString stringWithUTF8String:action] : @"";
    if (!actionString) {
        actionString = @"";
    }
    NSString *labelString = label != NULL ? [NSString stringWithUTF8String:label] : nil;

    LCSelfSignerIntentProgressCallback progressCallback = onProgress;
    LCSelfSignerIntentCompleteCallback completeCallback = onComplete;

    NSLock *callbackLock = [[NSLock alloc] init];
    __block BOOL didComplete = NO;

    void (^progressBlock)(double, NSString *) = ^(double fraction, NSString *status) {
        if (!progressCallback) {
            return;
        }
        [callbackLock lock];
        if (!didComplete) {
            const char *statusUTF8 = status.UTF8String ?: "";
            progressCallback(context, fraction, statusUTF8);
        }
        [callbackLock unlock];
    };

    void (^completeBlock)(BOOL, NSInteger, NSInteger, double, NSString * _Nullable, NSString * _Nullable) = ^(
        BOOL succeeded,
        NSInteger refreshedCount,
        NSInteger failedCount,
        double durationSeconds,
        NSString * _Nullable errorCode,
        NSString * _Nullable message
    ) {
        [callbackLock lock];
        if (didComplete) {
            [callbackLock unlock];
            return;
        }
        didComplete = YES;
        [callbackLock unlock];

        if (completeCallback) {
            completeCallback(
                context,
                succeeded ? true : false,
                (int)refreshedCount,
                (int)failedCount,
                durationSeconds,
                errorCode ? errorCode.UTF8String : NULL,
                message ? message.UTF8String : NULL
            );
        }
    };

    dispatch_async(dispatch_get_main_queue(), ^{
        Class bridgeClass = NSClassFromString(@"LCSelfSignerIntentBridge");
        SEL executeSelector = @selector(executeAction:latitude:longitude:label:onProgress:onComplete:);
        if (bridgeClass && [bridgeClass respondsToSelector:executeSelector]) {
            [(Class<LCSelfSignerIntentBridgeDispatch>)bridgeClass executeAction:actionString
                                                                       latitude:latitude
                                                                      longitude:longitude
                                                                          label:labelString
                                                                     onProgress:progressBlock
                                                                     onComplete:completeBlock];
        } else {
            completeBlock(NO, 0, 0, 0.0, @"unavailable", @"LiveContainer Self-Signer bridge is unavailable.");
        }
    });
}

__attribute__((visibility("default"), used))
void LCSelfSignerIntentCancel(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class bridgeClass = NSClassFromString(@"LCSelfSignerIntentBridge");
        if (bridgeClass && [bridgeClass respondsToSelector:@selector(cancelActive)]) {
            [(Class<LCSelfSignerIntentBridgeDispatch>)bridgeClass cancelActive];
        }
    });
}
