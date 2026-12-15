#import "NetProcStats.h"
#import "NetInfo.h"
#include <fcntl.h>
#include <unistd.h>
#include <netdb.h>
#include <time.h>
#include <float.h>
#include <spawn.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>

int NetProcStatsRunSampler(void) {
    // The child starts in its own session. Binding its controlling terminal
    // makes the kernel send SIGHUP if the owner crashes or is force-quit.
    // Merely attaching stdin to a PTY does not provide this guarantee.
    if (getsid(0) != getpid() || ioctl(STDIN_FILENO, TIOCSCTTY, 0) < 0
        || tcsetpgrp(STDIN_FILENO, getpgrp()) < 0 || getppid() == 1) return 1;
    char *arguments[] = {"/usr/bin/nettop", "-L", "0", "-n", "-x", "-s", "1",
                         "-t", "external", "-t", "undefined", "-J", "interface,bytes_in,bytes_out", NULL};
    execv(arguments[0], arguments);
    return 1;
}

@implementation NetProcRow
@end
@implementation NetRemoteRow
@end

@interface NetFlowSample : NSObject
@property (nonatomic, copy) NSString *peer;
@property (nonatomic) BOOL loopback;
@property (nonatomic) uint64_t rx;
@property (nonatomic) uint64_t tx;
@end
@implementation NetFlowSample
@end

@interface NetProcessSample : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint64_t rx;
@property (nonatomic) uint64_t tx;
@property (nonatomic) NSMutableDictionary<NSString *, NetFlowSample *> *flows;
@end
@implementation NetProcessSample
- (instancetype)init {
    if ((self = [super init])) _flows = [NSMutableDictionary dictionary];
    return self;
}
@end

@interface NetNameEntry : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic) NSTimeInterval expires;
@property (nonatomic) NSTimeInterval lastUsed;
@property (nonatomic) BOOL observed;
@end
@implementation NetNameEntry
@end

@implementation NetProcStats {
    dispatch_queue_t _queue;
    pid_t _pid;
    dispatch_source_t _reader;
    NSMutableData *_input;
    NSMutableDictionary<NSNumber *, NetProcessSample *> *_snapshot;
    NSDictionary<NSNumber *, NetProcessSample *> *_previous;
    NetProcessSample *_currentProcess;
    BOOL _skipFlows;
    uint64_t _snapshotTime;
    NSTimeInterval _snapshotWallTime;
    uint64_t _previousTime;
    BOOL _haveHeader;
    NSUInteger _rxColumn, _txColumn, _interfaceColumn;
    NSArray<NetProcRow *> *_rates;
    NSArray<NetRemoteRow *> *_remoteRates;
    void (^_completion)(NSArray<NetProcRow *> *);
    uint64_t _generation;
    NetInfo *_link;
    uint64_t _snapshotLinkIn, _snapshotLinkOut;
    uint64_t _linkBytesInPerSec, _linkBytesOutPerSec;
    NSMutableDictionary<NSString *, NetNameEntry *> *_hostnames;
    NSOperationQueue *_resolver;
    NSMutableSet<NSString *> *_resolving;
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _queue = queue;
        _includesDetails = YES;
        _hostnames = [NSMutableDictionary dictionary];
        _resolving = [NSMutableSet set];
        _resolver = [NSOperationQueue new];
        _resolver.maxConcurrentOperationCount = 2;
        _resolver.qualityOfService = NSQualityOfServiceUtility;
    }
    return self;
}

- (void)dealloc {
    if (_reader) dispatch_source_cancel(_reader);
    if (_pid > 0) kill(_pid, SIGTERM);
}

- (BOOL)start {
    if (_pid > 0) return YES;
    // A PTY makes nettop line-buffer its logging output. A regular pipe can
    // hold many samples in stdio's buffer, producing stale or bursty rates.
    int master = posix_openpt(O_RDWR | O_NOCTTY | O_NONBLOCK);
    if (master < 0) return NO;
    if (grantpt(master) || unlockpt(master)) { close(master); return NO; }
    char *slaveName = ptsname(master);
    if (!slaveName) { close(master); return NO; }
    fcntl(master, F_SETFD, FD_CLOEXEC);
    _generation++;
    _input = [NSMutableData data];
    _snapshot = [NSMutableDictionary dictionary];
    _previous = nil;
    _rates = nil;
    _remoteRates = @[];
    _haveHeader = NO;
    _previousTime = 0;
    _link = [NetInfo new];

    // nettop watches stdin even in logging mode; EOF makes it spin. Launch
    // through our tiny exec entry point to establish a controlling terminal,
    // keeping stdin asleep while open and guaranteeing SIGHUP on owner exit.
    posix_spawnattr_t attributes = NULL;
    posix_spawn_file_actions_t files = NULL;
    int error = posix_spawnattr_init(&attributes);
    if (!error) error = posix_spawn_file_actions_init(&files);
    sigset_t defaults, mask;
    sigfillset(&defaults);
    sigemptyset(&mask);
    if (!error) error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                                               | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
    if (!error) error = posix_spawnattr_setsigdefault(&attributes, &defaults);
    if (!error) error = posix_spawnattr_setsigmask(&attributes, &mask);
    if (!error) error = posix_spawn_file_actions_addopen(&files, STDIN_FILENO, slaveName, O_RDWR, 0);
    if (!error) error = posix_spawn_file_actions_adddup2(&files, STDIN_FILENO, STDOUT_FILENO);
    if (!error) error = posix_spawn_file_actions_addopen(&files, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    const char *executable = NSBundle.mainBundle.executablePath.fileSystemRepresentation;
    char *arguments[] = {(char *)executable, "--network-sampler", NULL};
    char *environment[] = {"PATH=/usr/bin:/bin", "LC_ALL=C", "TERM=dumb", NULL};
    pid_t pid = 0;
    if (!error) error = executable ? posix_spawn(&pid, executable, &files, &attributes, arguments, environment) : ENOENT;
    if (files) posix_spawn_file_actions_destroy(&files);
    if (attributes) posix_spawnattr_destroy(&attributes);
    if (error) { close(master); return NO; }
    _pid = pid;
    uint64_t generation = _generation;
    __weak NetProcStats *weakSelf = self;
    // Reap without blocking a sampling queue or dedicating a waiting thread.
    // This source owns itself until the child exits, even after stop/dealloc.
    __block dispatch_source_t termination = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)pid, DISPATCH_PROC_EXIT, _queue);
    dispatch_source_set_event_handler(termination, ^{
        NetProcStats *owner = weakSelf;
        if (owner && owner->_generation == generation) [owner samplerEnded];
        while (waitpid(pid, NULL, 0) < 0 && errno == EINTR) { }
        dispatch_source_cancel(termination);
        termination = nil;
    });
    dispatch_resume(termination);
    _reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, master, 0, _queue);
    dispatch_source_set_event_handler(_reader, ^{
        NetProcStats *owner = weakSelf;
        if (!owner || owner->_generation != generation) return;
        uint8_t buffer[16384];
        ssize_t count;
        while ((count = read(master, buffer, sizeof(buffer))) > 0) {
            [owner->_input appendBytes:buffer length:(NSUInteger)count];
            [owner consumeInput];
            if (owner->_generation != generation) return;
        }
        if (count == 0 || (count < 0 && errno != EAGAIN && errno != EINTR)) [owner samplerEnded];
    });
    dispatch_source_set_cancel_handler(_reader, ^{ close(master); });
    dispatch_resume(_reader);
    return YES;
}

- (void)samplerEnded {
    [self stop];
    if (_unexpectedExitHandler) _unexpectedExitHandler();
}

- (void)stop {
    _generation++;
    if (_reader) { dispatch_source_cancel(_reader); _reader = nil; }
    if (_pid > 0) kill(_pid, SIGTERM);
    _pid = 0;
    _rates = nil;
    _remoteRates = @[];
    _currentProcess = nil;
    _snapshot = nil;
    _previous = nil;
    _input = nil;
    if (_completion) {
        void (^completion)(NSArray *) = _completion;
        _completion = nil;
        completion(nil);
    }
}

- (NSArray<NetRemoteRow *> *)remoteRates { return _remoteRates ?: @[]; }
- (uint64_t)linkBytesInPerSec { return _linkBytesInPerSec; }
- (uint64_t)linkBytesOutPerSec { return _linkBytesOutPerSec; }

- (void)setIncludesDetails:(BOOL)includesDetails {
    if (_includesDetails == includesDetails) return;
    _includesDetails = includesDetails;
    _rates = nil;
    if (!includesDetails && _completion) {
        void (^completion)(NSArray *) = _completion;
        _completion = nil;
        completion(nil);
    }
}

- (void)queryRates:(void (^)(NSArray<NetProcRow *> * _Nullable))completion {
    if (!_pid || !_includesDetails || _completion) { completion(nil); return; }
    if (_rates) { completion(_rates); _rates = nil; return; }
    _completion = [completion copy];
}

- (void)consumeInput {
    // Scan with a cursor and compact once per read. Removing each line from
    // the front repeatedly copied the remaining snapshot (quadratic work).
    NSMutableData *input = _input;
    const uint8_t *bytes = input.bytes;
    NSUInteger consumed = 0, count = input.length;
    while (consumed < count) {
        const uint8_t *newline = memchr(bytes + consumed, '\n', count - consumed);
        if (!newline) break;
        NSUInteger end = (NSUInteger)(newline - bytes);
        NSUInteger length = end - consumed;
        if (length && bytes[end - 1] == '\r') length--;
        NSString *line = [[NSString alloc] initWithBytes:bytes + consumed length:length encoding:NSUTF8StringEncoding];
        if (line) [self consumeLine:line];
        // A completion is allowed to stop the sampler while delivering rows.
        if (_input != input) return;
        consumed = end + 1;
    }
    if (consumed) [_input replaceBytesInRange:NSMakeRange(0, consumed) withBytes:NULL length:0];
    if (_input.length > 1024 * 1024) [self stop];
}

- (void)consumeLine:(NSString *)line {
    NSRange arrow = [line rangeOfString:@"<->"];
    if (_skipFlows && arrow.location != NSNotFound) return;
    NSArray<NSString *> *fields = [line componentsSeparatedByString:@","];
    if (fields.count < 4) return;
    if ([fields containsObject:@"bytes_in"] && [fields containsObject:@"bytes_out"]) {
        // The next header is the unambiguous end of the preceding snapshot.
        // Keep the link sample from that snapshot's START, so its delta uses
        // the same interval as the process counters, despite the display lag.
        uint64_t generation = _generation;
        if (_haveHeader) [self finishSnapshot];
        if (_generation != generation) return;
        _rxColumn = [fields indexOfObject:@"bytes_in"];
        _txColumn = [fields indexOfObject:@"bytes_out"];
        _interfaceColumn = [fields indexOfObject:@"interface"];
        _snapshot = [NSMutableDictionary dictionary];
        _currentProcess = nil;
        _skipFlows = NO;
        _snapshotTime = clock_gettime_nsec_np(CLOCK_MONOTONIC);
        _snapshotWallTime = NSDate.date.timeIntervalSince1970;
        net_info *link = [_link getInterfaceStats];
        _snapshotLinkIn = link ? link->delta_bytes_in : 0;
        _snapshotLinkOut = link ? link->delta_bytes_out : 0;
        _haveHeader = YES;
        return;
    }
    if (!_haveHeader || fields.count <= MAX(_rxColumn, MAX(_txColumn, _interfaceColumn))) return;
    NSString *label = fields[0];
    uint64_t rx = strtoull(fields[_rxColumn].UTF8String, NULL, 10);
    uint64_t tx = strtoull(fields[_txColumn].UTF8String, NULL, 10);
    if (arrow.location == NSNotFound) {
        NSRange dot = [label rangeOfString:@"." options:NSBackwardsSearch];
        if (dot.location == NSNotFound) { _currentProcess = nil; return; }
        NSString *pidText = [label substringFromIndex:dot.location + 1];
        if (!pidText.length || [pidText rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound) {
            _currentProcess = nil; return;
        }
        NSNumber *pid = @(pidText.intValue);
        NSString *name = [label substringToIndex:dot.location];
        NetProcessSample *previous = _previous[pid];
        _skipFlows = previous && rx == previous.rx && tx == previous.tx && [name isEqual:previous.name];
        if (_skipFlows) {
            // Immutable snapshot sharing: idle processes need no new flow
            // dictionary, address parsing, or rate aggregation.
            _currentProcess = previous;
            _snapshot[pid] = previous;
            return;
        }
        _currentProcess = [NetProcessSample new];
        _currentProcess.name = name;
        _currentProcess.rx = rx;
        _currentProcess.tx = tx;
        _snapshot[pid] = _currentProcess;
        return;
    }
    if (!_currentProcess) return;
    NSString *interface = fields[_interfaceColumn];
    NSString *key = [NSString stringWithFormat:@"%@|%@", label, interface];
    NetFlowSample *flow = _currentProcess.flows[key];
    if (!flow) {
        flow = [NetFlowSample new];
        flow.loopback = [interface isEqualToString:@"lo0"];
        NSString *endpoint = [label substringFromIndex:NSMaxRange(arrow)];
        // nettop separates IPv4 ports with ':' and IPv6 ports with '.'.
        NSString *separator = [label hasPrefix:@"tcp4 "] || [label hasPrefix:@"udp4 "] || [label hasPrefix:@"quic4 "] ? @":" : @".";
        NSRange port = [endpoint rangeOfString:separator options:NSBackwardsSearch];
        flow.peer = port.location == NSNotFound ? endpoint : [endpoint substringToIndex:port.location];
        if ([flow.peer isEqualToString:@"*"] || !flow.peer.length) flow.peer = @"Unknown peer";
        _currentProcess.flows[key] = flow;
    }
    flow.rx += rx;
    flow.tx += tx;
}

static uint64_t delta(uint64_t now, uint64_t before) { return now >= before ? now - before : 0; }

- (void)finishSnapshot {
    BOOL haveInterval = _previousTime && _snapshotTime > _previousTime;
    double seconds = haveInterval ? (double)(_snapshotTime - _previousTime) / 1e9 : 1;
    NSMutableArray<NetProcRow *> *rows = [NSMutableArray array];
    NSMutableDictionary<NSString *, NetRemoteRow *> *hosts = [NSMutableDictionary dictionary];
    if (haveInterval) for (NSNumber *pid in _snapshot) {
        NetProcessSample *process = _snapshot[pid];
        NetProcessSample *previous = _previous[pid];
        if (process == previous) continue;
        if (previous && ![previous.name isEqual:process.name]) previous = nil;
        uint64_t rx = delta(process.rx, previous.rx), tx = delta(process.tx, previous.tx);
        if (!rx && !tx) continue;
        uint64_t loopRx = 0, loopTx = 0, knownRx = 0, knownTx = 0;
        for (NSString *key in process.flows) {
            NetFlowSample *flow = process.flows[key];
            if (flow.loopback) {
                NetFlowSample *old = previous.flows[key];
                loopRx += delta(flow.rx, old.rx);
                loopTx += delta(flow.tx, old.tx);
            }
        }
        rx = rx > loopRx ? rx - loopRx : 0;
        tx = tx > loopTx ? tx - loopTx : 0;
        for (NSString *key in process.flows) {
            NetFlowSample *flow = process.flows[key];
            NetFlowSample *old = previous.flows[key];
            uint64_t flowRx = delta(flow.rx, old.rx), flowTx = delta(flow.tx, old.tx);
            if (flow.loopback) continue;
            // Process counters are authoritative, including closed flows.
            // Bound newly appearing flow totals to avoid resurrecting history.
            flowRx = MIN(flowRx, rx > knownRx ? rx - knownRx : 0);
            flowTx = MIN(flowTx, tx > knownTx ? tx - knownTx : 0);
            knownRx += flowRx; knownTx += flowTx;
            [self addHost:flow.peer rx:flowRx tx:flowTx seconds:seconds hosts:hosts];
        }
        [self addHost:@"Unknown peer" rx:rx > knownRx ? rx - knownRx : 0
                   tx:tx > knownTx ? tx - knownTx : 0 seconds:seconds hosts:hosts];
        if ((!rx && !tx) || !_includesDetails) continue;
        NetProcRow *row = [NetProcRow new];
        row.pid = pid.intValue;
        row.name = process.name;
        row.bytesInPerSec = (uint64_t)(rx / seconds);
        row.bytesOutPerSec = (uint64_t)(tx / seconds);
        [rows addObject:row];
    }
    _previous = _snapshot;
    _previousTime = _snapshotTime;
    _linkBytesInPerSec = _snapshotLinkIn;
    _linkBytesOutPerSec = _snapshotLinkOut;
    _rates = haveInterval && _includesDetails ? [rows sortedArrayUsingComparator:^(NetProcRow *a, NetProcRow *b) {
        uint64_t left = a.bytesInPerSec + a.bytesOutPerSec, right = b.bytesInPerSec + b.bytesOutPerSec;
        return left == right ? [@(a.pid) compare:@(b.pid)] : (left > right ? NSOrderedAscending : NSOrderedDescending);
    }] : nil;
    _remoteRates = _includesDetails ? [hosts.allValues sortedArrayUsingComparator:^(NetRemoteRow *a, NetRemoteRow *b) {
        uint64_t left = a.bytesInPerSec + a.bytesOutPerSec, right = b.bytesInPerSec + b.bytesOutPerSec;
        return left == right ? [a.address compare:b.address] : (left > right ? NSOrderedAscending : NSOrderedDescending);
    }] : hosts.allValues;
    for (NetRemoteRow *host in _remoteRates) {
        if ([host.name isEqualToString:host.address]) [self resolveIP:host.address];
    }
    if (haveInterval && _sampleHandler) _sampleHandler(_remoteRates, _snapshotWallTime);
    if (_completion) {
        void (^completion)(NSArray *) = _completion;
        _completion = nil;
        completion(_rates);
        _rates = nil;
    }
}

- (void)addHost:(NSString *)ip rx:(uint64_t)rx tx:(uint64_t)tx seconds:(double)seconds
          hosts:(NSMutableDictionary<NSString *, NetRemoteRow *> *)hosts {
    if (!rx && !tx) return;
    NetRemoteRow *host = hosts[ip];
    if (!host) {
        host = [NetRemoteRow new];
        host.address = ip;
        host.name = [self cachedName:ip] ?: ip;
        hosts[ip] = host;
    }
    host.bytesInPerSec += (uint64_t)(rx / seconds);
    host.bytesOutPerSec += (uint64_t)(tx / seconds);
    host.sampleBytesIn += rx;
    host.sampleBytesOut += tx;
}

- (NSString *)cachedName:(NSString *)ip {
    NetNameEntry *entry = _hostnames[ip];
    if (!entry) return nil;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (entry.expires <= now) { [_hostnames removeObjectForKey:ip]; return nil; }
    entry.lastUsed = now;
    return entry.name;
}

- (void)resolveNamesForAddresses:(NSArray<NSString *> *)addresses {
    for (NSString *ip in addresses) {
        NSString *name = [self cachedName:ip];
        if (name) {
            if (_nameResolvedHandler) _nameResolvedHandler(ip, name);
        } else [self resolveIP:ip];
    }
}

- (void)recordName:(NSString *)name forIP:(NSString *)ip {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    NetNameEntry *existing = _hostnames[ip];
    if (existing.observed && existing.expires > now) return;
    NetNameEntry *entry = [NetNameEntry new];
    entry.name = name;
    entry.lastUsed = now;
    entry.expires = now + ([name isEqualToString:ip] ? 300 : 3600);
    _hostnames[ip] = entry;
    if (_hostnames.count > 512) {
        NSString *oldest = nil;
        NSTimeInterval oldestTime = DBL_MAX;
        for (NSString *key in _hostnames) {
            if (_hostnames[key].lastUsed < oldestTime) {
                oldestTime = _hostnames[key].lastUsed;
                oldest = key;
            }
        }
        if (oldest) [_hostnames removeObjectForKey:oldest];
    }
}

- (void)recordObservedNames:(NSDictionary<NSString *, NSString *> *)names {
    for (NSString *ip in names) {
        NSString *name = names[ip];
        if (!ip.length || ip.length > 256 || !name.length || name.length > 253 || [name isEqualToString:ip]) continue;
        NetNameEntry *entry = _hostnames[ip];
        if (entry.observed && [entry.name isEqualToString:name]) continue;
        // Use the same bounded cache. A later PTR completion must not replace
        // the actual domain with a CDN reverse name or a negative answer.
        entry.observed = NO;
        [self recordName:name forIP:ip];
        entry = _hostnames[ip];
        entry.observed = YES;
        entry.expires = NSProcessInfo.processInfo.systemUptime + 24 * 3600;
        if (_nameResolvedHandler) _nameResolvedHandler(ip, name);
    }
}

- (void)resolveIP:(NSString *)ip {
    if ([ip isEqualToString:@"Unknown peer"] || [self cachedName:ip]
        || [_resolving containsObject:ip] || _resolving.count >= 8) return;
    [_resolving addObject:ip];
    __weak NetProcStats *weakSelf = self;
    dispatch_queue_t queue = _queue;
    [_resolver addOperationWithBlock:^{
        if (!weakSelf) return;
        struct addrinfo hints = {0}, *address = NULL;
        hints.ai_flags = AI_NUMERICHOST;
        NSString *name = ip;
        if (!getaddrinfo(ip.UTF8String, NULL, &hints, &address)) {
            char host[NI_MAXHOST];
            if (!getnameinfo(address->ai_addr, address->ai_addrlen, host, sizeof(host), NULL, 0, NI_NAMEREQD)) name = @(host);
            freeaddrinfo(address);
        }
        dispatch_async(queue, ^{
            NetProcStats *owner = weakSelf;
            if (!owner) return;
            // A lookup started while visible can finish while closed. Keep
            // its result for the next open; no sampling or polling is needed.
            [owner recordName:name forIP:ip];
            [owner->_resolving removeObject:ip];
            if (owner->_nameResolvedHandler) owner->_nameResolvedHandler(ip, [owner cachedName:ip] ?: name);
        });
    }];
}
@end
