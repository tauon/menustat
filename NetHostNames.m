#import "NetHostNames.h"
#include <sys/socket.h>
#include <sys/kern_control.h>
#include <sys/sys_domain.h>
#include <sys/ioctl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <fcntl.h>
#include <unistd.h>

// The private nstat wire protocol is published in Apple's xnu/bsd/net/ntstat.h.
// Only request domain extensions, never packet contents or per-packet updates.
// Unknown layouts are ignored. A missing/unavailable helper leaves PTR intact.
typedef struct { uint64_t context; uint32_t type; uint16_t length, flags; } HostMessage;
typedef struct {
    HostMessage header;
    uint64_t filter, events;
    uint32_t provider;
    int32_t pid;
    uint8_t uuid[16];
} HostSubscribe;
typedef struct { HostMessage header; uint64_t source; } HostQuery;

@implementation NetHostNames {
    dispatch_queue_t _queue;
    dispatch_source_t _reader;
    NSMutableDictionary<NSString *, NSString *> *_names;
    NSMutableOrderedSet<NSString *> *_recent;
    BOOL _deliveryPending;
    uint64_t _generation;
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _queue = queue;
        _names = [NSMutableDictionary dictionary];
        _recent = [NSMutableOrderedSet orderedSet];
    }
    return self;
}

- (void)dealloc { if (_reader) dispatch_source_cancel(_reader); }
- (NSDictionary<NSString *, NSString *> *)names { return [_names copy]; }

- (BOOL)start {
    if (_reader) return YES;
    // The kernel intentionally restricts domain metadata to privileged clients.
    if (geteuid() != 0) return NO;
    int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
    if (fd < 0) return NO;
    fcntl(fd, F_SETFD, FD_CLOEXEC);
    struct ctl_info info = {0};
    strlcpy(info.ctl_name, "com.apple.network.statistics", sizeof(info.ctl_name));
    struct sockaddr_ctl address = { .sc_len = sizeof(address), .sc_family = AF_SYSTEM,
                                   .ss_sysaddr = AF_SYS_CONTROL };
    if (ioctl(fd, CTLIOCGINFO, &info) < 0) { close(fd); return NO; }
    address.sc_id = info.ctl_id;
    if (connect(fd, (struct sockaddr *)&address, sizeof(address)) < 0) { close(fd); return NO; }
    int size = 1024 * 1024;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, sizeof(size));
    if (fcntl(fd, F_SETFL, O_NONBLOCK) < 0) { close(fd); return NO; }

    _generation++;
    uint64_t generation = _generation;
    __weak NetHostNames *weakSelf = self;
    _reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, _queue);
    dispatch_source_set_event_handler(_reader, ^{
        NetHostNames *owner = weakSelf;
        if (!owner || owner->_generation != generation) return;
        // Yield between batches so a connection storm cannot monopolize the
        // helper queue (which also handles fan restoration).
        uint8_t buffer[65536];
        for (unsigned batch = 0; batch < 64; batch++) {
            ssize_t length = recv(fd, buffer, sizeof(buffer), 0);
            if (length < 0 && (errno == EAGAIN || errno == EINTR)) return;
            if (length <= 0) { [owner stop]; return; }
            [owner consumeBytes:buffer length:(size_t)length socket:fd];
        }
    });
    dispatch_source_set_cancel_handler(_reader, ^{ close(fd); });
    dispatch_resume(_reader);
    // Kernel TCP/UDP plus Network.framework TCP/UDP/QUIC and logical connections.
    // Source-added notifications get one metadata query. Subsequent property
    // and state changes arrive as events; there is no periodic query-all.
    for (uint32_t provider = 2; provider <= 9; provider++) {
        if (provider == 6 || provider == 7) continue;
        HostSubscribe request = {0};
        request.header.type = 1002;
        request.header.length = sizeof(request);
        request.filter = 1ull << 41; // NSTAT_EXTENSION_FILTER_DOMAIN_INFO
        request.events = 0x20 | 0x80 | 0x200 | 0x2000; // state, owner, property, outbound
        request.provider = provider;
        if (send(fd, &request, sizeof(request), 0) < 0) { [self stop]; return NO; }
    }
    return YES;
}

- (void)stop {
    _generation++;
    if (_reader) { dispatch_source_cancel(_reader); _reader = nil; }
    [_names removeAllObjects];
    [_recent removeAllObjects];
    _deliveryPending = NO;
}

static NSString *numericHost(const uint8_t *bytes, size_t length) {
    if (length < 2) return nil;
    size_t expected = bytes[1] == AF_INET ? sizeof(struct sockaddr_in)
                    : bytes[1] == AF_INET6 ? sizeof(struct sockaddr_in6) : 0;
    if (!expected || length < expected || bytes[0] != expected) return nil;
    struct sockaddr_storage address = {0};
    memcpy(&address, bytes, expected);
    if (address.ss_family == AF_INET) {
        uint32_t ip = ntohl(((struct sockaddr_in *)&address)->sin_addr.s_addr);
        if (!ip || (ip >> 24) == 127 || (ip >> 28) == 14) return nil;
    } else {
        struct in6_addr *ip = &((struct sockaddr_in6 *)&address)->sin6_addr;
        if (IN6_IS_ADDR_UNSPECIFIED(ip) || IN6_IS_ADDR_LOOPBACK(ip) || IN6_IS_ADDR_MULTICAST(ip)) return nil;
    }
    char host[NI_MAXHOST];
    if (getnameinfo((struct sockaddr *)&address, (socklen_t)expected, host, sizeof(host), NULL, 0, NI_NUMERICHOST)) return nil;
    return @(host);
}

- (void)consumeBytes:(const uint8_t *)bytes length:(size_t)length socket:(int)fd {
    while (length >= sizeof(HostMessage)) {
        HostMessage header;
        memcpy(&header, bytes, sizeof(header));
        if (header.length < sizeof(header) || header.length > length) return;
        if (header.type == 10001 && header.length >= 32) { // source added
            HostQuery query = { .header = { .type = 1007, .length = sizeof(query) } };
            memcpy(&query.source, bytes + 16, sizeof(query.source));
            // A saturated socket can miss a name; never retry in a tight loop.
            send(fd, &query, sizeof(query), 0);
        } else if (header.type == 10007) { // extended source update
            [self consumeUpdate:bytes length:header.length];
        }
        bytes += header.length;
        length -= header.length;
    }
}

- (void)consumeUpdate:(const uint8_t *)bytes length:(size_t)length {
    // Header (32), counters (112), provider/reserved (8), then descriptor.
    if (length < 152) return;
    uint32_t provider;
    memcpy(&provider, bytes + 144, sizeof(provider));
    size_t descriptorSize, remoteOffset;
    switch (provider) {
        case 2: case 3: case 8: descriptorSize = 344; remoteOffset = 152; break;
        case 4: case 5: descriptorSize = 280; remoteOffset = 84; break;
        case 9: descriptorSize = 200; remoteOffset = 0; break;
        default: return;
    }
    size_t offset = 152 + descriptorSize;
    // domain_info: four 256-byte strings, sockaddr union (28), flags (4).
    if (length != offset + 8 + 1056) return;
    uint32_t type, size;
    memcpy(&type, bytes + offset, sizeof(type));
    memcpy(&size, bytes + offset + 4, sizeof(size));
    if (type != 1 || size != 1056) return;
    const uint8_t *domain = bytes + offset + 8;
    size_t nameLength = strnlen((const char *)domain, 256);
    if (!nameLength || nameLength > 253 || domain[1054]) return; // silent metadata
    NSString *name = [[NSString alloc] initWithBytes:domain length:nameLength encoding:NSUTF8StringEncoding];
    if (!name) return;
    // Display domain names, never arbitrary metadata/control characters.
    static NSCharacterSet *invalid;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ invalid = [[NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._"] invertedSet]; });
    if ([name rangeOfCharacterFromSet:invalid].location != NSNotFound) return;
    if ([name hasSuffix:@"."]) name = [name substringToIndex:name.length - 1];
    if (!name.length) return;
    name = name.lowercaseString;
    NSString *ip = remoteOffset ? numericHost(bytes + 152 + remoteOffset, 28) : nil;
    if (!ip) ip = numericHost(domain + 1024, 28);
    if (!ip || [ip isEqualToString:name]) return;
    [_recent removeObject:ip];
    [_recent addObject:ip];
    if ([_names[ip] isEqualToString:name]) return;
    _names[ip] = name;
    if (_names.count > 512) {
        [_names removeObjectForKey:_recent.firstObject];
        [_recent removeObjectAtIndex:0];
    }
    if (_deliveryPending) return;
    _deliveryPending = YES;
    uint64_t generation = _generation;
    __weak NetHostNames *weakSelf = self;
    // Coalesce bursts, with no wakeups at all while names are unchanged.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC * 250), _queue, ^{
        NetHostNames *owner = weakSelf;
        if (!owner || owner->_generation != generation) return;
        owner->_deliveryPending = NO;
        if (owner->_changedHandler) owner->_changedHandler();
    });
}
@end
