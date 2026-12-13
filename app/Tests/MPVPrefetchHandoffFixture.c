// Literal-loopback libmpv diagnostic for the binge prefetch handoff (BingePrefetchHandoff.swift), not an installed
// player or device test. No audible or visible output. It replays the controller's sequence against two synthetic
// episodes: arm (prefetch-playlist, keep-open, append), lower the read-ahead cap at cache eof, then at eof-reached
// rewrite VortX's per-load options and issue the same-URL replace before keep-open and prefetch-playlist go off.
// Modes: "vortx" and "vortx-resume" (the replace carries loadFile's per-file start= option) must reuse the open;
// "control-demuxer-change" and "control-wrong-url" must not, proving the fixture can see a dropped prefetch.
#include <mpv/client.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static int set(mpv_handle *m, const char *name, const char *value) {
    int status = mpv_set_property_string(m, name, value);
    printf("WRITE %s=%s status=%d\n", name, value, status);
    return status;
}

// The per-load writes MPVMetalViewController.loadFile issues before `loadfile replace` for a headerless,
// non-live, non-trailer source on the Mac: request identity, sidecar list, cache pause policy. configureLiveMode
// writes nothing when the live mode is unchanged, so it is absent here on purpose.
static int per_load_writes(mpv_handle *m) {
    mpv_node_list empty = {0};
    mpv_node fields = {.format = MPV_FORMAT_NODE_ARRAY, .u.list = &empty};
    int status = mpv_set_property(m, "http-header-fields", MPV_FORMAT_NODE, &fields);
    printf("WRITE http-header-fields=[] status=%d\n", status);
    if (status < 0) return status;
    if (set(m, "user-agent", "VortX") < 0 || set(m, "referrer", "") < 0) return -1;
    const char *clear[] = {"change-list", "audio-files", "clr", "", NULL};
    if (mpv_command(m, clear) < 0) return -1;
    if (set(m, "cache-pause-initial", "no") < 0 || set(m, "cache-pause-wait", "1") < 0) return -1;
    return 0;
}

// The writes loadFile issues after the replace: the applied read-ahead cap and the back buffer.
static int post_load_writes(mpv_handle *m) {
    return set(m, "demuxer-max-bytes", "512MiB") < 0 || set(m, "demuxer-max-back-bytes", "64MiB") < 0 ? -1 : 0;
}

static int replace(mpv_handle *m, const char *url, int resume) {
    const char *plain[] = {"loadfile", url, "replace", NULL};
    const char *resumed[] = {"loadfile", url, "replace", "-1", "start=1.000", NULL};
    return mpv_command(m, resume ? resumed : plain);
}

static int cache_eof(mpv_handle *m) {
    mpv_node node = {0};
    if (mpv_get_property(m, "demuxer-cache-state", MPV_FORMAT_NODE, &node) < 0) return 0;
    int eof = 0;
    if (node.format == MPV_FORMAT_NODE_MAP && node.u.list) {
        for (int i = 0; i < node.u.list->num; ++i) {
            mpv_node *value = &node.u.list->values[i];
            if (!strcmp(node.u.list->keys[i], "eof") && value->format == MPV_FORMAT_FLAG) eof = value->u.flag;
        }
    }
    mpv_free_node_contents(&node);
    return eof;
}

int main(int argc, char **argv) {
    if (argc != 4 || strncmp(argv[1], "http://127.0.0.1:", 17) || strncmp(argv[2], "http://127.0.0.1:", 17)) return 64;
    const char *mode = argv[3];
    int demuxer_change = !strcmp(mode, "control-demuxer-change");
    int wrong_url = !strcmp(mode, "control-wrong-url");
    int resume = !strcmp(mode, "vortx-resume");
    int expects_reuse = resume || !strcmp(mode, "vortx");
    if (!demuxer_change && !wrong_url && !expects_reuse) return 64;
    char other[1024];
    snprintf(other, sizeof(other), "%s?other", argv[2]);
    const char *handoff_url = wrong_url ? other : argv[2];

    mpv_handle *m = mpv_create();
    if (!m) return 65;
    // The pre-init options MPVTLSOptions and the controller set that bear on opening and caching (Mac, remote).
    const char *options[][2] = {{"config", "no"}, {"terminal", "no"}, {"vo", "null"}, {"ao", "null"},
        {"load-scripts", "no"}, {"resume-playback", "no"}, {"ytdl", "no"}, {"tls-verify", "yes"},
        {"stream-lavf-o", "tls_verify=1,reconnect=1,reconnect_streamed=1,reconnect_delay_max=7,multiple_requests=1"},
        {"demuxer-lavf-o", "tls_verify=1"}, {"demuxer-lavf-propagate-opts", "yes"}, {"network-timeout", "30"},
        {"cache", "yes"}, {"demuxer-readahead-secs", "300"}, {"demuxer-max-bytes", "512MiB"}};
    for (unsigned i = 0; i < sizeof(options) / sizeof(options[0]); ++i)
        if (mpv_set_option_string(m, options[i][0], options[i][1]) < 0) return 66;
    if (mpv_initialize(m) < 0) return 67;
    if (mpv_request_log_messages(m, "v") < 0) return 68;
    mpv_observe_property(m, 1, "eof-reached", MPV_FORMAT_FLAG);
    char *version = mpv_get_property_string(m, "mpv-version");
    printf("RUNTIME %s mode=%s\n", version ? version : "unavailable", mode);
    mpv_free(version);

    if (per_load_writes(m) < 0 || replace(m, argv[1], 0) < 0 || post_load_writes(m) < 0) return 69;
    int loaded = 0, armed = 0, lowered = 0, handed = 0, used = 0, dropped_options = 0, dropped_url = 0;
    double start = now(), handoff_at = 0, open_ms = -1;
    while (now() - start < 60) {
        mpv_event *event = mpv_wait_event(m, 0.1);
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *log = event->data;
            if (strstr(log->text, "refetch") || strstr(log->text, "keep-open")) {
                printf("LOG %.3f [%s] %s", now() - start, log->prefix, log->text);
            }
            if (strstr(log->text, "Using prefetched/prefetching URL.")) used = 1;
            if (strstr(log->text, "Dropping finished prefetch because demuxer options changed.")
                || strstr(log->text, "Aborting ongoing prefetch because demuxer options changed.")) dropped_options = 1;
            if (strstr(log->text, "prefetch of wrong URL.")) dropped_url = 1;
        } else if (event->event_id == MPV_EVENT_FILE_LOADED) {
            if (!loaded) {
                loaded = 1;
                printf("EVENT %.3f file-loaded episode=1\n", now() - start);
                // Arm: the controller's order, then the append whose entry id it records.
                if (set(m, "prefetch-playlist", "yes") < 0 || set(m, "keep-open", "always") < 0
                    || set(m, "keep-open-pause", "no") < 0) return 70;
                const char *append[] = {"loadfile", argv[2], "append", NULL};
                mpv_node result = {0};
                if (mpv_command_ret(m, append, &result) < 0) return 71;
                mpv_free_node_contents(&result);
                armed = 1;
            } else if (handed) {
                open_ms = (now() - handoff_at) * 1000;
                printf("EVENT %.3f file-loaded episode=2 open_ms=%.0f\n", now() - start, open_ms);
                break;
            }
        } else if (event->event_id == MPV_EVENT_PROPERTY_CHANGE && armed && !handed) {
            mpv_event_property *property = event->data;
            if (property->format == MPV_FORMAT_FLAG && *(int *)property->data) {
                printf("EVENT %.3f eof-reached kept-open\n", now() - start);
                if (per_load_writes(m) < 0) return 72;
                if (demuxer_change && set(m, "demuxer-lavf-o", "tls_verify=1,probesize=5000000") < 0) return 73;
                handoff_at = now();
                if (replace(m, handoff_url, resume) < 0) return 74;
                // Replace first, then the prefetch options off (BingePrefetchHandoff completeReplace).
                if (set(m, "keep-open", "no") < 0 || set(m, "prefetch-playlist", "no") < 0) return 75;
                if (post_load_writes(m) < 0) return 76;
                handed = 1;
            }
        } else if (event->event_id == MPV_EVENT_END_FILE && !handed && armed) {
            printf("EVENT %.3f end-file before handoff (keep-open did not hold)\n", now() - start);
            return 77;
        }
        if (armed && !lowered && !handed && cache_eof(m)) {
            // The controller lowers the read-ahead to the prefetch cap once the current file is fully cached.
            if (set(m, "demuxer-max-bytes", "128MiB") < 0) return 78;
            lowered = 1;
        }
    }
    printf("RESULT mode=%s armed=%d lowered=%d handed=%d used=%d droppedOptions=%d droppedURL=%d open_ms=%.0f\n",
           mode, armed, lowered, handed, used, dropped_options, dropped_url, open_ms);
    mpv_terminate_destroy(m);
    if (open_ms < 0) return 79;
    if (expects_reuse) return used && !dropped_options && !dropped_url ? 0 : 1;
    if (demuxer_change) return dropped_options && !used ? 0 : 1;
    return dropped_url && !used ? 0 : 1;
}
