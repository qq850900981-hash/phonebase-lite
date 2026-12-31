// PBBoot.m —— 只新增文件，对时软件原有代码与界面一律不动
// 作用：等 app 真正起来（didFinishLaunching）之后再拉基座，并挂上状态卡片。
// 早前版本在 constructor 里直接开抓屏，ReplayKit 在进程还没 active 时会崩。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "PB.h"

static UIWindow *PBKeyWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIWindow *w in app.windows) {
        if (w.isKeyWindow) return w;
    }
    return app.windows.firstObject;
}

static void PBBootShowCard(void) {
    @try {
        [PBStatus showInWindow:PBKeyWindow()];
    } @catch (NSException *e) {
        NSLog(@"[pb] status card failed: %@", e);
    }
}

static void PBBootStartNow(void) {
    @try {
        if ([PBServer shared].port == 0) {
            [[PBServer shared] startOnPort:11019 deviceName:@"投屏对时"];
            NSLog(@"[pb] base started port=%u deviceId=%@", [PBServer shared].port, [PBServer shared].deviceId);
        }
        // 窗口可能比服务晚一点就绪，隔几轮再挂卡片
        for (int i = 0; i < 10; i++) {
            double delay = 0.4 + 0.5 * i;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ PBBootShowCard(); });
        }
    } @catch (NSException *e) {
        NSLog(@"[pb] base start failed: %@", e);
    }
}

__attribute__((constructor))
static void PBBootRegister(void) {
    @autoreleasepool {
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ PBBootStartNow(); });
        }];

        // 兜底：收不到通知时（后台被拉起等）8 秒后再来一次
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ PBBootStartNow(); });
    }
}
