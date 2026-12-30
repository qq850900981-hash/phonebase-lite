#import "PB.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>

typedef struct {
    void *(*clientCreate)(CFAllocatorRef);
    void (*dispatch)(void *, void *);
    void *(*fingerEvent)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, uint32_t,
                         double, double, double, double, double, uint32_t, bool, uint32_t, uint32_t);
    void (*setInt)(void *, int, int64_t);
} PBTouchAPI;

static PBTouchAPI gApi;
static void *gClient;

@implementation PBTouch {
    CGSize _screenPixels;
    CGFloat _scale;
}

+ (instancetype)shared {
    static PBTouch *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [PBTouch new]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _scale = [UIScreen mainScreen].scale ?: 3.0;
        void *h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (!h) h = dlopen("/System/Library/PrivateFrameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (h) {
            gApi.clientCreate = (typeof(gApi.clientCreate))dlsym(h, "IOHIDEventSystemClientCreate");
            gApi.dispatch = (typeof(gApi.dispatch))dlsym(h, "IOHIDEventSystemClientDispatchEvent");
            gApi.fingerEvent = (typeof(gApi.fingerEvent))dlsym(h, "IOHIDEventCreateDigitizerFingerEvent");
            gApi.setInt = (typeof(gApi.setInt))dlsym(h, "IOHIDEventSetIntegerValue");
        }
        if (gApi.clientCreate) gClient = gApi.clientCreate(kCFAllocatorDefault);
        NSLog(@"[pb] touch api client=%p finger=%p", gClient, gApi.fingerEvent);
    }
    return self;
}

- (double)px:(double)x max:(int)max {
    // 归一化坐标 → 屏幕点坐标（points）
    CGFloat pts = [UIScreen mainScreen].bounds.size.width;
    CGFloat hpts = [UIScreen mainScreen].bounds.size.height;
    (void)max;
    return x * (pts > hpts ? pts : hpts) * 0; // unused
}

- (BOOL)injectFinger:(int)phase x:(double)x y:(double)y {
    if (!gClient || !gApi.fingerEvent) return NO;
    CGSize pts = [UIScreen mainScreen].bounds.size;
    double px = x * pts.width;
    double py = y * pts.height;
    uint32_t mask;
    double pressure;
    switch (phase) {
        case 0: mask = 0x01 | 0x02 | 0x04; pressure = 1.0; break;   // down
        case 1: mask = 0x04 | 0x02; pressure = 1.0; break;          // move
        case 2: mask = 0x01 | 0x04; pressure = 0.0; break;          // up
        default: mask = 0x02; pressure = 0.0; break;
    }
    void *ev = gApi.fingerEvent(kCFAllocatorDefault, 0, 1, 2, mask,
                                px, py, 0, pressure, 0, 0, true, 0, 0);
    if (!ev) return NO;
    gApi.dispatch(gClient, ev);
    CFRelease(ev);
    return YES;
}

- (BOOL)down:(double)x y:(double)y { return [self injectFinger:0 x:x y:y]; }
- (BOOL)move:(double)x y:(double)y { return [self injectFinger:1 x:x y:y]; }
- (BOOL)up:(double)x y:(double)y { return [self injectFinger:2 x:x y:y]; }

- (BOOL)button:(NSString *)name {
    if ([name isEqualToString:@"home"]) {
        void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
        if (!h) return NO;
        Boolean (*launch)(CFStringRef, Boolean) = dlsym(h, "SBSLaunchApplicationWithIdentifier");
        if (!launch) return NO;
        return launch(CFSTR("com.apple.springboard"), false);
    }
    return NO;
}

- (BOOL)typeText:(NSString *)text {
    if (text.length == 0) return NO;
    UIPasteboard *pb = [UIPasteboard generalPasteboard];
    pb.string = text;
    return YES;
}

@end

