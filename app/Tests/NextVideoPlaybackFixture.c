// A real libmpv player with silent audio and in-memory software video output.
#include "NextVideoPlaybackFixture.h"
#include <mpv/client.h>
#include <mpv/render.h>
#include <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { width = 320, height = 180, stride = width * 4 };
struct NVPlayer {
    mpv_handle *mpv;
    mpv_render_context *renderer;
    dispatch_queue_t queue;
    atomic_bool failed;
    atomic_int frames;
    uint8_t *pixels;
    uint64_t last;
    NVState state;
};

// The render thread must not block on synchronous client calls, even during seeks.
static void render(void *context) {
    NVPlayer *p = context;
    if (!(mpv_render_context_update(p->renderer) & MPV_RENDER_UPDATE_FRAME)) return;
    int size[] = {width, height}, wait = 0;
    size_t row = stride;
    mpv_render_param params[] = {
        {MPV_RENDER_PARAM_SW_SIZE, size}, {MPV_RENDER_PARAM_SW_FORMAT, "rgb0"},
        {MPV_RENDER_PARAM_SW_STRIDE, &row}, {MPV_RENDER_PARAM_SW_POINTER, p->pixels},
        {MPV_RENDER_PARAM_BLOCK_FOR_TARGET_TIME, &wait}, {0, NULL}
    };
    if (mpv_render_context_render(p->renderer, params) < 0) {
        atomic_store(&p->failed, true);
        return;
    }
    // Only count changed, non-blank frames. Never save pixels.
    uint64_t hash = 0;
    for (int i = 0; i < stride * height; i += 252) hash = hash * 65537 ^ p->pixels[i];
    if (hash && hash != p->last) atomic_fetch_add(&p->frames, 1);
    p->last = hash;
}

static void update(void *context) {
    NVPlayer *p = context;
    dispatch_async_f(p->queue, p, render);
}

static void detach(void *context) {
    NVPlayer *p = context;
    mpv_render_context_set_update_callback(p->renderer, NULL, NULL);
}

static void releaseRenderer(void *context) {
    NVPlayer *p = context;
    mpv_render_context_free(p->renderer);
}

void nvDestroy(NVPlayer *p) {
    if (p->renderer) {
        dispatch_sync_f(p->queue, p, detach);
        // Drain any update enqueued immediately before detachment.
        dispatch_sync_f(p->queue, p, releaseRenderer);
    }
    if (p->queue) dispatch_release(p->queue);
    if (p->mpv) mpv_terminate_destroy(p->mpv);
    free(p->pixels);
    free(p);
}

NVPlayer *nvCreate(bool smallCache, bool uhd) {
    NVPlayer *p = calloc(1, sizeof(*p));
    if (!p) return NULL;
    atomic_init(&p->frames, 0);
    atomic_init(&p->failed, false);
    p->queue = dispatch_queue_create("next-video.render", DISPATCH_QUEUE_SERIAL);
    if (!p->queue) goto fail;
    p->mpv = mpv_create();
    if (!p->mpv || posix_memalign((void **)&p->pixels, 64, stride * height + 64)) goto fail;
    const char *options[][2] = {
        {"config", "no"}, {"terminal", "no"}, {"load-scripts", "no"}, {"ytdl", "no"},
        {"resume-playback", "no"}, {"audio-file-auto", "no"}, {"sub-auto", "no"},
        {"idle", "yes"}, {"ao", "null"}, {"vo", "libmpv"}, {"hwdec", uhd ? "videotoolbox-copy" : "no"},
        {"speed", uhd ? "1" : "2"},
        {"prefetch-playlist", "no"}, {"network-timeout", "5"}, {"cache", "yes"},
        {"cache-pause-initial", "no"}, {"cache-pause-wait", "1"}, {"demuxer-readahead-secs", "300"},
        {"demuxer-max-bytes", smallCache ? "192KiB" : "512MiB"},
        {"demuxer-max-back-bytes", smallCache ? "32KiB" : "64MiB"}
    };
    for (size_t i = 0; i < sizeof(options) / sizeof(*options); ++i) {
        if (mpv_set_option_string(p->mpv, options[i][0], options[i][1]) < 0) goto fail;
    }
    if (mpv_initialize(p->mpv) < 0) goto fail;
    mpv_render_param params[] = {{MPV_RENDER_PARAM_API_TYPE, MPV_RENDER_API_TYPE_SW}, {0, NULL}};
    if (mpv_render_context_create(&p->renderer, p->mpv, params) < 0) goto fail;
    mpv_render_context_set_update_callback(p->renderer, update, p);
    const char *first[] = {"loadfile", "synthetic.mkv", "replace", NULL};
    if (mpv_command(p->mpv, first) >= 0) return p;
fail:
    nvDestroy(p);
    return NULL;
}

bool nvPoll(NVPlayer *p, NVState *state) {
    NVState *s = &p->state;
    mpv_event *event;
    while ((event = mpv_wait_event(p->mpv, 0))->event_id != MPV_EVENT_NONE) {
        switch (event->event_id) {
        case MPV_EVENT_START_FILE: s->starts++; atomic_store(&p->frames, 0); break;
        case MPV_EVENT_FILE_LOADED: s->loads++; break;
        case MPV_EVENT_PLAYBACK_RESTART: s->restarts++; break;
        case MPV_EVENT_SEEK: s->seeks++; break;
        case MPV_EVENT_END_FILE: {
            int reason = ((mpv_event_end_file *)event->data)->reason;
            if (reason == MPV_END_FILE_REASON_EOF) s->ends++;
            else if (reason != MPV_END_FILE_REASON_STOP) return false;
            break;
        }
        case MPV_EVENT_SHUTDOWN: case MPV_EVENT_QUEUE_OVERFLOW: return false;
        default: break;
        }
    }
    if (atomic_load(&p->failed)) return false;
    s->frames = atomic_load(&p->frames);
    int paused = 0;
    if (mpv_get_property(p->mpv, "time-pos", MPV_FORMAT_DOUBLE, &s->position) < 0) s->position = -1;
    if (mpv_get_property(p->mpv, "duration", MPV_FORMAT_DOUBLE, &s->duration) < 0) s->duration = -1;
    mpv_get_property(p->mpv, "paused-for-cache", MPV_FORMAT_FLAG, &paused);
    s->buffering = paused != 0;
    *state = *s;
    return true;
}

bool nvStillReading(NVPlayer *p) {
    mpv_node node = {0};
    if (mpv_get_property(p->mpv, "demuxer-cache-state", MPV_FORMAT_NODE, &node) < 0) return false;
    bool reading = false;
    if (node.format == MPV_FORMAT_NODE_MAP) {
        for (int i = 0; i < node.u.list->num; ++i) {
            mpv_node value = node.u.list->values[i];
            if (!strcmp(node.u.list->keys[i], "eof") && value.format == MPV_FORMAT_FLAG)
                reading = !value.u.flag;
        }
    }
    mpv_free_node_contents(&node);
    return reading;
}

bool nvHasAudio(NVPlayer *p, const char *language) {
    char *selected = mpv_get_property_string(p->mpv, "current-tracks/audio/lang");
    if (!selected) return false;
    bool matches = strcmp(selected, language) == 0;
    mpv_free(selected);
    return matches;
}

bool nvNewTitle(NVPlayer *p) {
    const char *args[] = {"loadfile", "synthetic.mkv", "replace", NULL};
    return mpv_command(p->mpv, args) >= 0;
}

bool nvReplace(NVPlayer *p, const char *url, const char *fileOptions) {
    const char *args[] = {"loadfile", url, "replace", "-1", fileOptions, NULL};
    return !strncmp(url, "http://127.0.0.1:", 17) &&
        mpv_set_property_string(p->mpv, "speed", "1") >= 0 && mpv_command(p->mpv, args) >= 0;
}

bool nvSeek(NVPlayer *p, double seconds) {
    char position[32];
    snprintf(position, sizeof(position), "%.3f", seconds);
    const char *args[] = {"seek", position, "absolute+exact", NULL};
    return mpv_command(p->mpv, args) >= 0;
}
