#import <UIKit/UIKit.h>
#import "PB.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>

// iOS 14+ 起，App 必须拿到「本地网络」权限，局域网里才连得上。
// 只监听不发包的话，系统不会弹权限框，外部连进来会被静默丢弃（电脑端表现为连接超时）。
// 这里主动发一个广播 UDP + 浏览 Bonjour，把权限框逼出来。

@interface PBLocalNetPoke : NSObject <NSNetServiceBrowserDelegate, NSNetServiceDelegate>
@property (nonatomic, strong) NSNetServiceBrowser *browser;
@property (nonatomic, strong) NSNetService *service;
@end

@implementation PBLocalNetPoke

+ (instancetype)shared {
    static PBLocalNetPoke *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [PBLocalNetPoke new]; });
    return s;
}

- (void)poke {
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd >= 0) {
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, sizeof(on));
        struct sockaddr_in a = {0};
        a.sin_family = AF_INET;
        a.sin_port = htons(11019);
        a.sin_addr.s_addr = INADDR_BROADCAST;
        const char *msg = "phonebase-lan-probe";
        sendto(fd, msg, strlen(msg), 0, (struct sockaddr *)&a, sizeof(a));
        close(fd);
    }
    if (!self.browser) {
        self.browser = [NSNetServiceBrowser new];
        self.browser.delegate = self;
        [self.browser searchForServicesOfType:@"_phonebase._tcp" inDomain:@"local."];
    }
}

- (void)publishOnPort:(uint16_t)port name:(NSString *)name {
    if (self.service) { [self.service stop]; self.service = nil; }
    NSNetService *svc = [[NSNetService alloc] initWithDomain:@"local."
                                                       type:@"_phonebase._tcp."
                                                       name:name
                                                       port:(int)port];
    svc.delegate = self;
    [svc setTXTRecordData:[NSNetService dataFromTXTRecordDictionary:@{
        @"protocol": @"lan-phonebase",
        @"version": @"1.0",
        @"port": [NSString stringWithFormat:@"%u", port]
    }]];
    [svc publish];
    self.service = svc;
}

- (void)netServiceDidPublish:(NSNetService *)sender {
    NSLog(@"[pb] bonjour published %@ %ld", sender.name, (long)sender.port);
}
- (void)netService:(NSNetService *)sender didNotPublish:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    NSLog(@"[pb] bonjour publish failed %@", errorDict);
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)b didFindService:(NSNetService *)s moreComing:(BOOL)m {}
- (void)netServiceBrowser:(NSNetServiceBrowser *)b didNotSearch:(NSDictionary<NSString *, NSNumber *> *)err {}

@end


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

    [[PBLocalNetPoke shared] poke];

    uint16_t wantPort = 11019;
    [[PBServer shared] startOnPort:wantPort deviceName:@"手机基座"];
    uint16_t port = [PBServer shared].port;   // 显示实际绑定到的端口，不是写死的
    [[PBLocalNetPoke shared] publishOnPort:port name:[PBServer shared].deviceId];
    t.text = [NSString stringWithFormat:
              @"手机基座 已启动\n\n端口 %u（同时开 11019 / 8879 / 4444）\n协议 lan-phonebase 1.0\n设备ID\n%@\n\n保持本页在前台\n\n端口被占用会自动重试抢回",
              port, [PBServer shared].deviceId];

    // 端口中途被接管（11019 空出来）时刷新界面和 Bonjour
    __weak UILabel *weakLabel = t;
    [[NSNotificationCenter defaultCenter] addObserverForName:@"PBPortChanged"
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *n) {
        uint16_t np = (uint16_t)[n.userInfo[@"port"] unsignedShortValue];
        weakLabel.text = [NSString stringWithFormat:
                          @"手机基座 已启动\n\n端口 %u（同时开 11019 / 8879 / 4444）\n协议 lan-phonebase 1.0\n设备ID\n%@\n\n保持本页在前台\n\n端口被占用会自动重试抢回",
                          np, [PBServer shared].deviceId];
        [[PBLocalNetPoke shared] publishOnPort:np name:[PBServer shared].deviceId];
    }];

    // 权限框可能晚一点才弹，再补几次
    for (int i = 1; i <= 3; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[PBLocalNetPoke shared] poke];
        });
    }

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
