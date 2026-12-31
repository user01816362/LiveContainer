#pragma once
#import <UIKit/UIKit.h>
#import <notify.h>

static NSString *const LCFollowVideoRotation = @"LCFollowVideoRotation";

// Each LiveProcess can have a different frontmost window. Keep the requests separate.
static inline NSString *LCVideoRequestKey(int pid) {
    return [NSString stringWithFormat:@"com.kdt.livecontainer.videoRotation.%d", pid];
}

// A mixed mask releases a previous video request. It must not force landscape.
static inline UIInterfaceOrientationMask LCVideoOrientationMask(UIInterfaceOrientationMask requested) {
    UIInterfaceOrientationMask wide = requested & UIInterfaceOrientationMaskLandscape;
    BOOL tall = (requested & (UIInterfaceOrientationMaskPortrait | UIInterfaceOrientationMaskPortraitUpsideDown)) != 0;
    if (wide && !tall) return wide;
    if (!wide && (requested & UIInterfaceOrientationMaskPortrait)) return UIInterfaceOrientationMaskPortrait;
    return 0;
}
