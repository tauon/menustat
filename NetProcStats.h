#ifndef NetProcStats_h
#define NetProcStats_h

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Internal child entry point: attach the controlling terminal, then exec nettop.
FOUNDATION_EXPORT int NetProcStatsRunSampler(void);

@interface NetProcRow : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) pid_t pid;
@property (nonatomic) uint64_t bytesInPerSec;
@property (nonatomic) uint64_t bytesOutPerSec;
@end

@interface NetRemoteRow : NSObject
@property (nonatomic, copy) NSString *address;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint64_t bytesInPerSec;
@property (nonatomic) uint64_t bytesOutPerSec;
@property (nonatomic) uint64_t sampleBytesIn;
@property (nonatomic) uint64_t sampleBytesOut;
@end

// Process and remote-host rates from one managed nettop logging stream.
// Apple's nettop can observe userland/QUIC flows missing from an ordinary
// client's private NetworkStatistics subscription.
//
// Not thread-safe: call every method on the queue passed to the initializer.
// Stream parsing and query completions run on that queue too.
@interface NetProcStats : NSObject

- (instancetype)initWithQueue:(dispatch_queue_t)queue;

// NO if the sampler cannot be launched.
- (BOOL)start;

// Skip process-row allocation and sorting when only background totals are needed.
@property (nonatomic) BOOL includesDetails;
// Delivered once per completed interval, independent of UI queries. Raw byte
// deltas avoid rounding error and double counting when a menu opens repeatedly.
@property (nonatomic, copy, nullable) void (^sampleHandler)(NSArray<NetRemoteRow *> *hosts, NSTimeInterval time);
@property (nonatomic, copy, nullable) void (^unexpectedExitHandler)(void);

// Remote IPs aggregated across processes, from the same interval as queryRates.
// Names are asynchronously reverse-resolved; the numeric address is the fallback.
@property (nonatomic, readonly, copy) NSArray<NetRemoteRow *> *remoteRates;
@property (nonatomic, readonly) uint64_t linkBytesInPerSec;
@property (nonatomic, readonly) uint64_t linkBytesOutPerSec;
// Cache and in-flight lookups survive stop/start. Callback runs on the sampler
// queue, including while the menu is closed.
@property (nonatomic, copy, nullable) void (^nameResolvedHandler)(NSString *address, NSString *name);
- (void)resolveNamesForAddresses:(NSArray<NSString *> *)addresses;
// Prefer domains already associated with connections by macOS over PTR names.
- (void)recordObservedNames:(NSDictionary<NSString *, NSString *> *)names;
- (void)stop;

// Reports the latest complete one-second sample, sorted busiest first,
// excluding loopback. May wait for the next complete snapshot. Initial
// baseline, unavailable backend, or a concurrent query returns nil.
// Snapshot framing adds about one second of display latency.
- (void)queryRates:(void (^)(NSArray<NetProcRow *> * _Nullable rows))completion;

@end

NS_ASSUME_NONNULL_END

#endif /* NetProcStats_h */
