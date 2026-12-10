// Fixture for scripts/test-mpv-avfoundation-feed-backoff.py.
// The test pastes the real struct priv and the real feed/start/stop/set_pause/uninit (and, for the
// patched variant, the backoff helpers) from SHA-pinned mpv source into the two markers below.
// AVFoundation is never linked: the renderer and synchronizer are fakes that follow the documented
// requestMediaDataWhenReadyOnQueue contract (the block runs again on the queue for as long as a
// request is active and the renderer is ready for more data). No device, app or media is opened.
#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct ao {
    void *priv;
    int samplerate;
    int sstride;
};

#define MPMAX(a, b) ((a) > (b) ? (a) : (b))
#define MPMIN(a, b) ((a) > (b) ? (b) : (a))
#define MP_FATAL(ao, ...) fprintf(stderr, __VA_ARGS__)
#define MP_VERBOSE(ao, ...) ((void)0)
#define MP_WARN(ao, ...) fprintf(stderr, __VA_ARGS__)

static int64_t mp_time_ns(void)
{
    return (int64_t)clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

// Fake mpv buffer state: what ao_read_data() can hand out, and whether mpv is paused or at EOF.
static atomic_int fake_available;
static atomic_bool fake_paused;
static atomic_bool fake_eof;
static atomic_int read_calls;
static atomic_int stop_streaming_calls;
static atomic_int reload_requests;

static int ao_read_data(struct ao *ao, void **data, int samples, int64_t out_time_ns, bool *eof,
                        bool pad_silence, bool blocking)
{
    (void)out_time_ns; (void)pad_silence; (void)blocking;
    atomic_fetch_add(&read_calls, 1);
    *eof = false;
    if (atomic_load(&fake_paused))
        return 0;
    int available = atomic_load(&fake_available);
    int count = MPMIN(available, samples);
    if (count > 0) {
        memset(data[0], 0, (size_t)count * (size_t)ao->sstride);
        atomic_fetch_sub(&fake_available, count);
    }
    if (count == 0 && atomic_load(&fake_eof))
        *eof = true;
    return count;
}

static void ao_stop_streaming(struct ao *ao)
{
    (void)ao;
    atomic_fetch_add(&stop_streaming_calls, 1);
}

static void ao_request_reload(struct ao *ao)
{
    (void)ao;
    atomic_fetch_add(&reload_requests, 1);
}

@interface AVObserver : NSObject
@end
@implementation AVObserver
@end

@interface FakeRenderer : NSObject {
@public
    dispatch_queue_t queue;
    void (^block)(void);
    uint64_t generation;
    bool requesting;
    int64_t queued_samples;
    int64_t capacity_samples;
    atomic_int invocations;
    atomic_int requests;
    atomic_int stops;
    atomic_int overlapping_requests;
    atomic_int enqueued_buffers;
    atomic_llong enqueued_samples;
    atomic_llong first_enqueue_ns;
}
@end

@implementation FakeRenderer
- (instancetype)init
{
    self = [super init];
    if (self) {
        capacity_samples = 2 * 48000;
        atomic_store(&first_enqueue_ns, 0);
    }
    return self;
}

- (void)dealloc
{
    [block release];
    if (queue)
        dispatch_release(queue);
    [super dealloc];
}

- (bool)readyLocked
{
    return queued_samples < capacity_samples;
}

- (void)schedule:(uint64_t)expected
{
    dispatch_async(queue, ^{
        [self pump:expected];
    });
}

- (void)pump:(uint64_t)expected
{
    void (^current)(void) = nil;
    @synchronized(self) {
        if (!requesting || generation != expected || ![self readyLocked])
            return;
        current = [block retain];
    }
    atomic_fetch_add(&invocations, 1);
    current();
    [current release];
    bool again = false;
    @synchronized(self) {
        again = requesting && generation == expected && [self readyLocked];
    }
    if (again)
        [self schedule:expected];
}

- (void)requestMediaDataWhenReadyOnQueue:(dispatch_queue_t)target usingBlock:(void (^)(void))body
{
    uint64_t expected;
    @synchronized(self) {
        if (requesting)
            atomic_fetch_add(&overlapping_requests, 1);
        [block release];
        block = [body copy];
        if (queue != target) {
            if (queue)
                dispatch_release(queue);
            dispatch_retain(target);
            queue = target;
        }
        requesting = true;
        expected = ++generation;
    }
    atomic_fetch_add(&requests, 1);
    [self schedule:expected];
}

- (void)stopRequestingMediaData
{
    @synchronized(self) {
        requesting = false;
        [block release];
        block = nil;
        generation++;
    }
    atomic_fetch_add(&stops, 1);
}

- (bool)isRequesting
{
    @synchronized(self) {
        return requesting;
    }
}

- (void)flush
{
    @synchronized(self) {
        queued_samples = 0;
    }
}

- (void)enqueueSampleBuffer:(CMSampleBufferRef)sampleBuffer
{
    CMItemCount count = CMSampleBufferGetNumSamples(sampleBuffer);
    @synchronized(self) {
        queued_samples += count;
    }
    atomic_fetch_add(&enqueued_buffers, 1);
    atomic_fetch_add(&enqueued_samples, (long long)count);
    long long zero = 0;
    atomic_compare_exchange_strong(&first_enqueue_ns, &zero, (long long)mp_time_ns());
}
@end

@interface FakeSynchronizer : NSObject {
@public
    float rate;
    atomic_int rate_changes;
}
@end

@implementation FakeSynchronizer
- (CMTime)currentTime
{
    return CMTimeMake(mp_time_ns(), 1000000000);
}

- (void)setRate:(float)value
{
    rate = value;
    atomic_fetch_add(&rate_changes, 1);
}
@end

#define AVSampleBufferAudioRenderer FakeRenderer
#define AVSampleBufferRenderSynchronizer FakeSynchronizer

/* PRODUCTION_PRIV */

/* PRODUCTION_FUNCTIONS */

static int failures;

static void check(bool condition, const char *what)
{
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", what);
        failures++;
    }
}

static void sleep_ms(int milliseconds)
{
    struct timespec delay = {milliseconds / 1000, (long)(milliseconds % 1000) * 1000000L};
    nanosleep(&delay, NULL);
}

static struct ao *make_ao(void)
{
    struct ao *ao = calloc(1, sizeof(*ao));
    struct priv *p = calloc(1, sizeof(*p));
    ao->priv = p;
    ao->samplerate = 48000;
    ao->sstride = 8;
    p->renderer = [[FakeRenderer alloc] init];
    p->synchronizer = [[FakeSynchronizer alloc] init];
    p->queue = dispatch_queue_create("avfoundation event", DISPATCH_QUEUE_SERIAL);
    AudioStreamBasicDescription asbd = {
        .mSampleRate = 48000,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32,
    };
    OSStatus status = CMAudioFormatDescriptionCreate(NULL, &asbd, 0, NULL, 0, NULL, NULL,
                                                     &p->format_description);
    if (status != noErr) {
        fprintf(stderr, "fixture could not create an audio format description: %d\n", (int)status);
        exit(2);
    }
    p->observer = [[AVObserver alloc] init];
#ifdef VORTX_FIXTURE_PATCHED
    if (!feed_timer_init(ao)) {
        fprintf(stderr, "fixture could not create the production feed timer\n");
        exit(2);
    }
#endif
    return ao;
}

// Equivalent of the owning talloc context freeing ao and priv after driver uninit. Any later timer
// or request callback touching them is a heap-use-after-free that ASan aborts on.
static void destroy_ao(struct ao *ao)
{
    uninit(ao);
    free(ao->priv);
    free(ao);
}

static FakeRenderer *renderer_of(struct ao *ao)
{
    return ((struct priv *)ao->priv)->renderer;
}

static int invocations(struct ao *ao)
{
    return atomic_load(&renderer_of(ao)->invocations);
}

static void reset_world(void)
{
    atomic_store(&fake_available, 0);
    atomic_store(&fake_paused, false);
    atomic_store(&fake_eof, false);
    atomic_store(&read_calls, 0);
    atomic_store(&stop_streaming_calls, 0);
    atomic_store(&reload_requests, 0);
}

// Window for counting feed turns while mpv has nothing to give.
static const int STARVED_WINDOW_MS = 300;
// Upstream re-enters the feed block back to back; even a loaded machine turns it thousands of
// times in the window. The patched minimum is one turn per 10 ms backoff, so it stays far below.
static const int BUSY_LOOP_MIN_TURNS = 500;
static const int BOUNDED_MAX_TURNS = 40;
// Recovery after data returns is bounded by the 40 ms backoff cap plus timer leeway and load.
static const int RECOVERY_BOUND_MS = 250;

static void case_starved(const char *variant, bool patched)
{
    struct ao *ao = make_ao();
    FakeRenderer *r = renderer_of(ao);
    start(ao);
    sleep_ms(STARVED_WINDOW_MS);
    int turns = invocations(ao);
    printf("%s starved: %d feed turns in %d ms\n", variant, turns, STARVED_WINDOW_MS);
    if (!patched) {
        check(turns >= BUSY_LOOP_MIN_TURNS, "upstream control did not busy loop on an empty read");
    } else {
        check(turns >= 2, "patched feed stopped polling instead of re-arming");
        check(turns <= BOUNDED_MAX_TURNS, "patched feed re-entered too often on empty reads");
        check(atomic_load(&r->overlapping_requests) == 0, "a request was made while one was active");
        check(atomic_load(&r->stops) >= turns - 1, "a parked turn did not stop the request");
    }
    stop(ao);
    destroy_ao(ao);
}

static void case_recover(bool patched)
{
    (void)patched;
    struct ao *ao = make_ao();
    FakeRenderer *r = renderer_of(ao);
    start(ao);
    sleep_ms(120);
    int64_t data_at = mp_time_ns();
    atomic_store(&fake_available, 48000);
    for (int waited = 0; waited < 1000 && atomic_load(&r->enqueued_samples) < 48000; waited += 5)
        sleep_ms(5);
    int64_t first = atomic_load(&r->first_enqueue_ns);
    check(first != 0, "no samples were enqueued after data returned");
    int64_t latency_ms = first ? (first - data_at) / 1000000 : -1;
    printf("patched recover: first enqueue %lld ms after data returned\n", (long long)latency_ms);
    check(first != 0 && latency_ms <= RECOVERY_BOUND_MS, "recovery waited longer than the backoff bound");
    check(atomic_load(&r->enqueued_samples) == 48000, "not every available sample was enqueued");
    check(atomic_load(&r->overlapping_requests) == 0, "a request was made while one was active");
    stop(ao);
    destroy_ao(ao);
}

static void case_pause(const char *variant, bool patched)
{
    struct ao *ao = make_ao();
    struct priv *p = ao->priv;
    FakeRenderer *r = renderer_of(ao);
    atomic_store(&fake_available, 4800);
    start(ao);
    sleep_ms(30);
    check(set_pause(ao, true), "set_pause(true) was refused");
    check(p->synchronizer->rate == 0, "pause did not stop the synchronizer clock");
    atomic_store(&fake_paused, true);
    int before = invocations(ao);
    sleep_ms(STARVED_WINDOW_MS);
    int turns = invocations(ao) - before;
    printf("%s paused: %d feed turns in %d ms\n", variant, turns, STARVED_WINDOW_MS);
    if (!patched) {
        check(turns >= BUSY_LOOP_MIN_TURNS, "upstream control did not busy loop while paused");
    } else {
        check(turns <= BOUNDED_MAX_TURNS, "patched feed re-entered too often while paused");
        long long enqueued = atomic_load(&r->enqueued_samples);
        atomic_store(&fake_available, 4800);
        atomic_store(&fake_paused, false);
        int64_t resumed_at = mp_time_ns();
        check(set_pause(ao, false), "set_pause(false) was refused");
        check(p->synchronizer->rate == 1, "resume did not restart the synchronizer clock");
        int waited = 0;
        while (waited < 1000 && atomic_load(&r->enqueued_samples) < enqueued + 4800) {
            sleep_ms(5);
            waited += 5;
        }
        int64_t resume_ms = (mp_time_ns() - resumed_at) / 1000000;
        printf("patched paused: resumed feeding %lld ms after unpause\n", (long long)resume_ms);
        check(atomic_load(&r->enqueued_samples) == enqueued + 4800, "feeding did not resume after unpause");
        check(resume_ms <= RECOVERY_BOUND_MS, "resume waited longer than the backoff bound");
        check(atomic_load(&r->overlapping_requests) == 0, "a request was made while one was active");
    }
    stop(ao);
    destroy_ao(ao);
}

static void case_stop_parked(void)
{
    struct ao *ao = make_ao();
    FakeRenderer *r = renderer_of(ao);
    start(ao);
    sleep_ms(25);
    stop(ao);
    int turns = invocations(ao);
    int requests = atomic_load(&r->requests);
    sleep_ms(150);
    check(invocations(ao) == turns, "a parked timer fed a stopped renderer");
    check(atomic_load(&r->requests) == requests, "a parked timer re-armed a stopped renderer");
    check(![r isRequesting], "the renderer is still requesting after stop");
    printf("patched stop-parked: no feed or request after stop (%d turns, %d requests)\n", turns, requests);
    destroy_ao(ao);
}

static void case_restart_parked(void)
{
    struct ao *ao = make_ao();
    FakeRenderer *r = renderer_of(ao);
    start(ao);
    sleep_ms(25);
    stop(ao);
    start(ao);
    int before = invocations(ao);
    sleep_ms(STARVED_WINDOW_MS);
    int turns = invocations(ao) - before;
    check(turns >= 2 && turns <= BOUNDED_MAX_TURNS, "restart did not resume bounded polling");
    check(atomic_load(&r->overlapping_requests) == 0, "a stale timer requested while a request was active");
    printf("patched restart-parked: %d bounded turns, no overlapping request\n", turns);
    atomic_store(&fake_available, 4800);
    for (int waited = 0; waited < 1000 && atomic_load(&r->enqueued_samples) < 4800; waited += 5)
        sleep_ms(5);
    check(atomic_load(&r->enqueued_samples) == 4800, "restart did not feed returned data");
    stop(ao);
    destroy_ao(ao);
}

static void case_eof(void)
{
    struct ao *ao = make_ao();
    FakeRenderer *r = renderer_of(ao);
    atomic_store(&fake_eof, true);
    start(ao);
    sleep_ms(150);
    check(invocations(ao) == 1, "EOF did not end the feed after one turn");
    check(atomic_load(&stop_streaming_calls) == 1, "EOF did not stop mpv streaming exactly once");
    check(atomic_load(&r->requests) == 1, "EOF was followed by a timer re-arm");
    check(![r isRequesting], "the renderer is still requesting after EOF");
    atomic_store(&fake_eof, false);
    atomic_store(&fake_available, 4800);
    start(ao);
    for (int waited = 0; waited < 1000 && atomic_load(&r->enqueued_samples) < 4800; waited += 5)
        sleep_ms(5);
    check(atomic_load(&r->enqueued_samples) == 4800, "start after EOF did not feed new data");
    check(atomic_load(&r->overlapping_requests) == 0, "a request was made while one was active");
    printf("patched eof: one turn, streaming stopped once, no re-arm, restart feeds\n");
    stop(ao);
    destroy_ao(ao);
}

static void case_uninit_parked(void)
{
    // ASan aborts this case if the timer or a request reaches the freed priv.
    for (int round = 0; round < 20; round++) {
        struct ao *ao = make_ao();
        start(ao);
        sleep_ms(round % 4 == 0 ? 0 : 5 + (round % 3) * 5);
#ifdef VORTX_FIXTURE_PATCHED
        // A timer source left alive after uninit would keep a handler that reads the freed priv.
        struct priv *p = ao->priv;
        dispatch_source_t timer = p->feed_timer;
        dispatch_retain(timer);
        uninit(ao);
        check(p->feed_timer == NULL, "uninit left the feed timer attached to priv");
        check(dispatch_source_testcancel(timer) != 0, "uninit did not cancel the feed timer");
        dispatch_release(timer);
        free(ao->priv);
        free(ao);
#else
        destroy_ao(ao);
#endif
    }
    sleep_ms(200);
    printf("patched uninit-parked: 20 uninit rounds while parked, no late callback\n");
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: %s CASE VARIANT\n", argv[0]);
        return 2;
    }
    const char *name = argv[1];
    const char *variant = argv[2];
    bool patched = strcmp(variant, "patched") == 0;
#ifdef VORTX_FIXTURE_PATCHED
    if (!patched)
        return 2;
#else
    if (patched)
        return 2;
#endif
    reset_world();
    @autoreleasepool {
        if (strcmp(name, "starved") == 0)
            case_starved(variant, patched);
        else if (strcmp(name, "pause") == 0)
            case_pause(variant, patched);
        else if (patched && strcmp(name, "recover") == 0)
            case_recover(patched);
        else if (patched && strcmp(name, "stop-parked") == 0)
            case_stop_parked();
        else if (patched && strcmp(name, "restart-parked") == 0)
            case_restart_parked();
        else if (patched && strcmp(name, "eof") == 0)
            case_eof();
        else if (patched && strcmp(name, "uninit-parked") == 0)
            case_uninit_parked();
        else {
            fprintf(stderr, "unknown case %s for %s\n", name, variant);
            return 2;
        }
    }
    check(atomic_load(&reload_requests) == 0, "the feed requested an AO reload");
    return failures ? 1 : 0;
}
