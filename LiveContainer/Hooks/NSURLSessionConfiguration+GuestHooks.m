//
//  NSURLSessionConfiguration+GuestHooks.m
//  LiveContainer
//
//  Created by Duy Tran on 27/6/26.
//
#import "utils.h"
#import "LCSharedUtils.h"

@implementation NSURLSessionConfiguration(LiveContainerHook)
- (void)hook_encodeWithCoder:(NSCoder *)coder {
    // Fix background download failing in LiveProcess. Overwrite sharedContainerIdentifier only when a valid app group is available.
    NSString *groupID = LCSharedUtils.appGroupID;
    if (groupID.length > 0 && ![groupID isEqualToString:@"Unknown"]) {
        self.sharedContainerIdentifier = groupID;
    }
    [self hook_encodeWithCoder:coder];
}
@end

void NSURLSCGuestHooksInit(void) {
    swizzle(NSURLSessionConfiguration.class, @selector(encodeWithCoder:), @selector(hook_encodeWithCoder:));
}
