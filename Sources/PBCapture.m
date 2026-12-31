#import "PB.h"
#import <ReplayKit/ReplayKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <UIKit/UIKit.h>
#import <CoreImage/CoreImage.h>
#import <math.h>

static NSData *PBHeader(uint8_t flags, uint64_t tsUs, NSUInteger payloadLen) {
    NSMutableData *d = [NSMutableData dataWithCapacity:20 + payloadLen];
    [d appendBytes:"PHB1" length:4];
    uint8_t ver = 1, zero = 0;
    [d appendBytes:&ver length:1];
    [d appendBytes:&flags length:1];
    [d appendBytes:&zero length:1];
    [d appendBytes:&zero length:1];
    uint64_t ts = CFSwapInt64HostToBig(tsUs);
    [d appendBytes:&ts length:8];
    uint32_t len = (uint32_t)CFSwapInt32HostToBig((uint32_t)payloadLen);
    [d appendBytes:&len length:4];
    return d;
}

static void PBEncodeCallback(void *refcon, void *frameRefcon,
                             OSStatus status, VTEncodeInfoFlags infoFlags,
                             CMSampleBufferRef sampleBuffer);

@interface PBCapture ()
- (void)emitSample:(CMSampleBufferRef)sample;
- (void)startPump;
- (void)pumpTick;
@end

@implementation PBCapture {
    RPScreenRecorder *_recorder;
    VTCompressionSessionRef _session;
    NSData *_avcC;
    CVPixelBufferRef _lastPixel;
    int _frameIndex;
    CIContext *_ci;
    int _curW, _curH;
    dispatch_source_t _pump;
    CMTime _lastEncodeTime;
}

+ (instancetype)shared {
    static PBCapture *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [PBCapture new]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _fps = 30; _kbps = 4000;
        _ci = [CIContext contextWithOptions:nil];
    }
    return self;
}

- (void)startWithPort:(uint16_t)port {
    if (_running) return;
    _recorder = [RPScreenRecorder sharedRecorder];
    _recorder.microphoneEnabled = NO;
    _running = YES;
    __weak typeof(self) weakSelf = self;
    [_recorder startCaptureWithHandler:^(CMSampleBufferRef sampleBuffer, RPSampleBufferType type, NSError *error) {
        if (type != RPSampleBufferTypeVideo) return;
        [weakSelf handleSample:sampleBuffer];
    } completionHandler:^(NSError *error) {
        PBCapture *s = weakSelf;
        if (error) {
            NSLog(@"[pb] capture start failed: %@", error);
            if (s) s->_running = NO;
        } else {
            NSLog(@"[pb] capture started");
        }
    }];
}

- (void)stop {
    if (!_running) return;
    if (_pump) { dispatch_source_cancel(_pump); _pump = nil; }
    [_recorder stopCaptureWithHandler:nil];
    if (_session) { VTCompressionSessionInvalidate(_session); CFRelease(_session); _session = NULL; }
    _running = NO;
}

- (BOOL)ensureSession:(int)w h:(int)h {
    if (_session && _curW == w && _curH == h) return YES;
    if (_session) { VTCompressionSessionInvalidate(_session); CFRelease(_session); _session = NULL; }
    _curW = w; _curH = h;
    _width = w; _height = h;
    NSDictionary *spec = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (id)kCVPixelBufferWidthKey: @(w),
        (id)kCVPixelBufferHeightKey: @(h),
    };
    OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault, (int32_t)w, (int32_t)h,
                                             kCMVideoCodecType_H264, NULL,
                                             (__bridge CFDictionaryRef)spec,
                                             NULL, PBEncodeCallback, (__bridge void *)self, &_session);
    if (st != noErr || !_session) {
        NSLog(@"[pb] VT session create failed %d", (int)st);
        return NO;
    }
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_MaxKeyFrameInterval,
                         (__bridge CFTypeRef)@(_fps * 2));
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_AverageBitRate,
                         (__bridge CFTypeRef)@(_kbps * 1000));
    VTCompressionSessionPrepareToEncodeFrames(_session);
    return YES;
}

- (void)handleSample:(CMSampleBufferRef)sample {
    if (!sample || !CMSampleBufferIsValid(sample)) return;
    CVImageBufferRef pix = CMSampleBufferGetImageBuffer(sample);
    if (!pix) return;
    int w = (int)CVPixelBufferGetWidth(pix);
    int h = (int)CVPixelBufferGetHeight(pix);
    if (![self ensureSession:w h:h]) return;
    if (_lastPixel) CVPixelBufferRelease(_lastPixel);
    _lastPixel = CVPixelBufferRetain(pix);
    [self startPump];   // 统一由帧泵按 fps 编码，屏幕静止也持续出帧
}

- (void)startPump {
    if (_pump) return;
    _lastEncodeTime = kCMTimeInvalid;
    int fps = _fps > 0 ? _fps : 30;
    double interval = 1.0 / (double)fps;
    _pump = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                  dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_timer(_pump,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)),
                              (uint64_t)(interval * NSEC_PER_SEC),
                              (uint64_t)(2 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(_pump, ^{ [weakSelf pumpTick]; });
    dispatch_resume(_pump);
    NSLog(@"[pb] frame pump started %d fps", fps);
}

- (void)pumpTick {
    @autoreleasepool {
        CVPixelBufferRef pix = _lastPixel;
        if (!pix || !_session || !_running) return;
        CMTime now = CMClockGetTime(CMClockGetHostTimeClock());
        if (CMTIME_IS_VALID(_lastEncodeTime)) {
            double gap = CMTimeGetSeconds(CMTimeSubtract(now, _lastEncodeTime));
            double need = 0.9 / (double)(_fps > 0 ? _fps : 30);
            if (gap < need) return;
        }
        _lastEncodeTime = now;
        int64_t ms = (int64_t)(CMTimeGetSeconds(now) * 1000.0);
        CVPixelBufferRetain(pix);
        VTCompressionSessionEncodeFrame(_session, pix, CMTimeMake(ms, 1000), kCMTimeInvalid,
                                        NULL, NULL, NULL);
        CVPixelBufferRelease(pix);
    }
}

- (void)emitSample:(CMSampleBufferRef)sample {
    BOOL key = YES;
    CMTime samplePts = CMSampleBufferGetPresentationTimeStamp(sample);
    uint64_t tsUs = CMTIME_IS_VALID(samplePts) ? (uint64_t)llround(CMTimeGetSeconds(samplePts) * 1e6) : 0;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sample, false);
    if (atts && CFArrayGetCount(atts) > 0) {
        CFDictionaryRef a = (CFDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
        key = !CFDictionaryContainsKey(a, kCMSampleAttachmentKey_NotSync);
    }
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sample);
    if (fmt && CMFormatDescriptionGetMediaSubType(fmt) == kCMVideoCodecType_H264) {
        size_t spsLen = 0, ppsLen = 0, spsCount = 0;
        const uint8_t *sps = NULL, *pps = NULL;
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, &sps, &spsLen, &spsCount, NULL);
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 1, &pps, &ppsLen, NULL, NULL);
        if (sps && pps && spsLen > 3 && ppsLen) {
            NSMutableData *cfg = [NSMutableData data];
            uint8_t hdr[5] = {1, sps[1], sps[2], sps[3], 0xFF};
            [cfg appendBytes:hdr length:5];
            uint8_t nsps = 0xE1;
            [cfg appendBytes:&nsps length:1];
            uint16_t l = CFSwapInt16HostToBig((uint16_t)spsLen);
            [cfg appendBytes:&l length:2];
            [cfg appendBytes:sps length:spsLen];
            uint8_t npps = 1;
            [cfg appendBytes:&npps length:1];
            l = CFSwapInt16HostToBig((uint16_t)ppsLen);
            [cfg appendBytes:&l length:2];
            [cfg appendBytes:pps length:ppsLen];
            if (!_avcC || ![_avcC isEqualToData:cfg]) {
                _avcC = cfg;
                NSMutableData *pkt = [PBHeader(2, tsUs, cfg.length) mutableCopy];
                [pkt appendData:cfg];
                if (self.frameHandler) self.frameHandler(pkt, NO);
            }
        }
    }
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sample);
    if (!bb) return;
    size_t total = CMBlockBufferGetDataLength(bb);
    NSMutableData *payload = [NSMutableData dataWithLength:total];
    OSStatus st = CMBlockBufferCopyDataBytes(bb, 0, total, payload.mutableBytes);
    if (st != noErr) return;
    NSMutableData *pkt = [PBHeader(key ? 1 : 0, tsUs, total) mutableCopy];
    [pkt appendData:payload];
    if (self.frameHandler) self.frameHandler(pkt, key);
}

- (NSData *)jpegThumbnailMax:(int)maxSide {
    CVPixelBufferRef pix = _lastPixel;
    if (!pix) return nil;
    CIImage *img = [CIImage imageWithCVPixelBuffer:pix];
    CGSize sz = img.extent.size;
    CGFloat scale = MIN(1.0, (CGFloat)maxSide / MAX(sz.width, sz.height));
    CIImage *small = scale < 0.999 ? [img imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)] : img;
    CGImageRef cg = [_ci createCGImage:small fromRect:small.extent];
    if (!cg) return nil;
    UIImage *ui = [UIImage imageWithCGImage:cg];
    CGImageRelease(cg);
    return UIImageJPEGRepresentation(ui, 0.7);
}

@end

static void PBEncodeCallback(void *refcon, void *frameRefcon,
                             OSStatus status, VTEncodeInfoFlags infoFlags,
                             CMSampleBufferRef sampleBuffer) {
    if (status != noErr || !sampleBuffer) return;
    PBCapture *cap = (__bridge PBCapture *)refcon;
    [cap emitSample:sampleBuffer];
}
