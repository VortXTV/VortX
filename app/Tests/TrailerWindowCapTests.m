
// Appended to VXTrailerNetworkOwner.m by scripts/test-apple-trailer-window-cap.sh.
// No live listener, socket or HTTP scheme. Exercise the actual URLSession delegate
// and owner retry path using a protocol installed on this fixture session alone.
#include <assert.h>
#include <stdatomic.h>

static atomic_uint fixtureRequests;
static dispatch_semaphore_t fixtureBegan;

static NSUInteger VXFixtureLength(NSString *name) {
    if ([name isEqualToString:@"track-audio"]) return 2817735;
    if ([name isEqualToString:@"track-audio-short"]) return 719737;
    if ([name isEqualToString:@"track-audio-cut"]) return 1267233;
    if ([name isEqualToString:@"track-audio-clipped"]) return 21 * 32768 + 911;
    if ([name isEqualToString:@"track-video"] || [name isEqualToString:@"track-cut"]) return 35823579;
    return 2097189;
}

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
    if ([name hasPrefix:@"track-"]) {
        // A normal full-range press keeps the supplied route (including its escaping)
        // unchanged and must not make a fresh URL for every MiB.
        assert([self.request.URL.query isEqualToString:@"clip=A%2FB%2BC&language=en"]);
        if ([name isEqualToString:@"track-redirect"]) {
            NSURL *other = [NSURL URLWithString:@"vxwindow://other.invalid/not-registered"];
            NSHTTPURLResponse *redirect = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:302
                HTTPVersion:@"HTTP/1.1" headerFields:@{@"Location": other.absoluteString}];
            [self.client URLProtocol:self wasRedirectedToRequest:[NSURLRequest requestWithURL:other] redirectResponse:redirect];
            return;
        }
        BOOL audio = [name hasPrefix:@"track-audio"];
        BOOL cut = [name isEqualToString:@"track-cut"] || [name isEqualToString:@"track-audio-cut"];
        BOOL refused = [name isEqualToString:@"track-denied"];
        BOOL overrun = [name isEqualToString:@"track-overrun"];
        BOOL mistargeted = [name isEqualToString:@"track-wrong"];
        BOOL clipped = [name isEqualToString:@"track-clipped"] || [name isEqualToString:@"track-audio-clipped"];
        BOOL tiny = [name isEqualToString:@"track-tiny"] || [name isEqualToString:@"track-audio-tiny"];
        NSUInteger fragment = audio ? 32768 : 65536;
        NSUInteger size = VXFixtureLength(name);
        NSUInteger interrupted = audio ? 3 * 16384 : 1048576;
        NSUInteger first = clipped ? (attempt - 1) * fragment : (cut && attempt == 2 ? interrupted : 0);
        NSUInteger limit = clipped ? MIN(first + fragment, size) : tiny ? 1 : size;
        NSString *range = [NSString stringWithFormat:@"bytes=%lu-%lu", (unsigned long)first, (unsigned long)size-1];
        assert([[self.request valueForHTTPHeaderField:@"Range"] isEqualToString:range]);
        NSMutableDictionary *fields = [@{@"Content-Type": audio ? @"audio/mp4" : @"video/mp4",
                                           @"Content-Length": @(limit-first).stringValue} mutableCopy];
        BOOL partial = !audio || first || limit < size;
        if (partial) {
            fields[@"Content-Range"] = [NSString stringWithFormat:@"bytes %lu-%lu/%lu",
                                         (unsigned long)(mistargeted ? 33 : first),
                                         (unsigned long)limit-1, (unsigned long)size];
        }
        NSHTTPURLResponse *head = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
            statusCode:refused ? 403 : (partial ? 206 : 200) HTTPVersion:@"HTTP/1.1" headerFields:fields];
        [self.client URLProtocol:self didReceiveResponse:head cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        if (refused || mistargeted) return;
        if ([name isEqualToString:@"track-cancel"]) { dispatch_semaphore_signal(fixtureBegan); return; }
        NSUInteger end = cut && attempt == 1 ? interrupted + 413 : limit;
        for (NSUInteger i = first; i < end;) {
            @autoreleasepool {
                NSUInteger count = MIN(end - i, 98317);
                NSMutableData *piece = [NSMutableData dataWithLength:count];
                uint8_t *data = piece.mutableBytes;
                for (NSUInteger j = 0; j < count; j++) data[j] = (uint8_t)((i+j) % 251);
                [self.client URLProtocol:self didLoadData:piece];
                i += count;
            }
        }
        if (overrun) {
            [self.client URLProtocol:self didLoadData:[NSMutableData dataWithLength:1]];
            return;
        }
        [self.client URLProtocolDidFinishLoading:self];
        return;
    }
    BOOL audioSeek = [name isEqualToString:@"audio-seek"];
    if (audioSeek || [name isEqualToString:@"slow"]) {
        if (!audioSeek && attempt == 1) {
            assert([self.request.URL.query isEqualToString:@"range=64-1048639"]);
            [self.client URLProtocol:self didFailWithError:[NSError errorWithDomain:NSURLErrorDomain
                code:NSURLErrorTimedOut userInfo:nil]];
            return;
        }
        // Audio seeks use small probes from the outset. A timed-out video leg
        // halves a one MiB request and holds that size for subsequent windows.
        NSUInteger bytes = (audioSeek ? 64 : 512) * 1024;
        NSUInteger first = 64 + (attempt - (audioSeek ? 1 : 2)) * bytes;
        NSString *range = [NSString stringWithFormat:@"range=%lu-%lu", (unsigned long)first, (unsigned long)(first + bytes - 1)];
        assert([self.request.URL.query isEqualToString:range]);
        NSHTTPURLResponse *part = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL statusCode:200
            HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": audioSeek ? @"audio/mp4" : @"video/mp4"}];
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
@property(nonatomic, assign) NSUInteger lastTaskID;
@property(nonatomic, copy) void (^pendingWrite)(BOOL);
@end
@implementation VXFixtureOwner
- (void)windowResponse:(NSData *)data status:(NSInteger)status errorCode:(NSInteger)errorCode
             retryable:(BOOL)retryable taskID:(NSUInteger)taskID leaseID:(uint64_t)leaseID
          connectionID:(uint64_t)connectionID {
    // Each new URLSession would start at task 1 again.
    if ([self.leases[@(leaseID)].connections[@(connectionID)].upstreamURL.lastPathComponent isEqualToString:@"track-clipped"]) {
        assert(taskID > self.lastTaskID);
        self.lastTaskID = taskID;
    }
    [super windowResponse:data status:status errorCode:errorCode retryable:retryable taskID:taskID
                  leaseID:leaseID connectionID:connectionID];
}
- (void)sendData:(NSData *)data connection:(VXTrailerConnectionState *)state
      completion:(void (^)(BOOL))completion {
    if ([state.upstreamURL.lastPathComponent isEqualToString:@"audio-seek"] ||
        [state.upstreamURL.lastPathComponent isEqualToString:@"slow"] ||
        [state.upstreamURL.lastPathComponent isEqualToString:@"cut-middle"]) {
        const uint8_t *received = data.bytes;
        for (NSUInteger i = 0; i < data.length; i++) {
            assert(received[i] == (uint8_t)((64 + self.delivered + i) % 251));
        }
    }
    if ([state.upstreamURL.lastPathComponent hasPrefix:@"track-"]) {
        // Sending the first quarter MiB as one block held back 16 seconds of 128 kbps audio.
        BOOL audio = [state.mime isEqualToString:@"audio/mp4"];
        assert(data.length > 0 && data.length <= (audio ? 16 : 256) * 1024);
        const uint8_t *bytes = data.bytes;
        for (NSUInteger i = 0; i < data.length; i++) assert(bytes[i] == (self.delivered + i) % 251);
    }
    self.delivered += data.length;
    if ([state.upstreamURL.lastPathComponent hasPrefix:@"track-pause"] && self.delivered == data.length) {
        assert(!self.pendingWrite);
        self.pendingWrite = completion;
        dispatch_semaphore_signal(fixtureBegan);
        return;
    }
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
    if ([name isEqualToString:@"audio-seek"] || [name isEqualToString:@"slow"] || [name isEqualToString:@"cut-middle"]) {
        if ([name isEqualToString:@"audio-seek"]) state.mime = @"audio/mp4";
        state.fileLength = delivered + 64;
        state.rangeEnd = state.fileLength - 1;
        state.promisedLength = delivered;
    }
    BOOL track = [name hasPrefix:@"track-"];
    if (track) {
        state.upstreamURL = [NSURL URLWithString:[state.upstreamURL.absoluteString stringByAppendingString:@"?clip=A%2FB%2BC&language=en"]];
        state.fileLength = VXFixtureLength(name);
        state.rangeEnd = state.fileLength - 1;
        state.promisedLength = state.fileLength;
        state.mime = [name hasPrefix:@"track-audio"] ? @"audio/mp4" : @"video/mp4";
    }
    dispatch_sync(owner.queue, ^{
        VXTrailerLeaseState *lease = [[VXTrailerLeaseState alloc] init];
        lease.leaseID = state.leaseID;
        lease.accepting = YES;
        lease.connections[@(state.connectionID)] = state;
        owner.leases[@(lease.leaseID)] = lease;
        [owner streamWindowsForConnection:state position:track ? 0 : 64 sent:0];
    });
    if ([name hasPrefix:@"track-pause"]) {
        assert(dispatch_semaphore_wait(fixtureBegan, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
        BOOL abandon = [name isEqualToString:@"track-pause-cancel"];
        // Hold the first decoder send past the old 15 second cutoff.
        [NSThread sleepForTimeInterval:abandon ? 0.6 : 15.5];
        dispatch_sync(owner.queue, ^{
            assert(owner.pendingWrite && state.bytesSent == 0 && reports.count == 0);
            assert(state.windowTask && state.windowTask.state == NSURLSessionTaskStateSuspended);
            if (abandon) [owner stopLeaseOnQueue:state.leaseID state:owner.leases[@(state.leaseID)]];
            owner.pendingWrite(YES);
            owner.pendingWrite = nil;
            assert(state.bytesSent == (abandon ? 0 : 256 * 1024));
        });
    }
    if ([name isEqualToString:@"cancel"] || [name isEqualToString:@"track-cancel"]) {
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
        if ([name isEqualToString:@"track-overrun"]) {
            assert(owner.delivered > 0 && owner.delivered < state.fileLength);
            assert(reports.count == 1 && [reports.firstObject containsString:@"failed"]);
        } else {
            assert(state.windowTask == nil && owner.delivered == delivered);
        }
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
    if ([name isEqualToString:@"track-denied"]) {
        // MPV reopens the same denied leg. A sibling route still works.
        for (NSUInteger index = 2; index <= 3; ++index) {
            dispatch_sync(owner.queue, ^{
                VXTrailerConnectionState *retry = [[VXTrailerConnectionState alloc] init];
                retry.connectionID = index;
                retry.leaseID = state.leaseID;
                retry.requestUserAgent = state.requestUserAgent;
                retry.upstreamURL = index == 2 ? state.upstreamURL :
                    [NSURL URLWithString:@"vxwindow://fixture.invalid/track-audio?clip=A%2FB%2BC&language=en"];
                retry.fileLength = index == 2 ? state.fileLength : VXFixtureLength(@"track-audio");
                retry.rangeEnd = retry.fileLength - 1;
                retry.promisedLength = retry.fileLength;
                retry.mime = index == 2 ? state.mime : @"audio/mp4";
                owner.leases[@(state.leaseID)].connections[@(index)] = retry;
                [owner streamWindowsForConnection:retry position:0 sent:0];
            });
            assert(dispatch_semaphore_wait(owner.done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
            assert(atomic_load(&fixtureRequests) == index - 1);
            assert(owner.delivered == (index == 2 ? 0 : VXFixtureLength(@"track-audio")));
        }
    }
    [owner.session invalidateAndCancel];
}

int main(void) {
    @autoreleasepool {
        VXCheckFixture(@"track-redirect", 0, 1);
        VXCheckFixture(@"track-pause-cancel", 256 * 1024, 1);
        VXCheckFixture(@"track-clipped", 2097189, 33);
        VXCheckFixture(@"track-tiny", 0, 1);
        VXCheckFixture(@"track-pause", 2097189, 1);
        VXCheckFixture(@"track-video", 35823579, 1);
        VXCheckFixture(@"track-audio", 2817735, 1);
        VXCheckFixture(@"track-audio-short", 719737, 1);
        VXCheckFixture(@"track-audio-clipped", 21 * 32768 + 911, 22);
        VXCheckFixture(@"track-audio-tiny", 0, 1);
        VXCheckFixture(@"audio-seek", 3 * 64 * 1024, 3);
        VXCheckFixture(@"track-audio-cut", 1267233, 2);
        VXCheckFixture(@"track-cut", 35823579, 2);
        VXCheckFixture(@"track-wrong", 0, 1);
        VXCheckFixture(@"track-denied", 0, 1);
        VXCheckFixture(@"track-overrun", 0, 1);
        VXCheckFixture(@"track-cancel", 0, 1);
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
