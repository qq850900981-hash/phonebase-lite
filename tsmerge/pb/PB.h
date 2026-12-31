#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

@interface PBCapture : NSObject
+ (instancetype)shared;
- (void)startWithPort:(uint16_t)port;
- (void)stop;
@property (nonatomic, copy, nullable) void (^frameHandler)(NSData *packet, BOOL keyframe);
@property (nonatomic, readonly) int width;
@property (nonatomic, readonly) int height;
@property (nonatomic, readonly) BOOL running;
@property (nonatomic, assign) int fps;
@property (nonatomic, assign) int kbps;
- (nullable NSData *)jpegThumbnailMax:(int)maxSide;
@end

@interface PBTouch : NSObject
+ (instancetype)shared;
- (BOOL)down:(double)x y:(double)y;
- (BOOL)move:(double)x y:(double)y;
- (BOOL)up:(double)x y:(double)y;
- (BOOL)button:(NSString *)name;
- (BOOL)typeText:(NSString *)text;
@end

@interface PBServer : NSObject
+ (instancetype)shared;
- (void)startOnPort:(uint16_t)port deviceName:(NSString *)name;
- (void)broadcastPacket:(NSData *)packet;
@property (nonatomic, readonly) uint16_t port;
@property (nonatomic, readonly, copy) NSString *deviceId;
@property (nonatomic, readonly) NSInteger viewers;
@end

@interface PBStatus : NSObject
+ (void)showInWindow:(id)window;
@end

NS_ASSUME_NONNULL_END
