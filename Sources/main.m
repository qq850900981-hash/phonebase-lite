#import <UIKit/UIKit.h>
#import "PB.h"

@interface PBAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) UILabel *label;
@end

@implementation PBAppDelegate

- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *vc = [UIViewController new];
    vc.view.backgroundColor = [UIColor colorWithRed:0.05 green:0.06 blue:0.09 alpha:1];

    UILabel *t = [[UILabel alloc] initWithFrame:CGRectInset(vc.view.bounds, 24, 120)];
    t.numberOfLines = 0;
    t.textAlignment = NSTextAlignmentCenter;
    t.textColor = [UIColor colorWithRed:1.0 green:0.83 blue:0.25 alpha:1];
    t.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightMedium];
    t.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [vc.view addSubview:t];
    self.label = t;

    self.window.rootViewController = vc;
    [self.window makeKeyAndVisible];
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    uint16_t wantPort = 11019;
    [[PBServer shared] startOnPort:wantPort deviceName:@"手机基座"];
    uint16_t port = [PBServer shared].port;   // 显示实际绑定到的端口，不是写死的
    t.text = [NSString stringWithFormat:
              @"手机基座 已启动\n\n端口 %u\n协议 lan-phonebase 1.0\n设备ID\n%@\n\n保持本页在前台",
              port, [PBServer shared].deviceId];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification
                                                          object:nil queue:nil usingBlock:^(NSNotification *n) {
            [UIApplication sharedApplication].idleTimerDisabled = YES;
        }];
    });
    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([PBAppDelegate class]));
    }
}

