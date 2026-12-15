// Literal-loopback libmpv diagnostic for the binge prefetch handoff (BingePrefetchHandoff.swift), not an installed
// player or device test. No audible or visible output. It replays the controller's sequence against two synthetic
// episodes: arm (prefetch-playlist, keep-open, append), lower the read-ahead cap at cache eof, then at eof-reached
// rewrite VortX's per-load options and issue the same-URL replace before keep-open and prefetch-playlist go off.
// Modes: "vortx" and "vortx-resume" (the replace carries loadFile's per-file start= option) must reuse the open;
// "control-demuxer-change" and "control-wrong-url" must not, proving the fixture can see a dropped prefetch.
// "disarm-at-eof" arms, lets mpv start the prefetch, and at eof-reached disarms in the controller's order (the
// appended entry removed FIRST, then keep-open and prefetch-playlist off): mpv must end the file once with
// END_FILE eof and never start the appended entry. "unarmed-end" never arms: the file ends once with END_FILE eof.
// For those two the probe sends a marker request at the disarm, so the runner can check the server log for any
// open of the appended URL after it. "truncated-end", "truncated-skip-end" and "truncated-skip-unarmed" end a
// truncated source early (issue 223): see truncated() below.
#include <mpv/client.h>
#include <arpa/inet.h>
#include <math.h>
#include <netinet/in.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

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

// One GET of /mark-<what> on the fixture server, answered before this returns, so the server log orders it
// against every request mpv makes before and after.
static int mark(const char *base, const char *what) {
    int port = atoi(base + 17);
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0 || port <= 0) return -1;
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    char request[128];
    int length = snprintf(request, sizeof(request),
                          "GET /mark-%s HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n", what);
    int status = connect(fd, (struct sockaddr *)&address, sizeof(address)) < 0
        || write(fd, request, (size_t)length) != length ? -1 : 0;
    char reply[256];
    while (status == 0 && read(fd, reply, sizeof(reply)) > 0) {}
    close(fd);
    printf("MARK %s status=%d\n", what, status);
    return status;
}

// playlist-remove takes an index: find the appended entry by the id loadfile returned, as the controller does.
static int remove_entry(mpv_handle *m, int64_t id) {
    int64_t count = 0;
    if (mpv_get_property(m, "playlist-count", MPV_FORMAT_INT64, &count) < 0) return -1;
    for (int64_t index = 0; index < count; ++index) {
        char name[64];
        int64_t entry = -1;
        snprintf(name, sizeof(name), "playlist/%lld/id", (long long)index);
        if (mpv_get_property(m, name, MPV_FORMAT_INT64, &entry) < 0 || entry != id) continue;
        char text[32];
        snprintf(text, sizeof(text), "%lld", (long long)index);
        const char *remove[] = {"playlist-remove", text, NULL};
        int status = mpv_command(m, remove);
        printf("WRITE playlist-remove index=%s id=%lld status=%d\n", text, (long long)id, status);
        return status;
    }
    return -1;
}

static int64_t entry_id(mpv_node *result) {
    if (result->format != MPV_FORMAT_NODE_MAP || !result->u.list) return -1;
    for (int i = 0; i < result->u.list->num; ++i) {
        mpv_node *value = &result->u.list->values[i];
        if (!strcmp(result->u.list->keys[i], "playlist_entry_id") && value->format == MPV_FORMAT_INT64)
            return value->u.int64;
    }
    return -1;
}

// The end of a file the app did not hand off: "disarm-at-eof" (arm, then the controller's disarm at eof-reached)
// and "unarmed-end". Exactly one START_FILE (the playing file) and one END_FILE, with reason eof.
static int end_without_handoff(mpv_handle *m, const char *base, const char *appended, int arm, double start) {
    int loaded = 0, armed = 0, disarmed = 0, starts = 0, ends = 0, eof_ends = 0;
    int64_t entry = -1;
    double ended_at = 0;
    while (now() - start < 30) {
        mpv_event *event = mpv_wait_event(m, 0.1);
        if (event->event_id == MPV_EVENT_SHUTDOWN) break;
        if (event->event_id == MPV_EVENT_START_FILE) {
            starts += 1;
            printf("EVENT %.3f start-file count=%d\n", now() - start, starts);
        } else if (event->event_id == MPV_EVENT_FILE_LOADED && !loaded) {
            loaded = 1;
            printf("EVENT %.3f file-loaded episode=1\n", now() - start);
            if (arm) {
                if (set(m, "prefetch-playlist", "yes") < 0 || set(m, "keep-open", "always") < 0
                    || set(m, "keep-open-pause", "no") < 0) return 80;
                const char *append[] = {"loadfile", appended, "append", NULL};
                mpv_node result = {0};
                if (mpv_command_ret(m, append, &result) < 0) return 81;
                entry = entry_id(&result);
                mpv_free_node_contents(&result);
                if (entry < 0) return 82;
                armed = 1;
            }
        } else if (event->event_id == MPV_EVENT_PROPERTY_CHANGE && armed && !disarmed) {
            mpv_event_property *property = event->data;
            if (property->format == MPV_FORMAT_FLAG && *(int *)property->data) {
                printf("EVENT %.3f eof-reached kept-open\n", now() - start);
                if (mark(base, "disarm") < 0) return 83;
                // The controller's disarm: the entry goes FIRST, or keep-open=no would let mpv advance into it.
                if (remove_entry(m, entry) < 0) return 84;
                if (set(m, "keep-open", "no") < 0 || set(m, "prefetch-playlist", "no") < 0) return 85;
                disarmed = 1;
            }
        } else if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *end = event->data;
            ends += 1;
            if (end->reason == MPV_END_FILE_REASON_EOF) eof_ends += 1;
            ended_at = now();
            printf("EVENT %.3f end-file reason=%d count=%d\n", now() - start, (int)end->reason, ends);
        }
        // Wait past the end for a late START_FILE of the appended entry or a second end.
        if (ended_at > 0 && now() - ended_at > 1.5) break;
    }
    printf("RESULT armed=%d disarmed=%d starts=%d ends=%d eofEnds=%d\n", armed, disarmed, starts, ends, eof_ends);
    if (arm && !disarmed) return 86;
    return starts == 1 && ends == 1 && eof_ends == 1 ? 0 : 1;
}

// The truncated modes play /gone.mkv, a source that stops serving at half its bytes (issue 223's early end).
// "truncated-end" arms and plays to the cut. "truncated-skip-end" arms and skips past the cut, with a small cache
// standing in for a long episode whose end lies far outside the cached range: holding the file open with no frame
// left on screen, mpv seeks to the end by itself and time-pos reads the duration. "truncated-skip-unarmed" makes
// the same skip unarmed: END_FILE eof, and no seek of mpv's own. Each reports the position the controller's
// kept-open rule (MPVKeptOpenPositionPolicy) leaves for the premature-end guard: while armed, a time-pos sample of
// a seek the probe did not issue is dropped before the next playback restart and whenever it reads the last 0.5 s.
// Every position that rule delivers, the last one included, and the skip target must stay short of the duration by
// more than the guard's 2 s minimum tail tolerance.
static int truncated(mpv_handle *m, const char *base, const char *appended, int arm, int skip, double start) {
    int loaded = 0, armed = 0, disarmed = 0, starts = 0, ends = 0, eof_ends = 0, held = 1;
    int skipped = 0, own_seek_pending = 0, after_own_seek = 0, mpv_seeks = 0, after_mpv_seek = 0, in_mpv_seek = 0;
    int64_t entry = -1;
    double duration = -1, raw_pos = -1, guard_pos = -1, guard_max = -1, skip_pos = -1, mpv_seek_pos = -1;
    double raw_at_end = -1, guard_at_end = -1, restarted_at = 0, ended_at = 0;
    while (now() - start < 30) {
        mpv_event *event = mpv_wait_event(m, 0.1);
        if (event->event_id == MPV_EVENT_SHUTDOWN) break;
        if (event->event_id == MPV_EVENT_LOG_MESSAGE) {
            mpv_event_log_message *log = event->data;
            if (strstr(log->text, "last frame")) printf("LOG %.3f [%s] %s", now() - start, log->prefix, log->text);
        } else if (event->event_id == MPV_EVENT_START_FILE) {
            starts += 1;
            printf("EVENT %.3f start-file count=%d\n", now() - start, starts);
        } else if (event->event_id == MPV_EVENT_FILE_LOADED && !loaded) {
            loaded = 1;
            printf("EVENT %.3f file-loaded episode=1\n", now() - start);
            if (arm) {
                if (set(m, "prefetch-playlist", "yes") < 0 || set(m, "keep-open", "always") < 0
                    || set(m, "keep-open-pause", "no") < 0) return 100;
                const char *append[] = {"loadfile", appended, "append", NULL};
                mpv_node result = {0};
                if (mpv_command_ret(m, append, &result) < 0) return 101;
                entry = entry_id(&result);
                mpv_free_node_contents(&result);
                if (entry < 0) return 102;
                armed = 1;
            }
        } else if (event->event_id == MPV_EVENT_PLAYBACK_RESTART) {
            if (!restarted_at) restarted_at = now();
            in_mpv_seek = 0;
        } else if (event->event_id == MPV_EVENT_SEEK) {
            if (own_seek_pending) {
                own_seek_pending = 0;
                after_own_seek = 1;
                after_mpv_seek = 0;
            } else if (skipped) {
                mpv_seeks += 1;
                after_mpv_seek = 1;
                in_mpv_seek = 1;
                printf("EVENT %.3f seek not issued by the probe count=%d\n", now() - start, mpv_seeks);
            }
        } else if (event->event_id == MPV_EVENT_PROPERTY_CHANGE) {
            mpv_event_property *property = event->data;
            if (!strcmp(property->name, "duration") && property->format == MPV_FORMAT_DOUBLE) {
                duration = *(double *)property->data;
            } else if (!strcmp(property->name, "time-pos") && property->format == MPV_FORMAT_DOUBLE) {
                raw_pos = *(double *)property->data;
                if (after_own_seek && skip_pos < 0) skip_pos = raw_pos;
                if (after_mpv_seek && mpv_seek_pos < 0) mpv_seek_pos = raw_pos;
                int dropped = armed && !disarmed && after_mpv_seek && (in_mpv_seek || raw_pos >= duration - 0.5);
                if (!dropped) guard_pos = raw_pos;
                if (!dropped && raw_pos > guard_max) guard_max = raw_pos;
            } else if (!strcmp(property->name, "eof-reached") && property->format == MPV_FORMAT_FLAG
                       && *(int *)property->data && armed && !disarmed) {
                raw_at_end = raw_pos;
                guard_at_end = guard_pos;
                printf("EVENT %.3f eof-reached kept-open time-pos=%.3f guarded=%.3f\n", now() - start, raw_pos, guard_pos);
                if (mark(base, "disarm") < 0) return 103;
                if (remove_entry(m, entry) < 0) return 104;
                if (set(m, "keep-open", "no") < 0 || set(m, "prefetch-playlist", "no") < 0) return 105;
                disarmed = 1;
            }
        } else if (event->event_id == MPV_EVENT_END_FILE) {
            mpv_event_end_file *end = event->data;
            ends += 1;
            if (end->reason == MPV_END_FILE_REASON_EOF) eof_ends += 1;
            if (armed && !disarmed) held = 0;
            if (!arm) {
                raw_at_end = raw_pos;
                guard_at_end = guard_pos;
            }
            ended_at = now();
            printf("EVENT %.3f end-file reason=%d count=%d\n", now() - start, (int)end->reason, ends);
        }
        if (skip && !skipped && restarted_at > 0 && now() - restarted_at > 1.0) {
            // The player's skip button: a relative (keyframe) seek, as MPVMetalViewController.seekRelative sends.
            const char *seek[] = {"seek", "6.0", "relative", NULL};
            int status = mpv_command(m, seek);
            printf("SEEK %.3f relative=6.0 status=%d\n", now() - start, status);
            if (status < 0) return 106;
            skipped = 1;
            own_seek_pending = 1;
        }
        if (ended_at > 0 && now() - ended_at > 1.5) break;
    }
    printf("RESULT armed=%d disarmed=%d held=%d starts=%d ends=%d eofEnds=%d duration=%.3f skip=%.3f mpvSeeks=%d "
           "mpvSeekPos=%.3f rawAtEnd=%.3f guardedAtEnd=%.3f guardedMax=%.3f\n", armed, disarmed, held, starts, ends,
           eof_ends, duration, skip_pos, mpv_seeks, mpv_seek_pos, raw_at_end, guard_at_end, guard_max);
    const double tolerance = 2.0;
    if (duration <= 0 || starts != 1 || ends != 1 || eof_ends != 1) return 1;
    if (arm && (!disarmed || !held)) return 107;
    if (guard_at_end < 0 || guard_at_end >= duration - tolerance) return 108;
    // mpv may still decode on from an earlier cached keyframe after its own seek, so the last position alone can
    // look short; no delivered sample, progress included, may read the end.
    if (guard_max >= duration - tolerance) return 113;
    if (skip && (skip_pos < 0 || skip_pos >= duration - tolerance)) return 109;
    // The shape the kept-open rule exists for: mpv's own seek reads the duration. Unarmed it never happens.
    if (skip && arm && (mpv_seeks < 1 || fabs(mpv_seek_pos - duration) > 0.05)) return 110;
    if (!arm && mpv_seeks != 0) return 111;
    if (!skip && raw_at_end >= duration - tolerance) return 112;
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 4 || strncmp(argv[1], "http://127.0.0.1:", 17) || strncmp(argv[2], "http://127.0.0.1:", 17)) return 64;
    const char *mode = argv[3];
    int demuxer_change = !strcmp(mode, "control-demuxer-change");
    int wrong_url = !strcmp(mode, "control-wrong-url");
    int resume = !strcmp(mode, "vortx-resume");
    int expects_reuse = resume || !strcmp(mode, "vortx");
    int disarm_at_eof = !strcmp(mode, "disarm-at-eof");
    int unarmed_end = !strcmp(mode, "unarmed-end");
    int truncated_end = !strcmp(mode, "truncated-end");
    int truncated_skip = !strcmp(mode, "truncated-skip-end");
    int truncated_unarmed = !strcmp(mode, "truncated-skip-unarmed");
    int truncated_mode = truncated_end || truncated_skip || truncated_unarmed;
    if (!demuxer_change && !wrong_url && !expects_reuse && !disarm_at_eof && !unarmed_end && !truncated_mode) return 64;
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
    if (truncated_mode) {
        // The controller's order: time-pos and duration are observed before eof-reached.
        mpv_observe_property(m, 2, "time-pos", MPV_FORMAT_DOUBLE);
        mpv_observe_property(m, 3, "duration", MPV_FORMAT_DOUBLE);
    }
    mpv_observe_property(m, 1, "eof-reached", MPV_FORMAT_FLAG);
    char *version = mpv_get_property_string(m, "mpv-version");
    printf("RUNTIME %s mode=%s\n", version ? version : "unavailable", mode);
    mpv_free(version);

    if (per_load_writes(m) < 0 || replace(m, argv[1], 0) < 0 || post_load_writes(m) < 0) return 69;
    if (disarm_at_eof || unarmed_end) {
        int status = end_without_handoff(m, argv[1], argv[2], disarm_at_eof, now());
        mpv_terminate_destroy(m);
        return status;
    }
    if (truncated_mode) {
        // A small cache stands in for a long episode: the end of the file lies far outside the cached range.
        if (truncated_skip || truncated_unarmed) {
            if (set(m, "demuxer-max-bytes", "32KiB") < 0 || set(m, "demuxer-max-back-bytes", "16KiB") < 0
                || set(m, "demuxer-readahead-secs", "0.5") < 0) return 99;
        }
        int status = truncated(m, argv[1], argv[2], !truncated_unarmed, !truncated_end, now());
        mpv_terminate_destroy(m);
        return status;
    }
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
