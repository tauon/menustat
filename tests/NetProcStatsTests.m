#import <Foundation/Foundation.h>
#include <time.h>
#include <assert.h>
#include <netdb.h>
#include <stdatomic.h>
static atomic_int lookupCount;
static int fixtureGetaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **result) {
    (void)node; (void)service; (void)hints;
    struct addrinfo *info = calloc(1, sizeof(*info));
    info->ai_addr = calloc(1, sizeof(struct sockaddr));
    info->ai_addrlen = sizeof(struct sockaddr);
    *result = info;
    return 0;
}
static int fixtureGetnameinfo(const struct sockaddr *address, socklen_t size, char *host, socklen_t hostSize,
                              char *service, socklen_t serviceSize, int flags) {
    (void)address; (void)size; (void)service; (void)serviceSize; (void)flags;
    atomic_fetch_add(&lookupCount, 1);
    strlcpy(host, "background.example", hostSize);
    return 0;
}
static void fixtureFreeaddrinfo(struct addrinfo *info) { free(info->ai_addr); free(info); }
#define getaddrinfo fixtureGetaddrinfo
#define getnameinfo fixtureGetnameinfo
#define freeaddrinfo fixtureFreeaddrinfo
static uint64_t now = 1000000000;
static uint64_t fixtureTime(clockid_t clock) { (void)clock; return now; }
#define clock_gettime_nsec_np fixtureTime
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#import "../NetProcStats.m"
#pragma clang diagnostic pop
#undef clock_gettime_nsec_np
#undef getaddrinfo
#undef getnameinfo
#undef freeaddrinfo

@interface FixtureStats : NetProcStats
@end
@implementation FixtureStats
- (void)resolveIP:(NSString *)ip { (void)ip; } // No DNS in deterministic fixtures.
@end

static void header(FixtureStats *stats) {
    [stats consumeLine:@",interface,bytes_in,bytes_out,"];
    now += 1000000000;
}
static NSArray<NetProcRow *> *rates(FixtureStats *stats) { return [stats valueForKey:@"rates"]; }

int main(void) {
    @autoreleasepool {
        FixtureStats *stats = [[FixtureStats alloc] initWithQueue:dispatch_get_main_queue()];
        header(stats);
        [stats consumeLine:@"replicatord.42,,1000,100,"];
        [stats consumeLine:@"quic6 fe80::1%en0.123<->fe80::2%en0.443,en0,1000,100,"];
        [stats consumeLine:@"local.43,,10000,10000,"];
        [stats consumeLine:@"tcp4 127.0.0.1:1<->127.0.0.1:2,lo0,10000,10000,"];
        header(stats);
        assert(!rates(stats)); // first completed snapshot is just a baseline
        [stats consumeLine:@"replicatord.42,,21001000,1100,"];
        [stats consumeLine:@"quic6 fe80::1%en0.123<->fe80::2%en0.443,en0,21001000,1100,"];
        [stats consumeLine:@"local.43,,1010000,1010000,"];
        [stats consumeLine:@"tcp4 127.0.0.1:1<->127.0.0.1:2,lo0,1010000,1010000,"];
        [stats consumeLine:@"short-lived.44,,4000,2000,"]; // no surviving connection row
        header(stats);
        NSArray<NetProcRow *> *rows = rates(stats);
        assert(rows.count == 2 && rows[0].pid == 42);
        assert(rows[0].bytesInPerSec == 21000000 && rows[0].bytesOutPerSec == 1000);
        assert(rows[1].bytesInPerSec == 4000 && rows[1].bytesOutPerSec == 2000);
        assert(stats.remoteRates.count == 2);
        assert([stats.remoteRates[0].address isEqual:@"fe80::2%en0"]);
        assert(stats.remoteRates[0].bytesInPerSec == 21000000);
        assert(stats.remoteRates[0].sampleBytesIn == 21000000 && stats.remoteRates[0].sampleBytesOut == 1000);
        assert([stats.remoteRates[1].address isEqual:@"Unknown peer"]);

        // A reset counter must not wrap into a huge throughput; a new flow
        // contributes immediately rather than losing its first sample.
        [stats consumeLine:@"replicatord.42,,10,10,"];
        [stats consumeLine:@"new.45,,500,250,"];
        [stats consumeLine:@"tcp4 10.0.0.1:22<->192.0.2.1:443,en0,500,250,"];
        header(stats);
        rows = rates(stats);
        assert(rows.count == 1 && rows[0].pid == 45 && rows[0].bytesInPerSec == 500);
        assert([stats.remoteRates[0].address isEqual:@"192.0.2.1"]);

        // Fragmented reads must not parse a half-written line as a sample.
        NSMutableData *input = [NSMutableData dataWithData:[@"fragmented.46,,12" dataUsingEncoding:NSUTF8StringEncoding]];
        [stats setValue:input forKey:@"input"];
        [stats consumeInput];
        assert(input.length > 0);
        [input appendData:[@"3,456,\r\n" dataUsingEncoding:NSUTF8StringEncoding]];
        [stats consumeInput];
        assert(input.length == 0);
        header(stats);
        assert(rates(stats).count == 1 && rates(stats)[0].bytesInPerSec == 123);
        [stats recordName:@"cached.example" forIP:@"2001:db8::1"];
        [stats recordName:@"2001:db8::2" forIP:@"2001:db8::2"];
        NSMutableDictionary *cache = [stats valueForKey:@"hostnames"];
        NetNameEntry *positive = cache[@"2001:db8::1"], *negative = cache[@"2001:db8::2"];
        assert(positive.expires - negative.expires > 3299); // one hour vs five minutes
        __block unsigned cachedCallbacks = 0;
        stats.nameResolvedHandler = ^(NSString *ip, NSString *name) {
            assert([ip isEqual:@"2001:db8::1"] && [name isEqual:@"cached.example"]);
            cachedCallbacks++;
        };
        [stats resolveNamesForAddresses:@[@"2001:db8::1"]];
        assert(cachedCallbacks == 1);
        [stats stop];
        assert([stats cachedName:@"2001:db8::1"] != nil); // retained across menu sessions
        negative.expires = 0;
        assert([stats cachedName:@"2001:db8::2"] == nil);
        for (int i = 0; i < 600; i++) [stats recordName:@"fixture.example" forIP:[NSString stringWithFormat:@"192.0.2.%d", i]];
        assert(cache.count == 512); // bounded, with eviction rather than permanent saturation
        [stats queryRates:^(NSArray<NetProcRow *> *result) { assert(!result); }];
        NetProcStats *background = [[NetProcStats alloc] initWithQueue:dispatch_get_main_queue()];
        NSOperationQueue *resolver = [background valueForKey:@"resolver"];
        resolver.suspended = YES;
        [background resolveNamesForAddresses:@[@"2001:db8::1", @"2001:db8::1"]];
        assert(resolver.operationCount == 1); // same address shares its pending work
        for (int i = 2; i < 20; i++) [background resolveNamesForAddresses:@[[NSString stringWithFormat:@"2001:db8::%d", i]]];
        assert(resolver.operationCount == 8 && resolver.maxConcurrentOperationCount == 2);
        [background stop]; // results must still populate the reusable cache after closing
        resolver.suspended = NO;
        [resolver waitUntilAllOperationsAreFinished];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:1];
        while ([[background valueForKey:@"resolving"] count] && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        assert(atomic_load(&lookupCount) == 8);
        assert([[background cachedName:@"2001:db8::1"] isEqual:@"background.example"]);
        [background resolveNamesForAddresses:@[@"2001:db8::1"]];
        assert(resolver.operationCount == 0); // reopening reuses the completed result
        // An already-running PTR lookup cannot erase a connection's domain,
        // even when it finishes later with a different CDN name.
        resolver.suspended = YES;
        [background resolveNamesForAddresses:@[@"2001:db8::99"]];
        [background recordObservedNames:@{@"2001:db8::99": @"actual.example"}];
        resolver.suspended = NO;
        [resolver waitUntilAllOperationsAreFinished];
        deadline = [NSDate dateWithTimeIntervalSinceNow:1];
        while ([[background valueForKey:@"resolving"] count] && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        }
        assert([[background cachedName:@"2001:db8::99"] isEqual:@"actual.example"]);
        [background recordName:@"2001:db8::99" forIP:@"2001:db8::99"];
        assert([[background cachedName:@"2001:db8::99"] isEqual:@"actual.example"]);
        [background recordObservedNames:@{@"2001:db8::99": @"new.example"}];
        assert([[background cachedName:@"2001:db8::99"] isEqual:@"new.example"]);
        FixtureStats *continuous = [[FixtureStats alloc] initWithQueue:dispatch_get_main_queue()];
        continuous.includesDetails = NO;
        __block uint64_t recorded = 0;
        __block unsigned samples = 0;
        continuous.sampleHandler = ^(NSArray<NetRemoteRow *> *remote, NSTimeInterval time) {
            assert(time > 0);
            for (NetRemoteRow *row in remote) recorded += row.sampleBytesIn;
            samples++;
        };
        header(continuous);
        [continuous consumeLine:@"background.1,,100,0,"];
        [continuous consumeLine:@"tcp4 10.0.0.1:1<->192.0.2.1:443,en0,100,0,"];
        header(continuous);
        [continuous consumeLine:@"background.1,,223,0,"];
        [continuous consumeLine:@"tcp4 10.0.0.1:1<->192.0.2.1:443,en0,223,0,"];
        header(continuous);
        assert(recorded == 123 && samples == 1 && rates(continuous) == nil);
        continuous.includesDetails = YES;
        [continuous consumeLine:@"background.1,,233,0,"];
        [continuous consumeLine:@"tcp4 10.0.0.1:1<->192.0.2.1:443,en0,233,0,"];
        header(continuous);
        assert(recorded == 133 && samples == 2 && rates(continuous).count == 1);
        puts("PASS: QUIC attribution, loopback exclusion, closed/new flows, endpoint parsing, resets, fragmented output, bounded persistent positive/negative DNS cache, stop");
    }
}
