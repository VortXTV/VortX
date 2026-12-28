
// Appended to VXTrailerNetworkOwner.m by scripts/test-apple-trailer-window-cap.sh.
// No live listener, socket or HTTP scheme. Exercise the actual URLSession delegate
// and owner retry path using a protocol installed on this fixture session alone.
#include <assert.h>
#include <stdatomic.h>

static atomic_uint fixtureRequests;
static dispatch_semaphore_t fixtureBegan;

@interface VXFixtureProtocol : NSURLProtocol
@end
@implementation VXFixtureProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)stopLoading {}
- (void)startLoading {
    unsigned attempt = atomic_fetch_add(&fixtureRequests, 1) + 1;
    NSString *name = self.request.URL.lastPathComponent;
    assert([self.request.URL.scheme isEqualToString:@"vxwindow"]);
    assert([[self.request valueForHTTPHeaderField:@"User-Agent"] isEqualToString:@"fixture"]);
    if ([name isEqualToString:@"slow"]) {
        if (attempt == 1) {
            assert([self.request.URL.query isEqualToString:@"range=64-1048639"]);
            [self.client URLProtocol:self didFailWithError:[NSError errorWithDomain:NSURLErrorDomain
                code:NSURLErrorTimedOut userInfo:nil]];
            return;
        }
        // A slow leg halves a one MiB request and holds that size for subsequent windows.
        NSUInteger bytes = 512 * 1024;
        NSUInteger first = 64 + (attempt - 2) * bytes;
        NSString *range = [NSString stringWithFormat:@"range=%lu-%lu", (unsigned long)first, (unsigned long)(first + bytes - 1)];
        assert([self.request.URL.query isEqualToString:range]);
        NSHTTPURLResponse *part = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:200
            HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"video/mp4"}];
        [self.client URLProtocol:self didReceiveResponse:part cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        NSMutableData *payload = [NSMutableData dataWithLength:bytes];
        for (NSUInteger i = 0; i < bytes; i++) {
            ((uint8_t *)payload.mutableBytes)[i] = (uint8_t)((first + i) % 251);
        }
        [self.client URLProtocol:self didLoadData:payload];
        [self.client URLProtocolDidFinishLoading:self];
        return;
    }
    if ([name isEqualToString:@"cut-middle"]) {
        // The second 1 MiB window ends cleanly but short. Never emit its partial
        // bytes and never restart the first window. Retry exactly the missing range.
        NSUInteger bytes = 1024 * 1024;
        NSUInteger index = attempt == 1 ? 0 : attempt <= 3 ? 1 : 2;
        NSUInteger first = 64 + index * bytes;
        NSString *range = [NSString stringWithFormat:@"range=%lu-%lu", (unsigned long)first, (unsigned long)(first + bytes - 1)];
        assert([self.request.URL.query isEqualToString:range]);
        NSHTTPURLResponse *part = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:200
            HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"video/mp4"}];
        [self.client URLProtocol:self didReceiveResponse:part cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        NSMutableData *payload = [NSMutableData dataWithLength:attempt == 2 ? bytes / 2 : bytes];
        for (NSUInteger i = 0; i < payload.length; i++) {
            ((uint8_t *)payload.mutableBytes)[i] = (uint8_t)((first + i) % 251);
        }
        [self.client URLProtocol:self didLoadData:payload];
        [self.client URLProtocolDidFinishLoading:self];
        return;
    }
    if ([name isEqualToString:@"cancel"]) {
        dispatch_semaphore_signal(fixtureBegan);
        return;
    }
    NSInteger status = 200;
    NSMutableDictionary *headers = [@{@"Content-Type": @"video/mp4"} mutableCopy];
    if ([name isEqualToString:@"declared"]) { headers[@"Content-Length"] = @"1048577"; }
    if ([name isEqualToString:@"wrong-offset"]) {
        status = 206;
        headers[@"Content-Range"] = @"bytes 0-63/200";
    }
    if ([name isEqualToString:@"forbidden"]) { status = 403; }
    if ([name isEqualToString:@"busy"] && attempt == 1) { status = 503; }
    if ([name isEqualToString:@"timeout"] && attempt == 1) {
        [self.client URLProtocol:self didFailWithError:
            [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]];
        return;
    }
    if ([name isEqualToString:@"partial"]) {
        status = 206;
        headers[@"Content-Range"] = attempt == 1 ? @"bytes 64-95/200" : @"bytes 96-127/200";
        NSString *query = attempt == 1 ? @"range=64-127" : @"range=96-127";
        assert([self.request.URL.query isEqualToString:query]);
    }
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
        statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:headers];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    // Never send a body or EOF. The receiver must cancel from headers alone.
    if (status >= 400 || [name isEqualToString:@"declared"] || [name isEqualToString:@"wrong-offset"]) {
        return;
    }
    [self.client URLProtocol:self didLoadData:[NSMutableData dataWithLength:32]];
    if (![name isEqualToString:@"partial"] && ![name isEqualToString:@"short"]) {
        [self.client URLProtocol:self didLoadData:[NSMutableData dataWithLength:32]];
    }
    // A peer without Content-Length sends one byte too many and never ends.
    if ([name isEqualToString:@"overflow"]) {
        [self.client URLProtocol:self didLoadData:[NSMutableData dataWithLength:1]];
        return;
    }
    [self.client URLProtocolDidFinishLoading:self];
}
@end

@interface VXFixtureOwner : VXTrailerNetworkOwner
@property(nonatomic, strong) dispatch_semaphore_t done;
@property(nonatomic, assign) NSUInteger delivered;
@end
@implementation VXFixtureOwner
- (void)sendData:(NSData *)data connection:(VXTrailerConnectionState *)state
      completion:(void (^)(BOOL))completion {
    if ([state.upstreamURL.lastPathComponent isEqualToString:@"slow"] ||
        [state.upstreamURL.lastPathComponent isEqualToString:@"cut-middle"]) {
        const uint8_t *received = data.bytes;
        for (NSUInteger i = 0; i < data.length; i++) {
            assert(received[i] == (uint8_t)((64 + self.delivered + i) % 251));
        }
    }
    self.delivered += data.length;
    completion(YES);
}
- (void)cancelConnection:(VXTrailerConnectionState *)state {
    [super cancelConnection:state];
    dispatch_semaphore_signal(self.done);
}
@end

static void VXCheckFixture(NSString *name, NSUInteger delivered, unsigned expectedRequests) {
    atomic_store(&fixtureRequests, 0);
    fixtureBegan = dispatch_semaphore_create(0);
    VXFixtureOwner *owner = [[VXFixtureOwner alloc] initPrivate];
    owner.done = dispatch_semaphore_create(0);
    NSMutableArray<NSString *> *reports = [NSMutableArray array];
    [owner observeTransfers:^(NSString *summary) {
        assert(![summary containsString:@"fixture"] && ![summary containsString:@"vxwindow"]);
        [reports addObject:summary];
    }];
    [owner.session invalidateAndCancel];
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.protocolClasses = @[[VXFixtureProtocol class]];
    cfg.URLCache = nil;
    owner.session = [NSURLSession sessionWithConfiguration:cfg];
    VXTrailerConnectionState *state = [[VXTrailerConnectionState alloc] init];
    state.leaseID = 5;
    state.connectionID = 1;
    state.upstreamURL = [NSURL URLWithString:[@"vxwindow://fixture.invalid/" stringByAppendingString:name]];
    state.requestUserAgent = @"fixture";
    state.fileLength = 200;
    state.rangeEnd = 127;
    state.promisedLength = 64;
    if ([name isEqualToString:@"slow"] || [name isEqualToString:@"cut-middle"]) {
        state.fileLength = delivered + 64;
        state.rangeEnd = state.fileLength - 1;
        state.promisedLength = delivered;
    }
    dispatch_sync(owner.queue, ^{
        VXTrailerLeaseState *lease = [[VXTrailerLeaseState alloc] init];
        lease.leaseID = state.leaseID;
        lease.accepting = YES;
        lease.connections[@(state.connectionID)] = state;
        owner.leases[@(lease.leaseID)] = lease;
        [owner streamWindowsForConnection:state position:64 sent:0];
    });
    if ([name isEqualToString:@"cancel"]) {
        assert(dispatch_semaphore_wait(fixtureBegan, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
        dispatch_sync(owner.queue, ^{
            [owner stopLeaseOnQueue:state.leaseID state:owner.leases[@(state.leaseID)]];
        });
    }
    // The production timeout is eight seconds. Every refusal must happen well before that.
    if (dispatch_semaphore_wait(owner.done, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC))) {
        fprintf(stderr, "Timeout in fixture %s\n", name.UTF8String);
        abort();
    }
    dispatch_sync(owner.queue, ^{
        assert(state.windowTask == nil && owner.delivered == delivered);
        assert(owner.leases[@(state.leaseID)].connections.count == 0);
        assert(atomic_load(&fixtureRequests) == expectedRequests);
        if ([name isEqualToString:@"cut-middle"]) {
            assert(reports.count == 1);
            assert([reports.firstObject containsString:@"complete leg=video served=3145728/3145728"]);
            assert([reports.firstObject containsString:@"retries=1"]);
        } else if ([name isEqualToString:@"short"]) {
            assert(reports.count == 1);
            assert([reports.firstObject containsString:@"failed leg=video served=0/64"]);
            assert([reports.firstObject containsString:@"retries=2 status=200 error=0"]);
        } else if ([name isEqualToString:@"cancel"]) {
            assert(reports.count == 0);
        } else if ([name isEqualToString:@"forbidden"]) {
            assert(reports.count == 1 && [reports.firstObject containsString:@"retries=0 status=403"]);
        }
    });
    [owner.session invalidateAndCancel];
}

int main(void) {
    @autoreleasepool {
        VXCheckFixture(@"declared", 0, 1);
        VXCheckFixture(@"overflow", 0, 1);
        VXCheckFixture(@"cut-middle", 3 * 1024 * 1024, 4);
        VXCheckFixture(@"short", 0, 3);
        VXCheckFixture(@"wrong-offset", 0, 1);
        VXCheckFixture(@"forbidden", 0, 1);
        VXCheckFixture(@"cancel", 0, 1);
        VXCheckFixture(@"exact", 64, 1);
        VXCheckFixture(@"partial", 64, 2);
        VXCheckFixture(@"timeout", 64, 2);
        VXCheckFixture(@"busy", 64, 2);
        VXCheckFixture(@"slow", 2097152, 5);
        puts("Bounded trailer data, cancellation, partial reads and transient retry passed");
    }
    return 0;
}
