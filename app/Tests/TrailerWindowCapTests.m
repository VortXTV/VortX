
// Appended to VXTrailerNetworkOwner.m by scripts/test-apple-trailer-window-cap.sh.
// No live listener or socket. The session-local protocol intercepts every request,
// including the synthetic HTTPS redirects, before any network access.
#include <assert.h>
#include <stdatomic.h>

static atomic_uint fixtureRequests;
static dispatch_semaphore_t fixtureBegan;

static NSUInteger VXFixtureLength(NSString *name) {
    if ([name isEqualToString:@"provider-trickle"]) return 1048576;
    if ([name isEqualToString:@"provider-unframed"]) return 61439;
    if ([name hasPrefix:@"provider-audio"]) return 602095;
    if ([name isEqualToString:@"provider-video"] || [name isEqualToString:@"provider-denied"] ||
        [name hasPrefix:@"provider-refresh"]) return 35823579;
    if ([name isEqualToString:@"track-audio"]) return 2817735;
    if ([name isEqualToString:@"track-audio-short"]) return 719737;
    if ([name isEqualToString:@"track-audio-cut"]) return 1267233;
    if ([name isEqualToString:@"track-audio-clipped"]) return 21 * 32768 + 911;
    if ([name isEqualToString:@"track-video"] || [name isEqualToString:@"track-cut"]) return 35823579;
    return 2097189;
}

static NSString *VXFixtureQuery(NSString *name, BOOL redirected) {
    // Rebuilding NSURLQueryItems would change the escapes and repeated fields.
    return [NSString stringWithFormat:@"id=%@&itag=%d&clen=%lu&sig=%@&v=1&v=2&&raw=%%26%%3d%%2f%%2B+",
        name, [name hasPrefix:@"provider-audio"] ? 140 : 137, (unsigned long)VXFixtureLength(name),
        redirected ? @"new%2Ftoken%3d" : @"old%2ftoken%3D"];
}

static NSString *VXFixtureName(NSURL *url) {
    return [url.scheme isEqualToString:@"https"] ?
        [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems.firstObject.value :
        url.lastPathComponent;
}

@interface VXFixtureProtocol : NSURLProtocol
@end
@implementation VXFixtureProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request { return YES; }
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)stopLoading {}
// Two legs share one request counter, so read the interval from the address instead.
- (void)loadPair:(NSString *)name {
    NSURL *url = self.request.URL;
    assert([url.query hasPrefix:VXFixtureQuery(name, NO)]);
    NSArray<NSString *> *bounds = [[url.query componentsSeparatedByString:@"&range="].lastObject componentsSeparatedByString:@"-"];
    NSUInteger first = (NSUInteger)bounds.firstObject.integerValue, last = (NSUInteger)bounds.lastObject.integerValue;
    BOOL renewed = [name hasSuffix:@"-new"];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:renewed ? 200 : 403
        HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"application/octet-stream",
                                                @"Content-Length": renewed ? @(last - first + 1).stringValue : @"0"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    if (!renewed) return;
    NSMutableData *piece = [NSMutableData dataWithLength:last - first + 1];
    for (NSUInteger j = 0; j < piece.length; j++) ((uint8_t *)piece.mutableBytes)[j] = (uint8_t)((first + j) % 251);
    [self.client URLProtocol:self didLoadData:piece];
    [self.client URLProtocolDidFinishLoading:self];
}
- (void)loadProvider:(NSString *)name attempt:(unsigned)attempt {
    NSURL *url = self.request.URL;
    BOOL audio = [name hasPrefix:@"provider-audio"];
    BOOL redirected = [url.host isEqualToString:@"edge.googlevideo.com"];
    BOOL redirect = [name hasPrefix:@"provider-audio-redirect"];
    BOOL trickle = [name isEqualToString:@"provider-trickle"];
    BOOL restricted = [name isEqualToString:@"provider-restricted"];
    BOOL seek = [name isEqualToString:@"provider-seek"];
    BOOL video = [name isEqualToString:@"provider-video"];
    BOOL renewed = [name hasSuffix:@"-new"];
    BOOL worn = [name hasPrefix:@"provider-refresh-worn"];
    BOOL denied = worn ? attempt >= 14 : attempt == 14 &&
        ([name isEqualToString:@"provider-denied"] || ([name hasPrefix:@"provider-refresh"] && !renewed));
    BOOL unframed = [name hasPrefix:@"provider-unframed"];
    BOOL paused = [name hasSuffix:@"-hold"];
    NSUInteger size = VXFixtureLength(name);
    NSUInteger window = 1048576;
    NSUInteger first = seek ? 13647 : (attempt - 1) * window;
    NSUInteger next = MIN(size, first + window);
    if (seek) next = first + 98765;
    if (redirect) { first = 0; next = size; }
    if (trickle && attempt > 1) {
        first = (attempt - 2) * window / 2;
        next = first + window / 2;
    }
    if (video && attempt >= 15) {
        first -= window;
        next = MIN(size, first + window);
        if (attempt == 15) first += 65536;
    }
    // The replacement address must carry on at the byte where the first one was refused.
    if (renewed) {
        first = (worn ? 13 : attempt - 2) * window;
        next = MIN(size, first + window);
    }
    assert([url.host isEqualToString:@"source.googlevideo.com"] || (redirect && redirected));
    assert([url.path isEqualToString:@"/videoplayback"]);
    assert(![self.request valueForHTTPHeaderField:@"Range"]);
    assert([[self.request valueForHTTPHeaderField:@"Accept-Encoding"] isEqualToString:@"identity"]);
    assert(![self.request valueForHTTPHeaderField:@"Authorization"]);
    assert(![self.request valueForHTTPHeaderField:@"Cookie"]);
    assert(![self.request valueForHTTPHeaderField:@"Referer"]);
    assert(![self.request valueForHTTPHeaderField:@"X-Private"]);
    NSString *query = [NSString stringWithFormat:@"%@&range=%lu-%lu", VXFixtureQuery(name, redirected),
        (unsigned long)first, (unsigned long)next - 1];
    assert([url.query isEqualToString:query]);
    if (redirect && (!redirected || [name hasSuffix:@"-loop"])) {
        NSString *host = redirected ? @"source.googlevideo.com" : @"edge.googlevideo.com";
        NSString *destination = [NSString stringWithFormat:@"https://%@/videoplayback?%@", host, VXFixtureQuery(name, !redirected)];
        if ([name hasSuffix:@"-different"]) {
            destination = [destination stringByReplacingOccurrencesOfString:@"itag=140" withString:@"itag=141"];
        }
        if ([name hasSuffix:@"-outside"]) {
            destination = [destination stringByReplacingOccurrencesOfString:host withString:@"edge.googlevideo.com.invalid"];
        }
        if ([name hasSuffix:@"-offset"]) destination = [destination stringByAppendingString:@"&range=10-100"];
        NSURL *target = [NSURL URLWithString:destination];
        NSMutableURLRequest *proposed = [NSMutableURLRequest requestWithURL:target];
        for (NSString *field in @[@"Authorization", @"Cookie", @"Referer", @"X-Private"]) {
            [proposed setValue:@"must-not-forward" forHTTPHeaderField:field];
        }
        NSHTTPURLResponse *found = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:302
            HTTPVersion:@"HTTP/1.1" headerFields:@{@"Location":target.absoluteString}];
        [self.client URLProtocol:self wasRedirectedToRequest:proposed redirectResponse:found];
        return;
    }
    NSMutableDictionary *headers = [@{@"Content-Type": audio ? @"audio/mp4" : @"video/mp4"} mutableCopy];
    if (!unframed) headers[@"Content-Length"] = @(next - first).stringValue;
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:denied ? 403 : restricted ? 451 : 200
        HTTPVersion:@"HTTP/1.1" headerFields:headers];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    if (denied || restricted) return;
    if (trickle && attempt == 1) {
        // Keep URLSession active but never supply a complete output block.
        for (NSUInteger second = 0; second <= 6; second += 3) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, second * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
                [self.client URLProtocol:self didLoadData:[NSMutableData dataWithLength:1]];
            });
        }
        return;
    }
    // Cut a framed window after one acknowledged block plus an incomplete prefix.
    NSUInteger count = video && attempt == 14 ? 65536 + 413 : next - first;
    if (paused) count = audio ? 16384 : 65536;
    NSMutableData *piece = [NSMutableData dataWithLength:count];
    uint8_t *bytes = piece.mutableBytes;
    for (NSUInteger j = 0; j < count; j++) bytes[j] = (uint8_t)((first + j) % 251);
    [self.client URLProtocol:self didLoadData:piece];
    if (paused) return; // No EOF or second block until the test observes delivery and cancels.
    if ([name isEqualToString:@"provider-unframed-overrun"]) {
        [self.client URLProtocol:self didLoadData:[NSMutableData dataWithLength:1]];
        return;
    }
    [self.client URLProtocolDidFinishLoading:self];
}
- (void)startLoading {
    unsigned attempt = atomic_fetch_add(&fixtureRequests, 1) + 1;
    NSString *name = VXFixtureName(self.request.URL);
    assert([[self.request valueForHTTPHeaderField:@"User-Agent"] isEqualToString:
        [name hasSuffix:@"-new"] ? @"fixture-new" : @"fixture"]);
    if ([name hasPrefix:@"provider-pair"] || [name hasPrefix:@"provider-audio-pair"]) {
        [self loadPair:name];
        return;
    }
    if ([name hasPrefix:@"provider-"]) {
        [self loadProvider:name attempt:attempt];
        return;
    }
    assert([self.request.URL.scheme isEqualToString:@"vxwindow"]);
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
    NSString *name = VXFixtureName(state.upstreamURL);
    if ([name hasPrefix:@"provider-"]) {
        assert(data.length > 0 && data.length <= ([name hasPrefix:@"provider-audio"] ? 16384 : 65536));
        // Several connections can deliver at once, so check each against its own position.
        NSUInteger start = state.rangeStart;
        if (![name containsString:@"pair"]) assert(start == ([name isEqualToString:@"provider-seek"] ? 13647 : 0) + self.delivered);
        const uint8_t *bytes = data.bytes;
        for (NSUInteger i = 0; i < data.length; i++) assert(bytes[i] == (start + i) % 251);
    }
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
    if ([name hasSuffix:@"-hold"]) dispatch_semaphore_signal(fixtureBegan);
    if (([name hasPrefix:@"track-pause"] || [name isEqualToString:@"provider-pause"]) && self.delivered == data.length) {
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

// A second player answer signs a new id for the same track.
static NSString *VXRenewedURL(NSString *refused) {
    return [refused stringByReplacingOccurrencesOfString:@"&itag=" withString:@"-new&itag="];
}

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
    BOOL refreshed = [name hasPrefix:@"provider-refresh"];
    BOOL drained = [name hasSuffix:@"-drained"], closed = [name hasSuffix:@"-closed"];
    BOOL abandoned = drained || closed || [name hasSuffix:@"-stopped"];
    __block NSUInteger refreshes = 0;
    __block BOOL refreshCancelled = NO;
    if (refreshed || [name isEqualToString:@"provider-denied"]) {
        [owner refreshRefusedURLs:^dispatch_block_t(NSString *refused, VXTrailerRefreshReply reply) {
            refreshes++;
            NSString *renewed = VXRenewedURL(refused);
            if ([name hasSuffix:@"-length"]) {
                renewed = [renewed stringByReplacingOccurrencesOfString:@"clen=35823579" withString:@"clen=35823580"];
            }
            if (abandoned) dispatch_semaphore_signal(fixtureBegan);
            else if (refreshed) reply(@{refused: renewed}, @"fixture-new", 3);
            else reply(@{}, nil, 6);
            return ^{ refreshCancelled = YES; };
        }];
    }
    [owner.session invalidateAndCancel];
    NSURLSessionConfiguration *cfg = owner.session.configuration;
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
    BOOL provider = [name hasPrefix:@"provider-"];
    NSUInteger start = track || provider ? 0 : 64;
    if (provider) {
        state.upstreamURL = [NSURL URLWithString:[NSString stringWithFormat:
            @"https://source.googlevideo.com/videoplayback?%@&r%%61nge=72-99&range=1-2", VXFixtureQuery(name, NO)]];
        state.fileLength = VXFixtureLength(name);
        state.rangeEnd = state.fileLength - 1;
        if ([name isEqualToString:@"provider-seek"]) {
            start = 13647;
            state.rangeEnd = start + 98765 - 1;
        }
        state.promisedLength = state.rangeEnd - start + 1;
        state.mime = [name hasPrefix:@"provider-audio"] ? @"audio/mp4" : @"video/mp4";
        assert(!cfg.HTTPShouldSetCookies && !cfg.HTTPCookieStorage && !cfg.URLCredentialStorage);
    }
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
        lease.userAgentsByURL[state.upstreamURL.absoluteString] = @"fixture";
        owner.leases[@(lease.leaseID)] = lease;
        [owner streamWindowsForConnection:state position:start sent:0];
    });
    if ([name hasPrefix:@"track-pause"] || [name isEqualToString:@"provider-pause"]) {
        assert(dispatch_semaphore_wait(fixtureBegan, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
        BOOL abandon = [name isEqualToString:@"track-pause-cancel"];
        // Hold the decoder past the network progress deadline and old 15 second cutoff.
        [NSThread sleepForTimeInterval:abandon ? 0.6 : provider ? VXTrailerWindowTimeout + 0.5 : 15.5];
        dispatch_sync(owner.queue, ^{
            assert(owner.pendingWrite && state.bytesSent == 0 && reports.count == 0);
            assert(state.windowTask && state.windowTask.state == NSURLSessionTaskStateSuspended);
            if (abandon) [owner stopLeaseOnQueue:state.leaseID state:owner.leases[@(state.leaseID)]];
            owner.pendingWrite(YES);
            owner.pendingWrite = nil;
            assert(state.bytesSent == (abandon ? 0 : provider ? 65536 : 256 * 1024));
        });
    }
    if ([name isEqualToString:@"cancel"] || [name isEqualToString:@"track-cancel"] || [name hasSuffix:@"-hold"]) {
        assert(dispatch_semaphore_wait(fixtureBegan, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
        dispatch_sync(owner.queue, ^{
            [owner stopLeaseOnQueue:state.leaseID state:owner.leases[@(state.leaseID)]];
        });
    }
    if (abandoned) {
        assert(dispatch_semaphore_wait(fixtureBegan, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC)) == 0);
        dispatch_sync(owner.queue, ^{
            VXTrailerLeaseState *lease = owner.leases[@(state.leaseID)];
            assert(reports.count == 0 && lease.connections.count == 1);
            lease.readyDelivered = YES;
            if (closed) [owner cancelConnection:state];
            else if (drained) [owner drainLeaseOnQueue:state.leaseID state:lease];
            else [owner stopLeaseOnQueue:state.leaseID state:lease];
            assert(refreshCancelled && !lease.refreshing && !owner.leases[@(state.leaseID)] == !closed);
            assert(reports.count == (drained ? 1 : 0));
        });
    }
    // The production timeout is eight seconds. Every refusal must happen well before that.
    NSUInteger waitSeconds = [name isEqualToString:@"provider-trickle"] ? 11 : 4;
    if (dispatch_semaphore_wait(owner.done, dispatch_time(DISPATCH_TIME_NOW, waitSeconds * NSEC_PER_SEC))) {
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
        if ([name isEqualToString:@"provider-trickle"]) {
            assert([reports.firstObject containsString:@"complete leg=video served=1048576/1048576"]);
            assert([reports.firstObject containsString:@"retries=1"]);
        } else if ([name isEqualToString:@"provider-restricted"] || [name hasPrefix:@"provider-audio-redirect-"]) {
            assert(reports.count == 1 && [reports.firstObject containsString:@"retries=0"]);
            assert([owner.leases[@(state.leaseID)].unavailableTracks containsObject:state.upstreamURL.absoluteString]);
        } else if ([name isEqualToString:@"provider-denied"] || [name isEqualToString:@"provider-refresh-length"]) {
            // Nothing usable came back. The refusal stays terminal for this lease.
            assert(refreshes == 1 && reports.count == 2);
            assert([reports.firstObject isEqualToString:refreshed ? @"proxy refresh exhausted leg=video rolls=3" :
                @"proxy refresh exhausted leg=video rolls=6"]);
            assert([reports.lastObject containsString:@"served=13631488/35823579"]);
            assert([reports.lastObject containsString:@"retries=0 status=403"]);
            assert([owner.leases[@(state.leaseID)].unavailableTracks containsObject:state.upstreamURL.absoluteString]);
        } else if ([name isEqualToString:@"provider-refresh"]) {
            assert(refreshes == 1 && reports.count == 2);
            assert([reports.firstObject hasPrefix:@"proxy refreshed leg=video at=13631488 status=403 rolls=3 ms="]);
            assert([reports.lastObject containsString:@"complete leg=video served=35823579/35823579"]);
            assert(owner.leases[@(state.leaseID)].unavailableTracks.count == 0);
        } else if ([name isEqualToString:@"provider-refresh-worn"]) {
            // Every answer was limited. Two lookups are enough for one lease.
            assert(refreshes == 2 && reports.count == 3);
            assert([reports.lastObject containsString:@"served=13631488/35823579"]);
        } else if ([name isEqualToString:@"provider-video"]) {
            assert(reports.count == 1 && [reports.firstObject containsString:@"complete leg=video served=35823579/35823579"]);
            assert([reports.firstObject containsString:@"retries=1"]);
        } else if ([name hasSuffix:@"-hold"]) {
            assert(reports.count == 0 && state.trackSession == nil);
        } else if ([name isEqualToString:@"cut-middle"]) {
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

// Both legs of one player answer are refused together. They share one refresh, and
// a leg that is refused only later takes the address that refresh already found.
static void VXCheckSharedRefresh(void) {
    atomic_store(&fixtureRequests, 0);
    VXFixtureOwner *owner = [[VXFixtureOwner alloc] initPrivate];
    owner.done = dispatch_semaphore_create(0);
    NSMutableArray<NSString *> *reports = [NSMutableArray array];
    [owner observeTransfers:^(NSString *summary) { [reports addObject:summary]; }];
    NSURLSessionConfiguration *cfg = owner.session.configuration;
    cfg.protocolClasses = @[[VXFixtureProtocol class]];
    owner.session = [NSURLSession sessionWithConfiguration:cfg];
    NSArray<NSString *> *names = @[@"provider-pair", @"provider-audio-pair"];
    NSMutableDictionary<NSString *, NSString *> *renewed = [NSMutableDictionary dictionary];
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    for (NSString *name in names) {
        NSString *url = [NSString stringWithFormat:@"https://source.googlevideo.com/videoplayback?%@", VXFixtureQuery(name, NO)];
        [urls addObject:[NSURL URLWithString:url]];
        renewed[url] = VXRenewedURL(url);
    }
    __block NSUInteger refreshes = 0;
    [owner refreshRefusedURLs:^dispatch_block_t(NSString *refused, VXTrailerRefreshReply reply) {
        refreshes++;
        assert(renewed[refused]);
        // Leave time for the second leg to be refused while this refresh is still open.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2), dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            reply(renewed, @"fixture-new", 1);
        });
        return nil;
    }];
    void (^open)(NSUInteger, uint64_t) = ^(NSUInteger leg, uint64_t identifier) {
        dispatch_sync(owner.queue, ^{
            VXTrailerLeaseState *lease = owner.leases[@5];
            if (!lease) {
                lease = [[VXTrailerLeaseState alloc] init];
                lease.leaseID = 5;
                lease.accepting = YES;
                for (NSURL *url in urls) lease.userAgentsByURL[url.absoluteString] = @"fixture";
                owner.leases[@5] = lease;
            }
            VXTrailerConnectionState *state = [[VXTrailerConnectionState alloc] init];
            state.leaseID = 5;
            state.connectionID = identifier;
            state.upstreamURL = urls[leg];
            state.requestUserAgent = @"fixture";
            state.mime = leg ? @"audio/mp4" : @"video/mp4";
            state.fileLength = VXFixtureLength(names[leg]);
            state.rangeEnd = state.fileLength - 1;
            state.promisedLength = state.fileLength;
            lease.connections[@(identifier)] = state;
            [owner streamWindowsForConnection:state position:0 sent:0];
        });
    };
    open(0, 1);
    open(1, 2);
    for (int leg = 0; leg < 2; leg++) {
        assert(dispatch_semaphore_wait(owner.done, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC)) == 0);
    }
    open(1, 3);
    assert(dispatch_semaphore_wait(owner.done, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC)) == 0);
    dispatch_sync(owner.queue, ^{
        assert(refreshes == 1 && reports.count == 4 && [reports.firstObject hasPrefix:@"proxy refreshed leg="]);
        for (NSUInteger i = 1; i < 4; i++) assert([reports[i] hasPrefix:@"proxy complete"]);
        assert(owner.delivered == VXFixtureLength(names[0]) + 2 * VXFixtureLength(names[1]));
        // Three refusals, three video windows and two audio reads.
        assert(atomic_load(&fixtureRequests) == 8);
    });
    [owner.session invalidateAndCancel];
}

int main(void) {
    @autoreleasepool {
        for (NSString *bad in @[@"http://a.googlevideo.com", @"https://googlevideo.com.invalid",
                                @"https://badgooglevideo.com", @"https://u:p@a.googlevideo.com",
                                @"https://a.googlevideo.com:8443", @"https://a.googlevideo.com/#fragment"]) {
            assert(!VXTrailerMediaURL([NSURL URLWithString:bad]));
        }
        NSURL *signedURL = [NSURL URLWithString:@"https://a.googlevideo.com/videoplayback?sparams=id%2Crange&range=1-2"];
        assert([VXTrailerWindowURL(signedURL, @"1-2", NO) isEqual:signedURL]);
        assert(!VXTrailerWindowURL(signedURL, @"1-3", NO));
        VXCheckFixture(@"provider-video", 35823579, 36);
        VXCheckFixture(@"provider-audio-redirect", 602095, 2);
        VXCheckFixture(@"provider-audio-redirect-outside", 0, 1);
        VXCheckFixture(@"provider-audio-redirect-different", 0, 1);
        VXCheckFixture(@"provider-audio-redirect-offset", 0, 1);
        VXCheckFixture(@"provider-audio-redirect-loop", 0, 4);
        VXCheckFixture(@"provider-restricted", 0, 1);
        VXCheckFixture(@"provider-trickle", 1048576, 3);
        VXCheckFixture(@"provider-video-hold", 65536, 1);
        VXCheckFixture(@"provider-audio-hold", 16384, 1);
        VXCheckFixture(@"provider-denied", 13631488, 14);
        VXCheckFixture(@"provider-refresh", 35823579, 36);
        VXCheckFixture(@"provider-refresh-length", 13631488, 14);
        VXCheckFixture(@"provider-refresh-worn", 13631488, 16);
        VXCheckFixture(@"provider-refresh-closed", 13631488, 14);
        VXCheckFixture(@"provider-refresh-stopped", 13631488, 14);
        VXCheckFixture(@"provider-refresh-drained", 13631488, 14);
        VXCheckSharedRefresh();
        VXCheckFixture(@"provider-seek", 98765, 1);
        VXCheckFixture(@"provider-unframed", 61439, 1);
        VXCheckFixture(@"provider-unframed-overrun", 0, 1);
        VXCheckFixture(@"provider-pause", 2097189, 3);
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
        puts("Signed trailer windows, CDN redirects, idle deadlines, cancellation and exact-byte retries passed");
    }
    return 0;
}
