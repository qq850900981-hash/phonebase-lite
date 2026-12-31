// PBBoot.m —— 只新增，不改动对时软件原有任何代码与界面
// 作用：进程启动时（constructor，早于 main）把手机基座服务拉起来，监听 11019。
#import <Foundation/Foundation.h>
#import "PB.h"

__attribute__((constructor))
static void PBBootStart(void) {
    @autoreleasepool {
        uint16_t port = 11019;
        [[PBServer shared] startOnPort:port deviceName:@"投屏对时"];
        NSLog(@"[pb] base started port=%u deviceId=%@", port, [PBServer shared].deviceId);
    }
}
