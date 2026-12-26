#pragma once
#import <Foundation/Foundation.h>
#include "../adapter.h"
#include "../shared/volume_keys.h"

#if !BA_BROADCAST_ENGINE_HOST
@interface BAVolumeObserver : NSObject
@property(nonatomic, copy) void (^moved)(void);
@end
@implementation BAVolumeObserver
- (void)observeValueForKeyPath:(NSString *)__unused path ofObject:(id)__unused object change:(NSDictionary *)__unused change context:(void *)__unused context {
    self.moved();
}
@end
#endif
