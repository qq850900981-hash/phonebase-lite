#import "PB.h"
#import <UIKit/UIKit.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <CommonCrypto/CommonDigest.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <errno.h>
#import <string.h>

@interface PBConn : NSObject
@property (nonatomic, assign) int fd;
@property (nonatomic, assign) BOOL isVideo;
@property (nonatomic, assign) BOOL isControl;
@property (nonatomic, strong) dispatch_queue_t q;
@property (nonatomic, assign) BOOL dead;
@end

@implementation PBConn
@end

@implementation PBServer {
    int _listenFd;
    NSMutableArray<PBConn *> *_conns;
    NSLock *_lock;
    NSNetService *_netService;
    NSData *_lastAvcC;
    NSData *_lastKey;
    int _geomRev;
    uint64_t _geomChangedUs;
    int _w, _h;
    NSString *_deviceName;
    uint16_t _wantPort;
}

+ (instancetype)shared {
    static PBServer *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [PBServer new]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _conns = [NSMutableArray array];
        _lock = [NSLock new];
        _geomRev = 1;
        _deviceId = [[[NSUUID UUID] UUIDString] copy];
        CGSize px = [UIScreen mainScreen].bounds.size;
        CGFloat sc = [UIScreen mainScreen].scale;
        _w = (int)(px.width * sc);
        _h = (int)(px.height * sc);
    }
    return self;
}

- (void)startOnPort:(uint16_t)port deviceName:(NSString *)name {
    if (_listenFd > 0) return;  // 已启动，别重复拉起
    _deviceName = [name copy] ?: @"手机基座";
    _wantPort = port;
    // 11019 被原版基座占住时自动退到 8879（电脑端两个端口都会扫）
    uint16_t tryPorts[2] = { port, 8879 };
    int okPort = 0;
    for (int i = 0; i < 2; i++) {
        uint16_t p = tryPorts[i];
        if (i == 1 && p == port) continue;
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) continue;
        int on = 1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
        struct sockaddr_in a = {0};
        a.sin_family = AF_INET;
        a.sin_port = htons(p);
        a.sin_addr.s_addr = INADDR_ANY;
        if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0) {
            NSLog(@"[pb] bind %d failed errno=%d", p, errno);
            close(fd);
            continue;
        }
        _listenFd = fd;
        _port = p;
        okPort = (int)p;
        break;
    }
    if (okPort == 0) {
        NSLog(@"[pb] no port available, base offline");
        return;
    }
    listen(_listenFd, 16);
    NSLog(@"[pb] listening on %d", okPort);

    __weak typeof(self) weakSelf = self;
    // 11019 被别人（比如原版基座）占着才退到 8879 时，后台每 2 秒重试抢回 11019，
    // 对方一退出就自动接管，不用重开 App。
    if ((uint16_t)okPort != _wantPort) {
        [NSThread detachNewThreadWithBlock:^{
            while (1) {
                usleep(2 * 1000 * 1000);
                @autoreleasepool {
                    PBServer *s = weakSelf;
                    if (!s) return;
                    [s tryTakeover];
                    if (s->_port == s->_wantPort) return;
                }
            }
        }];
    }

    PBCapture *cap = [PBCapture shared];
    cap.frameHandler = ^(NSData *packet, BOOL keyframe) {
        PBServer *s = weakSelf;
        if (!s) return;
        [s broadcastPacket:packet];
        if (keyframe) s->_lastKey = packet;
        uint8_t flags = 0;
        [packet getBytes:&flags range:NSMakeRange(5, 1)];
        if (flags == 2) s->_lastAvcC = packet;
    };
    // 抓屏延后到主线程再开：ReplayKit 在 app 还没 active 时启动会直接崩
    uint16_t listenPort = (uint16_t)okPort;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            [cap startWithPort:listenPort];
        } @catch (NSException *e) {
            NSLog(@"[pb] capture start failed: %@", e);
        }
    });

    [NSThread detachNewThreadWithBlock:^{
        while (1) {
            PBServer *s = weakSelf;
            if (!s) return;
            struct sockaddr_in caddr;
            socklen_t clen = sizeof(caddr);
            int cfd = accept(s->_listenFd, (struct sockaddr *)&caddr, &clen);
            if (cfd < 0) { usleep(20000); continue; }
            int one = 1;
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
            setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
            [s handleConn:cfd];
        }
    }];

    [self publishBonjour:port name:(name.length ? name : @"手机基座")];
}

- (void)handleConn:(int)fd {
    PBConn *c = [PBConn new];
    c.fd = fd;
    c.q = dispatch_queue_create("pb.conn", DISPATCH_QUEUE_SERIAL);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self serveConn:c];
    });
}

- (NSString *)localIP {
    NSString *ip = @"127.0.0.1";
    // 取 en0 地址
    struct ifaddrs *ifa = NULL;
    if (getifaddrs(&ifa) == 0) {
        for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
            if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET && strcmp(p->ifa_name, "en0") == 0) {
                char buf[INET_ADDRSTRLEN];
                struct sockaddr_in *sin = (struct sockaddr_in *)p->ifa_addr;
                inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf));
                ip = [NSString stringWithUTF8String:buf];
            }
        }
        freeifaddrs(ifa);
    }
    return ip;
}

- (void)publishBonjour:(uint16_t)port name:(NSString *)name {
    _netService = [[NSNetService alloc] initWithDomain:@"local." type:@"_phonebase._tcp."
                                                 name:_deviceId port:port];
    NSDictionary *txt = @{
        @"protocol": @"lan-phonebase",
        @"version": @"1.0",
        @"deviceId": _deviceId,
        @"name": name ?: @"手机基座",
        @"port": [NSString stringWithFormat:@"%u", port],
        @"model": @"iPhone",
    };
    NSMutableData *txtData = [NSMutableData data];
    for (NSString *k in txt) {
        NSString *kv = [NSString stringWithFormat:@"%@=%@", k, txt[k]];
        NSData *d = [kv dataUsingEncoding:NSUTF8StringEncoding];
        uint8_t len = (uint8_t)MIN(d.length, 255);
        [txtData appendBytes:&len length:1];
        [txtData appendData:d];
    }
    [_netService setTXTRecordData:txtData];
    _netService.delegate = (id<NSNetServiceDelegate>)self;
    [_netService publish];
}

- (void)tryTakeover {
    if (_port == _wantPort) return;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return;
    int on = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, sizeof(on));
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    a.sin_port = htons(_wantPort);
    a.sin_addr.s_addr = INADDR_ANY;
    if (bind(fd, (struct sockaddr *)&a, sizeof(a)) != 0) { close(fd); return; }
    listen(fd, 16);
    int old = _listenFd;
    _listenFd = fd;
    _port = _wantPort;
    if (old > 0) close(old);   // accept 线程会因错误退出并切到新 fd
    NSLog(@"[pb] takeover on %u ok", _wantPort);
    uint16_t np = _port;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:@"PBPortChanged"
                                                            object:nil
                                                          userInfo:@{@"port": @(np)}];
    });
}

#pragma mark - helpers

static void sendAll(int fd, const void *buf, size_t len) {
    const uint8_t *p = buf;
    size_t left = len;
    while (left > 0) {
        ssize_t n = send(fd, p, left, 0);
        if (n <= 0) return;
        p += n; left -= (size_t)n;
    }
}

- (void)sendHTTP:(PBConn *)c status:(NSString *)status type:(NSString *)type body:(NSData *)body {
    NSMutableString *h = [NSMutableString string];
    [h appendFormat:@"HTTP/1.1 %@\r\n", status];
    [h appendFormat:@"Content-Type: %@\r\n", type];
    [h appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
    [h appendString:@"Cache-Control: no-store\r\nConnection: close\r\n\r\n"];
    NSData *hd = [h dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_sync(c.q, ^{
        sendAll(c.fd, hd.bytes, hd.length);
        if (body.length) sendAll(c.fd, body.bytes, body.length);
    });
}

- (NSString *)infoJSON {
    PBCapture *cap = [PBCapture shared];
    int w = cap.width ?: _w, h = cap.height ?: _h;
    if (_w != w || _h != h) { _w = w; _h = h; _geomRev++; _geomChangedUs = (uint64_t)([[NSDate date] timeIntervalSince1970]*1e6); }
    BOOL streaming = cap.running && cap.frameHandler != nil;
    NSDictionary *geom = @{@"width": @(w), @"height": @(h), @"sourceWidth": @(w), @"sourceHeight": @(h),
                           @"orientation": @1, @"revision": @(_geomRev), @"changedAtUs": @(_geomChangedUs)};
    NSDictionary *vs = @{@"protocol": @"phonebase-video-settings", @"version": @1, @"supported": @YES,
                         @"maxFrameRate": @60, @"frameRate": @(cap.fps), @"maxBitrateMbps": @20,
                         @"bitrateMbps": @(cap.kbps/1000.0), @"requestedFrameRate": @(cap.fps)};
    NSDictionary *info = @{
        @"protocol": @"lan-phonebase", @"version": @"1.0", @"port": @(_port),
        @"deviceId": _deviceId, @"name": (_deviceName ?: @"手机基座"), @"model": @"iPhone",
        @"streaming": @(streaming), @"width": @(w), @"height": @(h),
        @"controlAvailable": @YES, @"homeAvailable": @YES, @"lockAvailable": @NO,
        @"textAvailable": @YES, @"keyboardAvailable": @YES,
        @"geometry": geom, @"videoSettings": vs,
        @"networkRttMs": @1, @"memory": @{@"totalMb": @4096, @"freeMb": @1024},
        @"ip": [self localIP],
    };
    NSData *d = [NSJSONSerialization dataWithJSONObject:info options:0 error:nil];
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}

#pragma mark - ws

- (void)wsHandshake:(PBConn *)c headers:(NSDictionary *)headers {
    NSString *key = headers[@"sec-websocket-key"];
    if (!key) { close(c.fd); return; }
    NSString *magic = [key stringByAppendingString:@"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    NSData *kd = [magic dataUsingEncoding:NSUTF8StringEncoding];
    CC_SHA1(kd.bytes, (CC_LONG)kd.length, digest);
    NSString *accept = [[NSData dataWithBytes:digest length:CC_SHA1_DIGEST_LENGTH]
                        base64EncodedStringWithOptions:0];
    NSString *resp = [NSString stringWithFormat:
        @"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        @"Sec-WebSocket-Accept: %@\r\n\r\n", accept];
    NSData *rd = [resp dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_sync(c.q, ^{ sendAll(c.fd, rd.bytes, rd.length); });
}

- (void)wsSend:(PBConn *)c data:(NSData *)data {
    if (c.dead || data.length == 0) return;
    NSMutableData *f = [NSMutableData data];
    uint8_t b0 = 0x82;
    [f appendBytes:&b0 length:1];
    NSUInteger len = data.length;
    if (len < 126) {
        uint8_t l = (uint8_t)len; [f appendBytes:&l length:1];
    } else if (len <= 0xFFFF) {
        uint8_t l = 126; [f appendBytes:&l length:1];
        uint16_t be = CFSwapInt16HostToBig((uint16_t)len); [f appendBytes:&be length:2];
    } else {
        uint8_t l = 127; [f appendBytes:&l length:1];
        uint64_t be = CFSwapInt64HostToBig((uint64_t)len); [f appendBytes:&be length:8];
    }
    [f appendData:data];
    dispatch_async(c.q, ^{
        if (c.dead) return;
        sendAll(c.fd, f.bytes, f.length);
    });
}

- (void)broadcastPacket:(NSData *)packet {
    [_lock lock];
    NSArray *copy = [_conns copy];
    [_lock unlock];
    for (PBConn *c in copy) {
        if (c.isVideo && !c.dead) [self wsSend:c data:packet];
    }
}

#pragma mark - connection loop

- (void)serveConn:(PBConn *)c {
    NSMutableData *buf = [NSMutableData data];
    uint8_t tmp[8192];
    NSData *headerData = nil;
    while (!headerData) {
        ssize_t n = recv(c.fd, tmp, sizeof(tmp), 0);
        if (n <= 0) { close(c.fd); return; }
        [buf appendBytes:tmp length:n];
        NSRange r = [buf rangeOfData:[@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding]
                              options:0 range:NSMakeRange(0, buf.length)];
        if (r.location != NSNotFound) {
            headerData = [buf subdataWithRange:NSMakeRange(0, r.location + 4)];
            NSData *rest = [buf subdataWithRange:NSMakeRange(r.location + 4, buf.length - r.location - 4)];
            buf = [rest mutableCopy];
        }
    }
    NSString *head = [[NSString alloc] initWithData:headerData encoding:NSUTF8StringEncoding];
    NSArray *lines = [head componentsSeparatedByString:@"\r\n"];
    if (lines.count == 0) { close(c.fd); return; }
    NSArray *first = [lines[0] componentsSeparatedByString:@" "];
    NSString *path = first.count > 1 ? first[1] : @"/";
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    for (NSUInteger i = 1; i < lines.count; i++) {
        NSRange colon = [lines[i] rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *k = [[lines[i] substringToIndex:colon.location] lowercaseString];
        NSString *v = [[lines[i] substringFromIndex:colon.location + 1]
                       stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        headers[k] = v;
    }
    NSString *pathOnly = [path componentsSeparatedByString:@"?"][0];

    if ([pathOnly isEqualToString:@"/video"] || [pathOnly isEqualToString:@"/control"]) {
        BOOL isVideo = [pathOnly isEqualToString:@"/video"];
        [self wsHandshake:c headers:headers];
        if (isVideo) {
            c.isVideo = YES;
            [_lock lock]; [_conns addObject:c]; [_lock unlock];
            if (_lastAvcC) [self wsSend:c data:_lastAvcC];
            if (_lastKey) [self wsSend:c data:_lastKey];
            NSLog(@"[pb] viewer attached, total=%lu", (unsigned long)_conns.count);
            // 读循环仅用于探活
            while (1) {
                ssize_t n = recv(c.fd, tmp, sizeof(tmp), 0);
                if (n <= 0) break;
            }
            c.dead = YES;
            [_lock lock]; [_conns removeObject:c]; [_lock unlock];
            close(c.fd);
            NSLog(@"[pb] viewer detached, total=%lu", (unsigned long)_conns.count);
            return;
        }
        c.isControl = YES;
        [self controlLoop:c initial:buf];
        close(c.fd);
        return;
    }

    NSString *body = nil;
    if ([pathOnly isEqualToString:@"/api/info"]) {
        body = [self infoJSON];
        [self sendHTTP:c status:@"200 OK" type:@"application/json" body:[body dataUsingEncoding:NSUTF8StringEncoding]];
    } else if ([pathOnly isEqualToString:@"/api/screenshot"]) {
        NSData *jpg = [[PBCapture shared] jpegThumbnailMax:1280];
        if (jpg) [self sendHTTP:c status:@"200 OK" type:@"image/jpeg" body:jpg];
        else [self sendHTTP:c status:@"503 Service Unavailable" type:@"text/plain" body:[@"no frame" dataUsingEncoding:NSUTF8StringEncoding]];
    } else if ([pathOnly isEqualToString:@"/api/video-settings"]) {
        PBCapture *cap = [PBCapture shared];
        NSDictionary *vs = @{@"protocol": @"phonebase-video-settings", @"version": @1, @"supported": @YES,
                             @"maxFrameRate": @60, @"frameRate": @(cap.fps), @"maxBitrateMbps": @20,
                             @"bitrateMbps": @(cap.kbps/1000.0), @"requestedFrameRate": @(cap.fps)};
        NSData *d = [NSJSONSerialization dataWithJSONObject:vs options:0 error:nil];
        [self sendHTTP:c status:@"200 OK" type:@"application/json" body:d];
    } else {
        [self sendHTTP:c status:@"404 Not Found" type:@"text/plain" body:[@"not found" dataUsingEncoding:NSUTF8StringEncoding]];
    }
    close(c.fd);
}

- (void)controlLoop:(PBConn *)c initial:(NSMutableData *)buf {
    uint8_t tmp[8192];
    __block uint64_t lastSeq = 0;
    while (1) {
        while (buf.length < 2) {
            ssize_t n = recv(c.fd, tmp, sizeof(tmp), 0);
            if (n <= 0) return;
            [buf appendBytes:tmp length:n];
        }
        const uint8_t *p = buf.bytes;
        uint8_t b0 = p[0], b1 = p[1];
        NSUInteger off = 2;
        uint64_t len = b1 & 0x7F;
        if (len == 126) {
            if (buf.length < 4) continue;
            uint16_t v16; memcpy(&v16, p + 2, 2); len = CFSwapInt16BigToHost(v16);
            off = 4;
        } else if (len == 127) {
            if (buf.length < 10) continue;
            uint64_t v64; memcpy(&v64, p + 2, 8); len = CFSwapInt64BigToHost(v64);
            off = 10;
        }
        BOOL masked = (b1 & 0x80) != 0;
        NSUInteger need = off + (masked ? 4 : 0) + len;
        if (buf.length < need) {
            ssize_t n = recv(c.fd, tmp, sizeof(tmp), 0);
            if (n <= 0) return;
            [buf appendBytes:tmp length:n];
            continue;
        }
        uint8_t maskKey[4] = {0};
        if (masked) memcpy(maskKey, p + off, 4);
        NSMutableData *payload = [NSMutableData dataWithBytes:p + off + (masked ? 4 : 0) length:len];
        if (masked) {
            uint8_t *q = payload.mutableBytes;
            for (NSUInteger i = 0; i < len; i++) q[i] ^= maskKey[i % 4];
        }
        [buf replaceBytesInRange:NSMakeRange(0, need) withBytes:NULL length:0];
        uint8_t opcode = b0 & 0x0F;
        if (opcode == 0x8) return;   // close
        if (opcode == 0x9) {         // ping → 不处理
            continue;
        }
        if (opcode != 0x1 && opcode != 0x2) continue;
        NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
        if (![msg isKindOfClass:[NSDictionary class]]) continue;
        NSString *type = msg[@"type"];
        NSNumber *seq = [msg[@"seq"] isKindOfClass:[NSNumber class]] ? msg[@"seq"] : nil;
        BOOL ok = YES;
        if ([type isEqualToString:@"keepalive"]) {
            ok = YES;
        } else if ([type isEqualToString:@"pointer"]) {
            double x = [msg[@"x"] doubleValue], y = [msg[@"y"] doubleValue];
            NSString *action = msg[@"action"];
            if ([action isEqualToString:@"down"]) ok = [[PBTouch shared] down:x y:y];
            else if ([action isEqualToString:@"move"]) ok = [[PBTouch shared] move:x y:y];
            else if ([action isEqualToString:@"up"]) ok = [[PBTouch shared] up:x y:y];
            else if ([action isEqualToString:@"cancel"]) ok = [[PBTouch shared] up:x y:y];
        } else if ([type isEqualToString:@"button"]) {
            ok = [[PBTouch shared] button:(msg[@"button"] ?: @"")];
        } else if ([type isEqualToString:@"text"]) {
            ok = [[PBTouch shared] typeText:(msg[@"text"] ?: @"")];
        } else if ([type isEqualToString:@"key"]) {
            ok = NO;
        }
        if (seq) {
            NSDictionary *ack = @{@"type": @"ack", @"seq": seq, @"ok": @(ok)};
            NSData *d = [NSJSONSerialization dataWithJSONObject:ack options:0 error:nil];
            [self wsSend:c data:d];
        }
        if (type) lastSeq++;
    }
    (void)lastSeq;
}

@end


