#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Read-only connection metadata, used by the existing privileged helper.
// All methods and callbacks belong to the supplied serial queue.
@interface NetHostNames : NSObject
- (instancetype)initWithQueue:(dispatch_queue_t)queue;
- (BOOL)start;
- (void)stop;
@property (nonatomic, readonly, copy) NSDictionary<NSString *, NSString *> *names;
@property (nonatomic, copy, nullable) void (^changedHandler)(void);
@end

NS_ASSUME_NONNULL_END
