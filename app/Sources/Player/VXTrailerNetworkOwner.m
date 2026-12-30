#import "VXTrailerNetworkOwner.h"

#import <Network/Network.h>

static const NSUInteger VXTrailerWindowSize = 1048576;
// The consumer's 30-second network timeout must outlast the whole retry window.
static const NSUInteger VXTrailerMaxWindowAttempts = 3;
static const NSTimeInterval VXTrailerWindowRetryBaseDelay = 0.3;
static const NSTimeInterval VXTrailerWindowTimeout = 8.0;
static const NSTimeInterval VXTrailerTrackLifetime = 15 * 60;
static const NSUInteger VXTrailerOutputSize = 256 * 1024;
static const NSUInteger VXTrailerWindowOutputSize = 64 * 1024;
static const NSUInteger VXTrailerAudioOutputSize = 16 * 1024;
static const NSTimeInterval VXTrailerHeaderDeadline = 15.0;
static const NSUInteger VXTrailerMaxLeaseRefreshes = 2;

static NSData *VXDataFromDispatchData(dispatch_data_t content);
static NSString *VXDecodeBase64URL(NSString *encoded);
static BOOL VXParseExactInteger(NSString *value, NSInteger *result);

static NSString *VXTrailerLeg(NSString *mime) {
    return [mime isEqualToString:@"audio/mp4"] ? @"audio" : @"video";
}

static BOOL VXTrailerMediaURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return [url.scheme.lowercaseString isEqualToString:@"https"] && !url.user && !url.password &&
        !url.fragment && (!url.port || url.port.integerValue == 443) &&
        ([host isEqualToString:@"googlevideo.com"] || [host hasSuffix:@".googlevideo.com"]);
}

// Keep the provider's order, escaping, duplicate fields and empty values byte-for-byte.
// A redirect may omit the requested interval, but must never change it.
static NSURL *VXTrailerWindowURL(NSURL *url, NSString *range, BOOL redirect) {
    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *query = components.percentEncodedQuery;
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    BOOL signedRange = NO, exactRange = NO;
    NSUInteger ranges = 0;
    for (NSString *field in query.length ? [query componentsSeparatedByString:@"&"] : nil) {
        NSRange separator = [field rangeOfString:@"="];
        NSString *key = separator.location == NSNotFound ? field : [field substringToIndex:separator.location];
        key = key.stringByRemovingPercentEncoding;
        if ([key isEqualToString:@"range"]) {
            ranges++;
            exactRange = separator.location != NSNotFound &&
                [[[field substringFromIndex:NSMaxRange(separator)] stringByRemovingPercentEncoding] isEqualToString:range];
            continue;
        }
        if (([key isEqualToString:@"sparams"] || [key isEqualToString:@"lsparams"]) && separator.location != NSNotFound) {
            NSString *names = [field substringFromIndex:NSMaxRange(separator)].stringByRemovingPercentEncoding;
            if ([[names componentsSeparatedByString:@","] containsObject:@"range"]) signedRange = YES;
        }
        [kept addObject:field];
    }
    if (signedRange || (redirect && ranges)) return ranges == 1 && exactRange ? url : nil;
    [kept addObject:[@"range=" stringByAppendingString:range]];
    components.percentEncodedQuery = [kept componentsJoinedByString:@"&"];
    return components.URL;
}

// CDN hops may change routing and signatures. They must preserve the exact
// video, rendition, length and any track selectors supplied by the resolver.
static NSDictionary *VXTrailerMediaIdentity(NSURL *url) {
    if (!VXTrailerMediaURL(url)) return nil;
    NSURLComponents *parts = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if (![parts.percentEncodedPath isEqualToString:@"/videoplayback"]) return nil;
    NSArray *keys = @[@"id", @"itag", @"clen", @"mime", @"lmt", @"xtags"];
    NSMutableDictionary *identity = [NSMutableDictionary dictionary];
    for (NSURLQueryItem *item in parts.queryItems) {
        if (![keys containsObject:item.name]) continue;
        if (identity[item.name] || !item.value.length) return nil;
        identity[item.name] = item.value;
    }
    return identity[@"id"] && identity[@"itag"] && identity[@"clen"] ? identity : nil;
}

// Each player answer signs its own video id. A refreshed address must be the same encoded
// track in every other respect, or the bytes after the refusal would not follow on.
static BOOL VXTrailerSameTrack(NSURL *refused, NSURL *replacement) {
    NSMutableDictionary *before = [VXTrailerMediaIdentity(refused) mutableCopy];
    NSMutableDictionary *after = [VXTrailerMediaIdentity(replacement) mutableCopy];
    [before removeObjectForKey:@"id"];
    [after removeObjectForKey:@"id"];
    return before != nil && [before isEqualToDictionary:after];
}

// Query-window requests normally return 200 without Content-Range. Never truncate a
// whole-object response into a later window. A partial reply must prove its exact offset.
static BOOL VXTrailerWindowMatches(NSInteger status, NSString *contentRange, NSString *mime,
                                   NSUInteger length, NSUInteger start, NSUInteger end,
                                   NSUInteger fileLength) {
    if ((status != 200 && status != 206) || start > end || end >= fileLength ||
        length == 0 || length > end - start + 1) { return NO; }
    NSString *type = mime.lowercaseString;
    if (type.length && ![type hasPrefix:@"video/"] && ![type hasPrefix:@"audio/"] &&
        ![type isEqualToString:@"application/octet-stream"]) { return NO; }
    if (!contentRange.length) { return status == 200 && length == end - start + 1; }
    NSString *expected = [NSString stringWithFormat:@"bytes %lu-%lu/%lu",
                          (unsigned long)start, (unsigned long)(start + length - 1),
                          (unsigned long)fileLength];
    return [contentRange caseInsensitiveCompare:expected] == NSOrderedSame;
}

// Decide the maximum body length before allowing URLSession to deliver any data.
// A short 206 is valid only when its exact byte interval is inside this window.
static NSUInteger VXTrailerExpectedWindowLength(NSHTTPURLResponse *response, NSUInteger start,
                                                NSUInteger stop, NSUInteger fileLength) {
    if (stop < start || stop >= fileLength) { return 0; }
    NSUInteger expected = stop - start + 1;
    NSString *range = [response valueForHTTPHeaderField:@"Content-Range"];
    if (range.length) {
        NSRange dash = [range rangeOfString:@"-"];
        NSRange slash = [range rangeOfString:@"/"];
        if (dash.location == NSNotFound || slash.location == NSNotFound || slash.location <= NSMaxRange(dash)) {
            return 0;
        }
        NSString *endText = [range substringWithRange:NSMakeRange(NSMaxRange(dash), slash.location - NSMaxRange(dash))];
        NSInteger last = 0;
        if (!VXParseExactInteger(endText, &last) || last < 0 || (NSUInteger)last < start || (NSUInteger)last > stop) {
            return 0;
        }
        expected = (NSUInteger)last - start + 1;
    }
    if (!VXTrailerWindowMatches(response.statusCode, range, response.MIMEType, expected, start, stop, fileLength)) {
        return 0;
    }
    NSString *encoding = [response valueForHTTPHeaderField:@"Content-Encoding"];
    if (encoding.length && [encoding caseInsensitiveCompare:@"identity"] != NSOrderedSame) { return 0; }
    NSString *length = [response valueForHTTPHeaderField:@"Content-Length"];
    NSInteger declared = 0;
    if (length && (!VXParseExactInteger(length, &declared) || declared != (NSInteger)expected)) { return 0; }
    if (response.expectedContentLength > 0 && response.expectedContentLength != (int64_t)expected) { return 0; }
    return expected;
}

static BOOL VXTrailerRetryableTransportError(NSError *error) {
    if (![error.domain isEqualToString:NSURLErrorDomain]) { return NO; }
    switch (error.code) {
        case NSURLErrorTimedOut:
        case NSURLErrorCannotFindHost:
        case NSURLErrorCannotConnectToHost:
        case NSURLErrorNetworkConnectionLost:
        case NSURLErrorDNSLookupFailed:
        case NSURLErrorNotConnectedToInternet:
            return YES;
        default:
            return NO;
    }
}

// Each task retains its receiver until completion. The receiver owns neither the
// task nor the session. Only a verified payload and numeric receipts cross queues.
typedef void (^VXTrailerWindowCompletion)(NSUInteger taskID, NSData *payload, NSInteger status,
                                          NSInteger errorCode, BOOL retryable);

// A complete track can be much larger than one window. Deliver validated chunks
// with backpressure, keeping the final one until URLSession confirms the end.
typedef BOOL (^VXTrailerOutput)(NSData *data);

@interface VXTrailerWindowReceiver : NSObject <NSURLSessionDataDelegate>
@property(nonatomic, copy) VXTrailerOutput output;
@property(nonatomic) NSUInteger outputSize;
@property(nonatomic) BOOL queryWindow;
@property(nonatomic, strong) dispatch_source_t progressTimer;
@property(atomic) BOOL progressTimedOut;
- (void)armProgressTimer;
- (instancetype)initWithStart:(NSUInteger)start stop:(NSUInteger)stop fileLength:(NSUInteger)fileLength
                   completion:(VXTrailerWindowCompletion)completion;
@end

@implementation VXTrailerWindowReceiver {
    NSUInteger _start, _stop, _fileLength, _expected, _received, _redirects;
    NSInteger _status;
    BOOL _refused, _retryHTTP;
    NSMutableData *_payload;
    VXTrailerWindowCompletion _completion;
}

- (instancetype)initWithStart:(NSUInteger)start stop:(NSUInteger)stop fileLength:(NSUInteger)fileLength
                   completion:(VXTrailerWindowCompletion)completion {
    self = [super init];
    if (self) {
        _start = start;
        _stop = stop;
        _fileLength = fileLength;
        _outputSize = VXTrailerWindowSize;
        _completion = [completion copy];
    }
    return self;
}

- (void)armProgressTimer {
    if (!_progressTimer) return;
    dispatch_source_set_timer(_progressTimer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(VXTrailerWindowTimeout * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, 0);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *))completionHandler {
    NSURLRequest *original = task.originalRequest;
    NSInteger code = response.statusCode;
    if (self.queryWindow && _redirects < 3 && !_refused && !_payload &&
        (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) &&
        [VXTrailerMediaIdentity(original.URL) isEqualToDictionary:VXTrailerMediaIdentity(request.URL)]) {
        NSString *range = [NSString stringWithFormat:@"%lu-%lu", (unsigned long)_start, (unsigned long)_stop];
        NSURL *target = VXTrailerWindowURL(request.URL, range, YES);
        if (target && ![target isEqual:response.URL]) {
            // Never copy cookies, credentials, a Referer or the original URL's query to the new host.
            NSMutableURLRequest *next = [NSMutableURLRequest requestWithURL:target
                cachePolicy:original.cachePolicy timeoutInterval:original.timeoutInterval];
            next.HTTPShouldHandleCookies = NO;
            [next setValue:[original valueForHTTPHeaderField:@"User-Agent"] forHTTPHeaderField:@"User-Agent"];
            [next setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
            _redirects++;
            completionHandler(next);
            return;
        }
    }
    _status = response.statusCode;
    _refused = YES;
    [task cancel];
    completionHandler(nil);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    NSHTTPURLResponse *http = [response isKindOfClass:[NSHTTPURLResponse class]]
        ? (NSHTTPURLResponse *)response : nil;
    _status = http.statusCode;
    _expected = VXTrailerExpectedWindowLength(http, _start, _stop, _fileLength);
    // For a standard HTTP byte range a bare 200 can only be the whole file.
    BOOL wrongRange = !self.queryWindow && _status == 200 && ![http valueForHTTPHeaderField:@"Content-Range"].length
        && (_start != 0 || _stop != _fileLength - 1);
    // A clipped full-track reply must make progress. Never let a peer turn
    // one continuous read into millions of single-byte requests.
    // One audio packet is useful progress. Allow the final partial packet on either leg.
    NSUInteger minimum = MIN(64 * 1024, self.outputSize);
    BOOL tinyFragment = self.output && _expected < MIN(minimum, _stop - _start + 1);
    if (_expected == 0 || _payload || _refused || !_completion || wrongRange || tinyFragment ||
        ((self.queryWindow || !self.output) && _expected > VXTrailerWindowSize)) {
        _refused = YES;
        _retryHTTP = _status == 408 || _status == 500 ||
                     _status == 502 || _status == 503 || _status == 504;
        _payload = nil;
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    // A bare, unframed 200 cannot prove that the server honoured this window
    // until exact EOF. Buffer at most one such window before exposing any bytes.
    if (self.queryWindow && ![http valueForHTTPHeaderField:@"Content-Range"].length &&
        ![http valueForHTTPHeaderField:@"Content-Length"].length) {
        self.outputSize = _expected;
    }
    _payload = [NSMutableData dataWithCapacity:MIN(_expected, self.outputSize)];
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
    didReceiveData:(NSData *)data {
    // Never append a chunk past the promised range, even for chunked or lying peers.
    if (!_payload || data.length > _expected - _received) {
        _refused = YES;
        _payload = nil;
        [task cancel];
        return;
    }
    NSUInteger offset = 0;
    const NSUInteger chunkSize = self.outputSize;
    while (offset < data.length) {
        NSUInteger length = MIN(data.length - offset, chunkSize - _payload.length);
        [_payload appendBytes:(const uint8_t *)data.bytes + offset length:length];
        offset += length;
        _received += length;
        if (_payload.length == chunkSize && _received < _expected) {
            if (!self.output || !self.output([_payload copy])) {
                _refused = YES;
                _payload = nil;
                [task cancel];
                return;
            }
            _payload.length = 0;
        }
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    VXTrailerWindowCompletion completion = _completion;
    if (!completion) { return; }
    _completion = nil;
    if (_progressTimer) dispatch_source_cancel(_progressTimer);
    if (!_refused && self.progressTimedOut && error.code == NSURLErrorCancelled) {
        error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil];
    }
    BOOL valid = !_refused && !error && _payload && _received == _expected;
    // A chunked 200 can finish without a transport error after only part of
    // the validated window. Discard those bytes and retry this same range.
    // Refused headers, overflows, cancellations and denied requests stay terminal.
    BOOL truncated = !_refused && !error && _payload && _received < _expected;
    BOOL retryable = truncated || _retryHTTP || (!_refused && VXTrailerRetryableTransportError(error));
    completion(task.taskIdentifier, valid ? _payload : nil, _status, error.code, retryable);
    _payload = nil;
}
@end

@class VXTrailerNetworkOwner;

@interface VXTrailerConnectionState : NSObject
@property(nonatomic, assign) uint64_t connectionID;
@property(nonatomic, assign) uint64_t leaseID;
@property(nonatomic, strong) nw_connection_t connection;
@property(nonatomic, strong) NSMutableData *requestData;
@property(nonatomic, assign) BOOL requestHeaderComplete;
@property(nonatomic, assign) NSUInteger rangeStart;
@property(nonatomic, assign) NSUInteger rangeStop;
@property(nonatomic, assign) NSUInteger windowBytes;
@property(nonatomic, assign) BOOL streamingTrack;
@property(nonatomic, assign) BOOL queryWindows;
@property(nonatomic, assign) NSUInteger rangeEnd;
@property(nonatomic, assign) NSUInteger promisedLength;
@property(nonatomic, assign) NSUInteger fileLength;
@property(nonatomic, assign) NSUInteger bytesSent;
@property(nonatomic, assign) NSUInteger attempt;
@property(nonatomic, assign) NSUInteger retries;
@property(nonatomic, strong, nullable) NSURL *upstreamURL;
@property(nonatomic, copy) NSString *mime;
@property(nonatomic, copy, nullable) NSString *requestUserAgent;
@property(nonatomic, strong, nullable) NSURLSessionDataTask *windowTask;
@property(nonatomic, strong, nullable) NSURLSession *trackSession;
@property(nonatomic, strong, nullable) dispatch_semaphore_t pendingSend;
/// The refusal this connection is held on while the lease looks for a new address, or zero.
@property(nonatomic, assign) NSInteger refusedStatus;
@property(nonatomic, assign) uint64_t headerGeneration;
@end

@interface VXTrailerLeaseState : NSObject
@property(nonatomic, assign) uint64_t leaseID;
@property(nonatomic, strong) nw_listener_t listener;
@property(nonatomic, copy) NSString *userAgent;
@property(nonatomic, assign) BOOL readyDelivered;
@property(nonatomic, assign) BOOL accepting;
@property(nonatomic, assign) BOOL stopping;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, VXTrailerConnectionState *> *connections;
@property(nonatomic, strong) NSMutableArray *readyCompletions;
@property(nonatomic, strong) NSMutableArray *failureCompletions;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *userAgentsByURL;
@property(nonatomic, strong) NSMutableSet<NSString *> *unavailableTracks;
/// Refused address to the one that carries on from it. The player keeps opening the first one.
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSURL *> *replacements;
@property(nonatomic, assign) NSUInteger refreshes;
@property(nonatomic, assign) BOOL refreshing;
@property(nonatomic, copy) dispatch_block_t cancelRefresh;
@property(nonatomic, assign) uint64_t readinessGeneration;
@property(nonatomic, assign) NSUInteger completedReports;
@property(nonatomic, assign) NSUInteger failureReports;
@end

@interface VXTrailerNetworkOwner ()
@property(nonatomic) dispatch_queue_t queue;
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, copy) void (^transferReport)(NSString *summary);
@property(nonatomic, copy) dispatch_block_t (^refreshHandler)(NSString *refusedURL, VXTrailerRefreshReply reply);
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, VXTrailerLeaseState *> *leases;
@property(nonatomic, assign) uint64_t nextConnectionID;
- (void)stopLeaseOnQueue:(uint64_t)leaseID state:(VXTrailerLeaseState *)lease;
- (void)drainLeaseOnQueue:(uint64_t)leaseID state:(VXTrailerLeaseState *)lease;
- (void)retireDrainedLeaseIfEmpty:(VXTrailerLeaseState *)lease;
@end

@implementation VXTrailerConnectionState
- (instancetype)init {
    self = [super init];
    if (self) {
        _requestData = [NSMutableData data];
        _mime = @"video/mp4";
    }
    return self;
}
@end

@implementation VXTrailerLeaseState
- (instancetype)init {
    self = [super init];
    if (self) {
        _connections = [NSMutableDictionary dictionary];
        _readyCompletions = [NSMutableArray array];
        _failureCompletions = [NSMutableArray array];
        _userAgentsByURL = [NSMutableDictionary dictionary];
        _unavailableTracks = [NSMutableSet set];
        _replacements = [NSMutableDictionary dictionary];
    }
    return self;
}
@end

@implementation VXTrailerNetworkOwner

+ (instancetype)sharedOwner {
    static VXTrailerNetworkOwner *owner;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        owner = [[self alloc] initPrivate];
    });
    return owner;
}

- (instancetype)init {
    return [VXTrailerNetworkOwner sharedOwner];
}

- (instancetype)initPrivate {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.vortx.trailer.native-owner", DISPATCH_QUEUE_SERIAL);
        NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        configuration.URLCache = nil;
        configuration.HTTPShouldSetCookies = NO;
        configuration.HTTPCookieStorage = nil;
        configuration.URLCredentialStorage = nil;
        // timeoutInterval alone restarts with each packet. Bound slow trickles too.
        configuration.timeoutIntervalForResource = VXTrailerWindowTimeout;
        _session = [NSURLSession sessionWithConfiguration:configuration];
        _leases = [NSMutableDictionary dictionary];
        _nextConnectionID = 1;
    }
    return self;
}

- (void)observeTransfers:(void (^)(NSString *summary))report {
    dispatch_async(self.queue, ^{ self.transferReport = report; });
}

- (void)refreshRefusedURLs:(dispatch_block_t (^)(NSString *refusedURL, VXTrailerRefreshReply reply))refresh {
    dispatch_async(self.queue, ^{ self.refreshHandler = refresh; });
}

- (void)reportTransfer:(VXTrailerConnectionState *)state served:(NSUInteger)served
                status:(NSInteger)status errorCode:(NSInteger)errorCode {
    VXTrailerLeaseState *lease = self.leases[@(state.leaseID)];
    if (!lease || !self.transferReport) { return; }
    BOOL complete = served == state.promisedLength;
    // Retain failure evidence even when the decoder makes many small range requests.
    if (complete) {
        if (lease.completedReports >= 8) { return; }
        lease.completedReports++;
    } else {
        if (lease.failureReports >= 8) { return; }
        lease.failureReports++;
    }
    self.transferReport([NSString stringWithFormat:
        @"proxy %@ leg=%@ served=%lu/%lu total=%lu retries=%lu status=%ld error=%ld",
        complete ? @"complete" : @"failed", VXTrailerLeg(state.mime),
        (unsigned long)served, (unsigned long)state.promisedLength, (unsigned long)state.fileLength,
        (unsigned long)state.retries, (long)status, (long)errorCode]);
}

- (void)startLease:(uint64_t)leaseID
         userAgent:(NSString *)userAgent
        completion:(VXTrailerNetworkReadyBlock)completion
          failure:(VXTrailerNetworkFailureBlock)failure {
    NSString *ua = [userAgent copy] ?: @"";
    VXTrailerNetworkReadyBlock ready = [completion copy];
    VXTrailerNetworkFailureBlock failed = [failure copy];
    dispatch_async(self.queue, ^{
        NSNumber *key = @(leaseID);
        VXTrailerLeaseState *existing = self.leases[key];
        if (existing != nil && existing.readyDelivered && existing.accepting && !existing.stopping) {
            uint16_t port = (uint16_t)nw_listener_get_port(existing.listener);
            if (port != 0) {
                if (failed != nil) { [existing.failureCompletions addObject:failed]; }
                [self deliverReady:existing success:YES port:port completion:ready];
                return;
            }
            // The native object has lost its port before its state callback
            // reached us. Drain accepted streams; only create a replacement
            // when the old lease has no connections left. Reusing this ID
            // while an old stream is alive would overwrite its state.
            [self drainLeaseOnQueue:leaseID state:existing];
            if (self.leases[key] == existing) {
                if (ready != nil) { [self deliverReady:existing success:NO port:0 completion:ready]; }
                if (failed != nil) { [self deliverFailure:existing completion:failed]; }
                return;
            }
            existing = nil;
        }
        if (existing != nil && existing.readyDelivered && !existing.accepting) {
            if (ready != nil) { [self deliverReady:existing success:NO port:0 completion:ready]; }
            if (failed != nil) { [self deliverFailure:existing completion:failed]; }
            return;
        }
        if (existing != nil && !existing.stopping) {
            // Same-lease callers share the one pending listener. Replacing it
            // would fail the first continuation and make the second result
            // untrustworthy; queue both value-only callbacks instead.
            if (ready != nil) { [existing.readyCompletions addObject:ready]; }
            if (failed != nil) { [existing.failureCompletions addObject:failed]; }
            return;
        }
        if (existing != nil) {
            [self stopLeaseOnQueue:leaseID state:existing];
        }

        VXTrailerLeaseState *lease = [[VXTrailerLeaseState alloc] init];
        lease.leaseID = leaseID;
        lease.userAgent = ua;
        lease.accepting = YES;
        if (ready != nil) { [lease.readyCompletions addObject:ready]; }
        if (failed != nil) { [lease.failureCompletions addObject:failed]; }
        lease.readinessGeneration += 1;

        nw_parameters_t parameters = nw_parameters_create_secure_tcp(
            NW_PARAMETERS_DISABLE_PROTOCOL,
            NW_PARAMETERS_DEFAULT_CONFIGURATION
        );
        nw_parameters_set_reuse_local_address(parameters, true);
        nw_endpoint_t loopback = nw_endpoint_create_host("127.0.0.1", "0");
        nw_parameters_set_local_endpoint(parameters, loopback);

        nw_listener_t listener = nw_listener_create_with_port("0", parameters);
        if (listener == NULL) {
            [self deliverReady:lease success:NO port:0 completion:ready];
            return;
        }
        lease.listener = listener;
        self.leases[key] = lease;

        __weak VXTrailerNetworkOwner *weakSelf = self;
        nw_listener_set_queue(listener, self.queue);
        nw_listener_set_state_changed_handler(listener, ^(nw_listener_state_t state, nw_error_t error) {
            VXTrailerNetworkOwner *strongSelf = weakSelf;
            if (strongSelf == nil) { return; }
            // The listener queue is the owner's serial queue. Do not dispatch
            // a Network object to another queue or to Swift.
            [strongSelf listenerState:state error:error lease:lease];
        });
        nw_listener_set_new_connection_handler(listener, ^(nw_connection_t connection) {
            VXTrailerNetworkOwner *strongSelf = weakSelf;
            if (strongSelf == nil) {
                nw_connection_cancel(connection);
                return;
            }
            [strongSelf acceptConnection:connection lease:lease];
        });
        nw_listener_start(listener);
        uint64_t readinessGeneration = lease.readinessGeneration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       self.queue, ^{
            if (self.leases[key] == lease && !lease.stopping && !lease.readyDelivered &&
                lease.readinessGeneration == readinessGeneration) {
                // stopLeaseOnQueue retires the pending readiness callback and
                // cancels the listener. This is the bounded equivalent of the
                // former Swift semaphore deadline.
                [self stopLeaseOnQueue:leaseID state:lease];
            }
        });
    });
}

- (void)stopLease:(uint64_t)leaseID {
    dispatch_async(self.queue, ^{
        VXTrailerLeaseState *lease = self.leases[@(leaseID)];
        if (lease != nil) {
            [self stopLeaseOnQueue:leaseID state:lease];
        }
    });
}

- (void)drainLease:(uint64_t)leaseID {
    dispatch_async(self.queue, ^{
        VXTrailerLeaseState *lease = self.leases[@(leaseID)];
        if (lease != nil) {
            [self drainLeaseOnQueue:leaseID state:lease];
        }
    });
}

- (void)registerUpstreamURL:(NSString *)upstreamURL
                   userAgent:(NSString *)userAgent
                     leaseID:(uint64_t)leaseID {
    NSString *url = [upstreamURL copy] ?: @"";
    NSString *ua = [userAgent copy] ?: @"";
    dispatch_sync(self.queue, ^{
        VXTrailerLeaseState *lease = self.leases[@(leaseID)];
        NSURL *parsed = [NSURL URLWithString:url];
        if (lease == nil || lease.stopping || !lease.accepting || !VXTrailerMediaURL(parsed) || ua.length == 0) {
            return;
        }
        lease.userAgentsByURL[parsed.absoluteString] = ua;
    });
}

- (void)stopLeaseOnQueue:(uint64_t)leaseID state:(VXTrailerLeaseState *)lease {
    lease.stopping = YES;
    lease.accepting = NO;
    [self endRefresh:lease cancel:YES];
    // A cancelled readiness wait still owns a Swift continuation. Retire the
    // callback exactly once, after clearing the lease's handler, so cancellation
    // cannot leave `prepare` suspended forever. A ready lease has already
    // delivered its callback and therefore has no completion here.
    NSArray *pendingCompletions = [lease.readyCompletions copy];
    [lease.readyCompletions removeAllObjects];
    [lease.failureCompletions removeAllObjects];
    lease.readinessGeneration += 1;
    if (lease.listener != NULL) {
        nw_listener_set_state_changed_handler(lease.listener, nil);
        nw_listener_set_new_connection_handler(lease.listener, nil);
        nw_listener_cancel(lease.listener);
    }
    for (VXTrailerConnectionState *connection in lease.connections.allValues) {
        [self cancelConnection:connection];
    }
    [lease.connections removeAllObjects];
    NSNumber *key = @(leaseID);
    if (self.leases[key] == lease) {
        [self.leases removeObjectForKey:key];
    }
    if (!lease.readyDelivered) {
        for (VXTrailerNetworkReadyBlock pendingCompletion in pendingCompletions) {
            [self deliverReady:lease success:NO port:0 completion:pendingCompletion];
        }
    }
}

- (void)drainLeaseOnQueue:(uint64_t)leaseID state:(VXTrailerLeaseState *)lease {
    if (self.leases[@(leaseID)] != lease || lease.stopping) { return; }
    if (!lease.readyDelivered) {
        // No accepted connection can exist before readiness. Retire pending
        // callbacks normally so a canceled Swift wait cannot remain suspended.
        [self stopLeaseOnQueue:leaseID state:lease];
        return;
    }
    lease.accepting = NO;
    lease.readinessGeneration += 1;
    // No future listener failure callback can be delivered after the handler
    // is detached. Do not retain Swift failure closures for the drain life.
    [lease.readyCompletions removeAllObjects];
    [lease.failureCompletions removeAllObjects];
    if (lease.listener != NULL) {
        nw_listener_set_state_changed_handler(lease.listener, nil);
        nw_listener_set_new_connection_handler(lease.listener, nil);
        nw_listener_cancel(lease.listener);
        lease.listener = nil;
    }
    // Only bytes that are already authorized may drain. Nothing new is looked up for them.
    [self endRefresh:lease cancel:YES];
    for (VXTrailerConnectionState *state in lease.connections.allValues) {
        if (state.refusedStatus) [self refuseConnection:state lease:lease status:state.refusedStatus errorCode:0];
    }
    // Accepted connections remain in the lease dictionary and continue to use
    // the serial owner queue. Once the last one closes, retire the old lease.
    [self retireDrainedLeaseIfEmpty:lease];
}

- (void)retireDrainedLeaseIfEmpty:(VXTrailerLeaseState *)lease {
    if (lease == nil || lease.stopping || lease.accepting || lease.connections.count != 0) {
        return;
    }
    NSNumber *key = @(lease.leaseID);
    if (self.leases[key] == lease) {
        [self.leases removeObjectForKey:key];
    }
}

- (void)listenerState:(nw_listener_state_t)state
                error:(nw_error_t)error
                lease:(VXTrailerLeaseState *)lease {
    (void)error;
    NSNumber *key = @(lease.leaseID);
    if (self.leases[key] != lease || lease.stopping) { return; }
    switch (state) {
        case nw_listener_state_ready: {
            uint16_t port = nw_listener_get_port(lease.listener);
            if (port == 0) {
                [self stopLeaseOnQueue:lease.leaseID state:lease];
                return;
            }
            lease.readyDelivered = YES;
            NSArray *completions = [lease.readyCompletions copy];
            [lease.readyCompletions removeAllObjects];
            for (VXTrailerNetworkReadyBlock completion in completions) {
                [self deliverReady:lease success:YES port:port completion:completion];
            }
            break;
        }
        case nw_listener_state_failed:
        case nw_listener_state_cancelled: {
            NSArray *completions = [lease.readyCompletions copy];
            NSArray *failures = [lease.failureCompletions copy];
            [lease.readyCompletions removeAllObjects];
            [lease.failureCompletions removeAllObjects];
            for (VXTrailerNetworkReadyBlock completion in completions) {
                [self deliverReady:lease success:NO port:0 completion:completion];
            }
            if (lease.readyDelivered) {
                for (VXTrailerNetworkFailureBlock failure in failures) {
                    [self deliverFailure:lease completion:failure];
                }
                [self drainLeaseOnQueue:lease.leaseID state:lease];
            } else {
                [self stopLeaseOnQueue:lease.leaseID state:lease];
            }
            break;
        }
        default:
            break;
    }
}

- (void)deliverFailure:(VXTrailerLeaseState *)lease
            completion:(VXTrailerNetworkFailureBlock)completion {
    if (completion == nil) { return; }
    uint64_t leaseID = lease.leaseID;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(leaseID);
    });
}

- (void)deliverReady:(VXTrailerLeaseState *)lease
             success:(BOOL)success
                port:(uint16_t)port
          completion:(VXTrailerNetworkReadyBlock)completion {
    if (completion == nil) { return; }
    uint64_t leaseID = lease.leaseID;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(leaseID, port, success);
    });
}

- (void)acceptConnection:(nw_connection_t)connection lease:(VXTrailerLeaseState *)lease {
    if (self.leases[@(lease.leaseID)] != lease || lease.stopping || !lease.accepting) {
        nw_connection_cancel(connection);
        return;
    }
    VXTrailerConnectionState *state = [[VXTrailerConnectionState alloc] init];
    state.connectionID = self.nextConnectionID++;
    state.leaseID = lease.leaseID;
    state.connection = connection;
    lease.connections[@(state.connectionID)] = state;

    __weak VXTrailerNetworkOwner *weakSelf = self;
    nw_connection_set_queue(state.connection, self.queue);
    nw_connection_set_state_changed_handler(state.connection, ^(nw_connection_state_t connectionState, nw_error_t error) {
        (void)error;
        VXTrailerNetworkOwner *strongSelf = weakSelf;
        if (strongSelf == nil) { return; }
        if (connectionState == nw_connection_state_failed || connectionState == nw_connection_state_cancelled) {
            [strongSelf removeConnection:state];
        }
    });
    nw_connection_start(state.connection);

    uint64_t generation = ++state.headerGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(VXTrailerHeaderDeadline * NSEC_PER_SEC)),
                   self.queue, ^{
        VXTrailerNetworkOwner *strongSelf = weakSelf;
        if (strongSelf == nil) { return; }
        if (state.headerGeneration == generation && !state.requestHeaderComplete) {
            [strongSelf cancelConnection:state];
        }
    });
    [self receiveHeaderForConnection:state];
}

- (void)receiveHeaderForConnection:(VXTrailerConnectionState *)state {
    if (![self connectionIsLive:state]) { return; }
    nw_connection_receive(state.connection, 1, 16384, ^(dispatch_data_t content,
                                                         nw_content_context_t context,
                                                         bool isComplete,
                                                         nw_error_t error) {
        (void)context;
        NSData *chunk = VXDataFromDispatchData(content);
        [self receivedHeaderChunk:chunk complete:isComplete error:error connection:state];
    });
}

- (void)receivedHeaderChunk:(NSData *)chunk
                    complete:(BOOL)isComplete
                       error:(nw_error_t)error
                   connection:(VXTrailerConnectionState *)state {
    if (![self connectionIsLive:state]) { return; }
    if (error != NULL) {
        [self cancelConnection:state];
        return;
    }
    if (chunk.length > 0) {
        [state.requestData appendData:chunk];
    }
    NSData *terminator = [@"\r\n\r\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange terminatorRange = [state.requestData rangeOfData:terminator options:0 range:NSMakeRange(0, state.requestData.length)];
    if (terminatorRange.location != NSNotFound) {
        state.requestHeaderComplete = YES;
        ++state.headerGeneration;
        NSData *header = [state.requestData subdataWithRange:NSMakeRange(0, terminatorRange.location)];
        [self serveHeader:header connection:state];
        return;
    }
    if (isComplete || state.requestData.length > 64000) {
        [self cancelConnection:state];
        return;
    }
    [self receiveHeaderForConnection:state];
}

- (BOOL)connectionIsLive:(VXTrailerConnectionState *)state {
    VXTrailerLeaseState *lease = self.leases[@(state.leaseID)];
    return lease != nil && lease.connections[@(state.connectionID)] == state && !lease.stopping;
}

- (void)removeConnection:(VXTrailerConnectionState *)state {
    VXTrailerLeaseState *lease = self.leases[@(state.leaseID)];
    if (lease.connections[@(state.connectionID)] == state) {
        [lease.connections removeObjectForKey:@(state.connectionID)];
    }
    [self cancelConnection:state];
    [self retireDrainedLeaseIfEmpty:lease];
}

- (void)cancelConnection:(VXTrailerConnectionState *)state {
    if (state.pendingSend) {
        dispatch_semaphore_signal(state.pendingSend);
        state.pendingSend = nil;
    }
    [state.windowTask cancel];
    state.windowTask = nil;
    [state.trackSession invalidateAndCancel];
    state.trackSession = nil;
    if (state.connection != NULL) {
        // The state-handler block captures `state` while the state retains
        // the Network connection. Remove the handler before cancellation and
        // clear the strong edge so a cancelled connection cannot keep its
        // request state alive indefinitely.
        nw_connection_set_state_changed_handler(state.connection, nil);
        nw_connection_cancel(state.connection);
        state.connection = nil;
    }
    VXTrailerLeaseState *lease = self.leases[@(state.leaseID)];
    if (lease.connections[@(state.connectionID)] == state) {
        [lease.connections removeObjectForKey:@(state.connectionID)];
    }
    if (state.refusedStatus) {
        // A closed player no longer needs the address it was waiting for.
        state.refusedStatus = 0;
        if (![self hasRefusedConnections:lease]) [self endRefresh:lease cancel:YES];
    }
    [self retireDrainedLeaseIfEmpty:lease];
}

- (BOOL)hasRefusedConnections:(VXTrailerLeaseState *)lease {
    for (VXTrailerConnectionState *state in lease.connections.allValues) {
        if (state.refusedStatus) return YES;
    }
    return NO;
}

- (void)endRefresh:(VXTrailerLeaseState *)lease cancel:(BOOL)cancel {
    dispatch_block_t stop = lease.cancelRefresh;
    lease.cancelRefresh = nil;
    lease.refreshing = NO;
    if (cancel && stop) stop();
}

- (NSURL *)currentURL:(NSURL *)url lease:(VXTrailerLeaseState *)lease {
    // A replacement is never an address this lease already gave up, so the chain ends.
    for (NSURL *next; (next = lease.replacements[url.absoluteString]);) url = next;
    return url;
}

// A refused address can belong to a limited player answer. Hold the connection at this byte
// while one lookup, shared by both legs, asks for a full one. Returns NO when the refusal stands.
- (BOOL)refreshConnection:(VXTrailerConnectionState *)state
                     lease:(VXTrailerLeaseState *)lease
                    status:(NSInteger)status {
    if ((status != 401 && status != 403 && status != 410) || !self.refreshHandler || !lease.accepting ||
        !VXTrailerMediaIdentity(state.upstreamURL)) { return NO; }
    NSURL *current = [self currentURL:state.upstreamURL lease:lease];
    if (![current isEqual:state.upstreamURL]) {
        state.refusedStatus = 0;
        state.upstreamURL = current;
        state.requestUserAgent = lease.userAgentsByURL[current.absoluteString];
        [self fetchWindowForConnection:state position:state.rangeStart stop:state.rangeStop sent:state.bytesSent attempt:1];
        return YES;
    }
    if (!lease.refreshing && lease.refreshes >= VXTrailerMaxLeaseRefreshes) { return NO; }
    state.refusedStatus = status;
    if (state.connection != NULL) {
        // Nothing is being written while the connection waits, so only a read notices that the player left.
        nw_connection_receive(state.connection, 1, 1, ^(__unused dispatch_data_t content,
            __unused nw_content_context_t context, bool isComplete, nw_error_t error) {
            if (state.refusedStatus && (isComplete || error != NULL)) { [self cancelConnection:state]; }
        });
    }
    if (lease.refreshing) { return YES; }
    lease.refreshing = YES;
    NSUInteger refresh = ++lease.refreshes;
    CFAbsoluteTime began = CFAbsoluteTimeGetCurrent();
    NSString *leg = VXTrailerLeg(state.mime);
    NSUInteger position = state.rangeStart;
    __weak VXTrailerNetworkOwner *weakSelf = self;
    lease.cancelRefresh = self.refreshHandler(state.upstreamURL.absoluteString,
        ^(NSDictionary<NSString *, NSString *> *replacements, NSString *userAgent, NSUInteger responses) {
            VXTrailerNetworkOwner *owner = weakSelf;
            if (!owner) { return; }
            dispatch_async(owner.queue, ^{
                if (owner.leases[@(lease.leaseID)] != lease || !lease.refreshing || lease.refreshes != refresh) { return; }
                [owner endRefresh:lease cancel:NO];
                BOOL found = [owner replaceURLs:replacements userAgent:userAgent lease:lease];
                if (owner.transferReport) {
                    owner.transferReport(found ?
                        [NSString stringWithFormat:@"proxy refreshed leg=%@ at=%lu status=%ld rolls=%lu ms=%.0f", leg,
                            (unsigned long)position, (long)status, (unsigned long)responses,
                            (CFAbsoluteTimeGetCurrent() - began) * 1000] :
                        [NSString stringWithFormat:@"proxy refresh exhausted leg=%@ rolls=%lu", leg, (unsigned long)responses]);
                }
                for (VXTrailerConnectionState *waiting in lease.connections.allValues) {
                    NSInteger refused = waiting.refusedStatus;
                    if (!refused || (found && [owner refreshConnection:waiting lease:lease status:refused])) { continue; }
                    [owner refuseConnection:waiting lease:lease status:refused errorCode:0];
                }
            });
        });
    return YES;
}

- (BOOL)replaceURLs:(NSDictionary<NSString *, NSString *> *)replacements
           userAgent:(NSString *)userAgent
               lease:(VXTrailerLeaseState *)lease {
    if (!replacements.count || !userAgent.length) { return NO; }
    NSMutableDictionary<NSString *, NSURL *> *accepted = [NSMutableDictionary dictionary];
    for (NSString *refused in replacements) {
        NSURL *replacement = [NSURL URLWithString:replacements[refused]];
        NSString *address = replacement.absoluteString;
        if (!VXTrailerSameTrack([NSURL URLWithString:refused], replacement) || [address isEqualToString:refused] ||
            lease.replacements[address] || [lease.unavailableTracks containsObject:address]) { return NO; }
        // A lookup can return the sibling leg even when this lease plays only one of them.
        if (lease.userAgentsByURL[refused]) { accepted[refused] = replacement; }
    }
    for (NSString *refused in accepted) {
        lease.replacements[refused] = accepted[refused];
        lease.userAgentsByURL[accepted[refused].absoluteString] = userAgent;
    }
    return accepted.count > 0;
}

- (void)refuseConnection:(VXTrailerConnectionState *)state
                    lease:(VXTrailerLeaseState *)lease
                   status:(NSInteger)status
                errorCode:(NSInteger)errorCode {
    // libmpv may reopen after an early EOF. A refused URL stays terminal
    // across those loopback connections for this exact playback lease.
    if ((status >= 300 && status < 400) || status == 401 || status == 403 ||
        status == 407 || status == 410 || status == 429 || status == 451) {
        if (state.upstreamURL) [lease.unavailableTracks addObject:state.upstreamURL.absoluteString];
    }
    [self reportTransfer:state served:state.bytesSent status:status errorCode:errorCode];
    [self cancelConnection:state];
}

- (void)serveHeader:(NSData *)header connection:(VXTrailerConnectionState *)state {
    NSString *headerText = [[NSString alloc] initWithData:header encoding:NSUTF8StringEncoding];
    if (headerText == nil) {
        [self closeConnection:state status:@"400 Bad Request"];
        return;
    }
    NSArray<NSString *> *lines = [headerText componentsSeparatedByString:@"\r\n"];
    NSString *requestLine = lines.firstObject;
    NSArray<NSString *> *parts = [requestLine componentsSeparatedByString:@" "];
    if (parts.count < 2) {
        [self closeConnection:state status:@"400 Bad Request"];
        return;
    }
    NSURLComponents *components = [NSURLComponents componentsWithString:[NSString stringWithFormat:@"http://127.0.0.1%@", parts[1]]];
    if (components == nil) {
        [self closeConnection:state status:@"400 Bad Request"];
        return;
    }

    NSURLQueryItem *uItem = nil;
    NSURLQueryItem *mimeItem = nil;
    for (NSURLQueryItem *item in components.queryItems) {
        // Match Swift first(where:): a first nil/malformed item is still
        // authoritative and must not be replaced by a later duplicate.
        if (uItem == nil && [item.name isEqualToString:@"u"]) { uItem = item; }
        if (mimeItem == nil && [item.name isEqualToString:@"mime"]) { mimeItem = item; }
    }
    NSString *encoded = uItem.value;
    NSString *requestedMime = mimeItem.value;
    NSString *mime = ([requestedMime isEqualToString:@"video/mp4"] || [requestedMime isEqualToString:@"audio/mp4"])
        ? requestedMime : @"video/mp4";
    NSString *upstreamString = VXDecodeBase64URL(encoded);
    NSURL *upstream = upstreamString.length > 0 ? [NSURL URLWithString:upstreamString] : nil;
    if (!VXTrailerMediaURL(upstream)) {
        [self closeConnection:state status:@"400 Bad Request"];
        return;
    }
    VXTrailerLeaseState *lease = self.leases[@(state.leaseID)];
    upstream = [self currentURL:upstream lease:lease];
    NSString *requestUserAgent = lease.userAgentsByURL[upstream.absoluteString];
    if (requestUserAgent.length == 0 || [lease.unavailableTracks containsObject:upstream.absoluteString]) {
        // Only resolver-registered exact upstream identities may be fetched;
        // an arbitrary loopback query must not become an upstream header.
        [self closeConnection:state status:@"403 Forbidden"];
        return;
    }
    state.requestUserAgent = requestUserAgent;
    NSURLComponents *upstreamComponents = [NSURLComponents componentsWithURL:upstream resolvingAgainstBaseURL:NO];
    NSInteger clen = 0;
    for (NSURLQueryItem *item in upstreamComponents.queryItems) {
        if ([item.name isEqualToString:@"clen"]) {
            NSInteger parsed = 0;
            if (VXParseExactInteger(item.value, &parsed)) { clen = parsed; }
            break;
        }
    }
    if (clen <= 0) {
        [self closeConnection:state status:@"404 Not Found"];
        return;
    }

    NSInteger start = 0;
    NSInteger end = clen - 1;
    for (NSString *line in lines) {
        if (![line.lowercaseString hasPrefix:@"range:"]) { continue; }
        NSRange equals = [line rangeOfString:@"="];
        // The first Range header is authoritative even when it has no '=';
        // the Swift parser then sees an empty spec and keeps its defaults.
        NSString *spec = equals.location == NSNotFound
            ? @""
            : [line substringFromIndex:equals.location + 1];
        NSArray<NSString *> *bounds = [spec componentsSeparatedByString:@"-"];
        NSString *first = bounds.firstObject ?: @"";
        NSString *last = bounds.count > 1 ? bounds[1] : @"";
        if (first.length == 0) {
            // Preserve the existing Swift fallback semantics. A valid
            // suffix uses the last N bytes; otherwise fall through to the
            // ordinary start/end parsing, which keeps malformed values at
            // the default full-file range except for an exact numeric end
            // such as the original `-0` behavior.
            NSInteger suffix = 0;
            if (bounds.count > 1 && VXParseExactInteger(last, &suffix) && suffix > 0) {
                start = MAX(0, clen - suffix);
                end = clen - 1;
            } else {
                NSInteger parsedStart = 0;
                if (VXParseExactInteger(first, &parsedStart) && parsedStart >= 0) {
                    start = parsedStart;
                }
                if (bounds.count > 1) {
                    NSInteger parsedEnd = 0;
                    if (VXParseExactInteger(last, &parsedEnd) && parsedEnd >= start) {
                        end = parsedEnd;
                    }
                }
            }
        } else {
            NSInteger parsedStart = 0;
            if (VXParseExactInteger(first, &parsedStart) && parsedStart >= 0) {
                start = parsedStart;
            }
            if (bounds.count > 1) {
                NSInteger parsedEnd = 0;
                if (VXParseExactInteger(last, &parsedEnd) && parsedEnd >= start) {
                    end = parsedEnd;
                }
            }
        }
        break;
    }
    end = MIN(end, clen - 1);
    if (start > end) {
        [self closeConnection:state status:@"416 Range Not Satisfiable"];
        return;
    }

    NSUInteger length = (NSUInteger)(end - start + 1);
    NSString *response = [NSString stringWithFormat:
        @"HTTP/1.1 206 Partial Content\r\nContent-Type: %@\r\nAccept-Ranges: bytes\r\nContent-Range: bytes %ld-%ld/%ld\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n",
        mime, (long)start, (long)end, (long)clen, (unsigned long)length];
    state.mime = mime;
    state.upstreamURL = upstream;
    state.rangeStart = (NSUInteger)start;
    state.rangeStop = (NSUInteger)end;
    state.rangeEnd = (NSUInteger)end;
    state.promisedLength = length;
    state.fileLength = (NSUInteger)clen;
    state.bytesSent = 0;
    [self sendData:[response dataUsingEncoding:NSUTF8StringEncoding] connection:state completion:^(BOOL success) {
        if (!success) {
            [self cancelConnection:state];
            return;
        }
        [self streamWindowsForConnection:state position:state.rangeStart sent:0];
    }];
}

- (void)streamWindowsForConnection:(VXTrailerConnectionState *)state
                           position:(NSUInteger)position
                               sent:(NSUInteger)sent {
    if (![self connectionIsLive:state]) { return; }
    if (position > state.rangeEnd) {
        [self reportTransfer:state served:sent status:0 errorCode:0];
        [self cancelConnection:state];
        return;
    }
    if (!state.windowBytes) {
        BOOL audio = [state.mime isEqualToString:@"audio/mp4"];
        BOOL provider = VXTrailerMediaURL(state.upstreamURL) && [state.upstreamURL.path isEqualToString:@"/videoplayback"];
        BOOL full = position == 0 && state.rangeEnd + 1 == state.fileLength;
        // Window size controls the upstream request, independently of when
        // validated bytes reach the decoder. Keep standard full-track HTTP reads elsewhere.
        state.windowBytes = audio && !full ? 64 * 1024 : VXTrailerWindowSize;
        state.streamingTrack = provider ? state.promisedLength > VXTrailerAudioOutputSize :
            full && state.fileLength > (audio ? VXTrailerAudioOutputSize : VXTrailerWindowSize);
        state.queryWindows = provider || !state.streamingTrack;
    }
    NSUInteger stop = state.queryWindows ? position + MIN(state.windowBytes - 1, state.rangeEnd - position) : state.rangeEnd;
    [self fetchWindowForConnection:state position:position stop:stop sent:sent attempt:1];
}

- (void)fetchWindowForConnection:(VXTrailerConnectionState *)state
                         position:(NSUInteger)position
                             stop:(NSUInteger)stop
                              sent:(NSUInteger)sent
                           attempt:(NSUInteger)attempt {
    if (![self connectionIsLive:state] || state.upstreamURL == nil) { return; }
    if ([self.leases[@(state.leaseID)].unavailableTracks containsObject:state.upstreamURL.absoluteString]) {
        [self cancelConnection:state];
        return;
    }
    NSMutableURLRequest *request;
    if (!state.queryWindows) {
        request = [NSMutableURLRequest requestWithURL:state.upstreamURL];
        [request setValue:[NSString stringWithFormat:@"bytes=%lu-%lu", (unsigned long)position, (unsigned long)stop]
            forHTTPHeaderField:@"Range"];
    } else {
        NSString *range = [NSString stringWithFormat:@"%lu-%lu", (unsigned long)position, (unsigned long)stop];
        NSURL *windowURL = VXTrailerWindowURL(state.upstreamURL, range, NO);
        if (windowURL == nil) {
            [self cancelConnection:state];
            return;
        }

        request = [NSMutableURLRequest requestWithURL:windowURL];
    }
    request.timeoutInterval = VXTrailerWindowTimeout;
    request.HTTPShouldHandleCookies = NO;
    VXTrailerLeaseState *lease = self.leases[@(state.leaseID)];
    NSString *ua = state.requestUserAgent.length > 0 ? state.requestUserAgent : lease.userAgent;
    if (ua.length == 0) {
        ua = @"com.google.ios.youtube/21.02.3 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)";
    }
    [request setValue:ua forHTTPHeaderField:@"User-Agent"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    state.rangeStart = position;
    state.rangeStop = stop;
    state.bytesSent = sent;
    state.attempt = attempt;
    NSUInteger fileLength = state.fileLength;

    __weak VXTrailerNetworkOwner *weakSelf = self;
    uint64_t connectionID = state.connectionID;
    uint64_t leaseID = state.leaseID;
    VXTrailerWindowReceiver *receiver = [[VXTrailerWindowReceiver alloc] initWithStart:position stop:stop fileLength:fileLength
        completion:^(NSUInteger taskID, NSData *payload, NSInteger status, NSInteger errorCode, BOOL retryable) {
            VXTrailerNetworkOwner *strongSelf = weakSelf;
            if (!strongSelf) { return; }
            dispatch_async(strongSelf.queue, ^{
                [strongSelf windowResponse:payload status:status errorCode:errorCode retryable:retryable
                                    taskID:taskID leaseID:leaseID connectionID:connectionID];
            });
        }];
    receiver.queryWindow = state.queryWindows;
    NSURLSession *session = self.session;
    if (state.streamingTrack) {
        // Separate serial URLSession queues keep audio and video independent.
        // Only the leg's delegate waits for a send. The owner queue, main
        // thread and the other track remain free, even on a paused decoder.
        if (!state.trackSession) {
            NSURLSessionConfiguration *config = self.session.configuration;
            config.timeoutIntervalForResource = VXTrailerTrackLifetime;
            state.trackSession = [NSURLSession sessionWithConfiguration:config];
        }
        session = state.trackSession;
        // 256 KiB represents roughly 16 seconds at 128 kbps. Deliver audio
        // sooner without opening another upstream request per chunk.
        receiver.outputSize = [state.mime isEqualToString:@"audio/mp4"] ? VXTrailerAudioOutputSize :
            state.queryWindows ? VXTrailerWindowOutputSize : VXTrailerOutputSize;
        __weak VXTrailerWindowReceiver *weakReceiver = receiver;
        if (state.queryWindows) {
            // URLSession's idle timeout restarts on every packet. A slow trickle
            // must not outlive the decoder's timeout without delivering a block.
            __weak VXTrailerConnectionState *weakState = state;
            receiver.progressTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
            dispatch_source_set_event_handler(receiver.progressTimer, ^{
                VXTrailerConnectionState *current = weakState;
                VXTrailerWindowReceiver *active = weakReceiver;
                if (!active || current.pendingSend || current.windowTask.delegate != active) return;
                active.progressTimedOut = YES;
                [current.windowTask cancel];
            });
            [receiver armProgressTimer];
            dispatch_resume(receiver.progressTimer);
        }
        receiver.output = ^BOOL(NSData *chunk) {
            VXTrailerNetworkOwner *owner = weakSelf;
            if (!owner) return NO;
            dispatch_semaphore_t acknowledged = dispatch_semaphore_create(0);
            __block BOOL sentOK = NO;
            dispatch_async(owner.queue, ^{
                VXTrailerConnectionState *current = owner.leases[@(leaseID)].connections[@(connectionID)];
                if (!current || ![owner connectionIsLive:current] || !current.windowTask || current.windowTask.delegate != weakReceiver) {
                    dispatch_semaphore_signal(acknowledged);
                    return;
                }
                current.pendingSend = acknowledged;
                [owner sendData:chunk connection:current completion:^(BOOL success) {
                    // A late write cannot resume a replacement or acknowledge after cancellation.
                    if (current.pendingSend != acknowledged) return;
                    current.pendingSend = nil;
                    if (success && [owner connectionIsLive:current] && current.windowTask && current.windowTask.delegate == weakReceiver) {
                        if (current.windowTask.state == NSURLSessionTaskStateSuspended) [current.windowTask resume];
                        current.rangeStart += chunk.length;
                        current.bytesSent += chunk.length;
                        [weakReceiver armProgressTimer];
                        sentOK = YES;
                    }
                    dispatch_semaphore_signal(acknowledged);
                }];
            });
            if (dispatch_semaphore_wait(acknowledged, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC)) == 0) {
                return sentOK;
            }
            // Pause only this transfer if the decoder stops reading. Cancellation
            // wakes the delegate even if Network never completes its pending send.
            dispatch_async(owner.queue, ^{
                VXTrailerConnectionState *current = owner.leases[@(leaseID)].connections[@(connectionID)];
                if (current.pendingSend == acknowledged && current.windowTask.delegate == weakReceiver &&
                    current.windowTask.state == NSURLSessionTaskStateRunning) {
                    [current.windowTask suspend];
                }
            });
            dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(VXTrailerTrackLifetime * NSEC_PER_SEC));
            return dispatch_semaphore_wait(acknowledged, deadline) == 0 && sentOK;
        };
    }
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request];
    task.delegate = receiver;
    state.windowTask = task;
    [task resume];
}

- (void)windowResponse:(NSData *)data
                status:(NSInteger)status
             errorCode:(NSInteger)errorCode
             retryable:(BOOL)retryable
                taskID:(NSUInteger)taskID
               leaseID:(uint64_t)leaseID
          connectionID:(uint64_t)connectionID {
    VXTrailerLeaseState *lease = self.leases[@(leaseID)];
    VXTrailerConnectionState *state = lease.connections[@(connectionID)];
    if (!state || ![self connectionIsLive:state] || !state.windowTask ||
        state.windowTask.taskIdentifier != taskID) { return; }
    state.windowTask = nil;
    NSUInteger attempt = state.attempt;
    NSUInteger position = state.rangeStart;
    NSUInteger stop = state.rangeStop;
    NSUInteger sent = state.bytesSent;
    if (!data) {
        if ([self refreshConnection:state lease:lease status:status]) { return; }
        if (retryable && attempt < VXTrailerMaxWindowAttempts) {
            state.retries++;
            // A connection that cannot deliver a MiB before the deadline may still sustain
            // the clip. Retry from the same byte and retain the smaller size on this leg.
            if (state.queryWindows && errorCode == NSURLErrorTimedOut && stop - position + 1 > 64 * 1024) {
                state.windowBytes = MAX(64 * 1024, (stop - position + 1) / 2);
                stop = position + state.windowBytes - 1;
            }
            NSTimeInterval delay = VXTrailerWindowRetryBaseDelay * (double)attempt;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.queue, ^{
                [self fetchWindowForConnection:state position:position stop:stop sent:sent attempt:attempt + 1];
            });
        } else {
            [self refuseConnection:state lease:lease status:status errorCode:errorCode];
        }
        return;
    }
    NSUInteger requested = stop - position + 1;
    NSData *payload = data;
    if (!state.streamingTrack && payload.length < requested) {
        NSLog(@"[trailer] proxy short read window=%lu-%lu requested=%lu got=%lu (resuming from actual)",
              (unsigned long)position, (unsigned long)stop, (unsigned long)requested, (unsigned long)payload.length);
    }
    [self sendData:payload connection:state completion:^(BOOL success) {
        if (!success) {
            [self cancelConnection:state];
            return;
        }
        [self streamWindowsForConnection:state position:position + payload.length sent:sent + payload.length];
    }];
}

- (void)sendData:(NSData *)data
      connection:(VXTrailerConnectionState *)state
       completion:(void (^)(BOOL success))completion {
    if (![self connectionIsLive:state]) {
        completion(NO);
        return;
    }
    NSData *ownedData = [data copy];
    dispatch_data_t dispatchData = dispatch_data_create(ownedData.bytes, ownedData.length, self.queue, ^{
        (void)ownedData;
    });
    nw_connection_send(state.connection, dispatchData, NW_CONNECTION_DEFAULT_STREAM_CONTEXT, false, ^(nw_error_t error) {
        completion(error == NULL);
    });
}

- (void)closeConnection:(VXTrailerConnectionState *)state status:(NSString *)status {
    NSString *response = [NSString stringWithFormat:@"HTTP/1.1 %@\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", status];
    [self sendData:[response dataUsingEncoding:NSUTF8StringEncoding] connection:state completion:^(__unused BOOL success) {
        [self cancelConnection:state];
    }];
}

@end

static NSData *VXDataFromDispatchData(dispatch_data_t content) {
    if (content == NULL) { return [NSData data]; }
    const void *buffer = NULL;
    size_t size = 0;
    dispatch_data_t __attribute__((objc_precise_lifetime)) mapped =
        dispatch_data_create_map(content, &buffer, &size);
    if (mapped == NULL || buffer == NULL || size == 0) {
        return [NSData data];
    }
    // `buffer` is valid only while the mapped dispatch_data_t remains alive.
    // NSData copies the bytes before this scoped owner is released by ARC.
    return [NSData dataWithBytes:buffer length:size];
}

static BOOL VXParseExactInteger(NSString *value, NSInteger *result) {
    if (value.length == 0 || result == NULL) { return NO; }
    NSUInteger length = value.length;
    NSUInteger index = 0;
    BOOL negative = NO;
    unichar first = [value characterAtIndex:0];
    if (first == '+' || first == '-') {
        negative = first == '-';
        index = 1;
    }
    if (index == length) { return NO; }

    // NSScanner's scanInteger accepts leading whitespace and clamps overflow,
    // while the previous Swift Int initializer rejected both. Keep the
    // original fallback matrix by accepting only an optional sign followed by
    // ASCII decimal digits and rejecting overflow before it reaches NSInteger.
    uint64_t magnitude = 0;
    uint64_t limit = (uint64_t)NSIntegerMax + (negative ? 1u : 0u);
    for (; index < length; index += 1) {
        unichar character = [value characterAtIndex:index];
        if (character < '0' || character > '9') { return NO; }
        uint64_t digit = (uint64_t)(character - '0');
        if (magnitude > (limit - digit) / 10u) { return NO; }
        magnitude = magnitude * 10u + digit;
    }
    if (negative && magnitude == (uint64_t)NSIntegerMax + 1u) {
        *result = (NSInteger)(-NSIntegerMax - 1);
    } else {
        *result = negative ? -(NSInteger)magnitude : (NSInteger)magnitude;
    }
    return YES;
}

static NSString *VXDecodeBase64URL(NSString *encoded) {
    if (encoded.length == 0) { return nil; }
    NSMutableString *value = [encoded mutableCopy];
    [value replaceOccurrencesOfString:@"-" withString:@"+" options:0 range:NSMakeRange(0, value.length)];
    [value replaceOccurrencesOfString:@"_" withString:@"/" options:0 range:NSMakeRange(0, value.length)];
    while (value.length % 4 != 0) { [value appendString:@"="]; }
    NSData *data = [[NSData alloc] initWithBase64EncodedString:value options:0];
    return data == nil ? nil : [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
