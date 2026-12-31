// PBStatus.m —— 只新增文件：在「投屏对时」里挂一个小的基座状态卡片
// 显示：运行状态 / 监听端口 / 本机 IP / 设备 ID / 当前连接数 / 抓屏是否在跑
// 卡片可拖动，点一下收起成一行，再点展开。原有界面与逻辑不动。
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <ifaddrs.h>
#import <arpa/inet.h>
#import <net/if.h>
#import <string.h>
#import "PB.h"

static NSString *PBStatusLocalIP(void) {
    NSString *fallback = @"127.0.0.1";
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) != 0) return fallback;
    NSString *en0 = nil;
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || p->ifa_addr->sa_family != AF_INET) continue;
        char buf[INET_ADDRSTRLEN] = {0};
        struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
        inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf));
        NSString *ip = [NSString stringWithUTF8String:buf];
        if (!ip) continue;
        if (strcmp(p->ifa_name, "en0") == 0) { en0 = ip; break; }
        if (![ip hasPrefix:@"127."] && ![ip hasPrefix:@"169.254."]) fallback = ip;
    }
    freeifaddrs(ifa);
    return en0 ?: fallback;
}

@interface PBStatusView : UIView
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *bodyLabel;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, assign) BOOL collapsed;
@end

@implementation PBStatusView

- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.88];
        self.layer.cornerRadius = 12;
        self.layer.masksToBounds = YES;
        self.userInteractionEnabled = YES;

        _titleLabel = [UILabel new];
        _titleLabel.font = [UIFont boldSystemFontOfSize:12];
        _titleLabel.textColor = [UIColor whiteColor];
        _titleLabel.numberOfLines = 0;

        _bodyLabel = [UILabel new];
        _bodyLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightRegular];
        _bodyLabel.textColor = [UIColor colorWithWhite:0.86 alpha:1.0];
        _bodyLabel.numberOfLines = 0;

        [self addSubview:_titleLabel];
        [self addSubview:_bodyLabel];

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggle)];
        [self addGestureRecognizer:tap];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)];
        [self addGestureRecognizer:pan];

        [self refresh];
        _timer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
    }
    return self;
}

- (void)toggle {
    self.collapsed = !self.collapsed;
    [self layoutSelf];
    [self refresh];
}

- (void)drag:(UIPanGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateChanged && g.state != UIGestureRecognizerStateEnded) return;
    CGPoint t = [g translationInView:self.superview];
    CGPoint c = self.center;
    CGFloat halfW = self.bounds.size.width / 2, halfH = self.bounds.size.height / 2;
    c.x = MAX(halfW + 6, MIN(c.x + t.x, self.superview.bounds.size.width - halfW - 6));
    c.y = MAX(halfH + 6, MIN(c.y + t.y, self.superview.bounds.size.height - halfH - 8));
    self.center = c;
    [g setTranslation:CGPointZero inView:self.superview];
}

- (void)refresh {
    PBServer *s = [PBServer shared];
    BOOL running = (s.port != 0);
    BOOL capturing = [PBCapture shared].running;
    self.titleLabel.text = running
        ? [NSString stringWithFormat:@"● 基座已启动  端口 %u", s.port]
        : @"● 基座未启动";
    NSString *did = s.deviceId ?: @"";
    if (did.length > 8) did = [did substringToIndex:8];
    NSMutableString *body = [NSMutableString string];
    [body appendFormat:@"IP   %@\n", running ? PBStatusLocalIP() : @"-"];
    [body appendFormat:@"设备 %@\n", did.length ? did : @"-"];
    [body appendFormat:@"连接 %ld\n", (long)s.viewers];
    [body appendFormat:@"抓屏 %@", capturing ? @"运行中" : @"未开"];
    self.bodyLabel.text = body;
    [self layoutSelf];
}

- (void)layoutSelf {
    CGSize maxSize = CGSizeMake(190, CGFLOAT_MAX);
    CGSize t = [self.titleLabel sizeThatFits:maxSize];
    CGSize b = self.collapsed ? CGSizeZero : [self.bodyLabel sizeThatFits:maxSize];
    self.bodyLabel.hidden = self.collapsed;
    CGFloat w = MAX(t.width, b.width) + 20;
    CGFloat h = t.height + (self.collapsed ? 0 : b.height + 5) + 14;
    CGRect f = self.frame;
    f.size = CGSizeMake(w, h);
    self.frame = f;
    self.titleLabel.frame = CGRectMake(10, 7, w - 20, t.height);
    if (!self.collapsed) {
        self.bodyLabel.frame = CGRectMake(10, CGRectGetMaxY(self.titleLabel.frame) + 4, w - 20, b.height);
    }
}

@end

@implementation PBStatus

+ (void)showInWindow:(id)window {
    if (!window) return;
    UIWindow *w = (UIWindow *)window;
    static PBStatusView *card = nil;
    if (card) return;
    CGRect screen = w.bounds;
    card = [[PBStatusView alloc] initWithFrame:CGRectMake(12, 68, 170, 78)];
    [w addSubview:card];
    NSLog(@"[pb] status card shown, size=%@ screen=%@", NSStringFromCGRect(card.frame), NSStringFromCGRect(screen));
}

@end
