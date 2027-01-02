// Forked from jarnedemeulemeester/libmpv-android v1.0.0 (MIT), file libmpv/src/main/cpp/main.cpp.
// Renamed to the VortX seam JNI symbol prefix. VortX additionally cleans partial creation and keeps
// final surface ownership inside native destruction so Java teardown cannot race a freed instance.
#include <jni.h>
#include <cstdlib>
#include <cstring>
#include <cstdio>
#include <ctime>
#include <clocale>
#include <atomic>
#include <thread>

#include <mpv/client.h>

#include <pthread.h>

extern "C" {
    // Upstream includes <libavcodec/jni.h> for these two. That is an FFmpeg (LGPL) header we do not
    // vendor, so the two symbols prepare_environment() uses are declared here with their EXACT
    // FFmpeg 8.1 prototypes (libavcodec/jni.h) instead; they link from this build's libavcodec.so.
    int av_jni_set_java_vm(void *vm, void *log_ctx);
    int av_jni_set_android_app_ctx(void *app_ctx, void *log_ctx);
}

#include "log.h"
#include "jni_utils.h"
#include "event.h"
#include "globals.h"

#define ARRAYLEN(a) (sizeof(a)/sizeof(a[0]))

// Update the JNI functions to accept a jlong parameter, which will be a
// pointer to the MPVInstance
extern "C" {
    jni_func(jlong, nativeCreate, jobject thiz, jobject appctx);
    jni_func(void, nativeInit, jlong instance);
    jni_func(void, nativeDestroy, jlong instance);
    jni_func(void, nativeCommand, jlong instance, jobjectArray jarray);
    jni_func(jboolean, nativeSeek, jlong instance, jlong milliseconds, jboolean relative);
    jni_func(jlong, nativeLoadFileWithEntryID, jlong instance, jstring jurl, jstring language);
};

static void prepare_environment(JNIEnv *env, MPVInstance* instance) {
    setlocale(LC_NUMERIC, "C");

    if (env->GetJavaVM(&instance->vm) == JNI_OK && instance->vm)
        av_jni_set_java_vm(instance->vm, nullptr);

    if (instance->appCtx)
        av_jni_set_android_app_ctx(instance->appCtx, nullptr);

    init_methods_cache(env);
}

void finalize_mpv_instance(JNIEnv *env, MPVInstance *instance) {
    if (instance->mpv) {
        mpv_terminate_destroy(instance->mpv);
        instance->mpv = nullptr;
    }
    if (instance->surface) {
        env->DeleteGlobalRef(instance->surface);
        instance->surface = nullptr;
    }
    if (instance->appCtx) {
        env->DeleteGlobalRef(instance->appCtx);
        instance->appCtx = nullptr;
    }
    if (instance->javaObject) {
        env->DeleteGlobalRef(instance->javaObject);
        instance->javaObject = nullptr;
    }
    delete instance;
}

jni_func(jlong, nativeCreate, jobject thiz, jobject appctx) {
    auto instance = new MPVInstance();
    instance->event_thread_id.store(0, std::memory_order_relaxed);
    instance->event_thread_request_exit = false;
    instance->teardown_request_complete = false;
    instance->event_thread_start_state = EVENT_THREAD_STARTING;
    instance->mpv = nullptr;
    instance->vm = nullptr;
    instance->surface = nullptr;
    instance->javaObject = env->NewGlobalRef(thiz);
    instance->appCtx = env->NewGlobalRef(appctx);
    if (!instance->javaObject || !instance->appCtx) {
        if (instance->appCtx)
            env->DeleteGlobalRef(instance->appCtx);
        if (instance->javaObject)
            env->DeleteGlobalRef(instance->javaObject);
        delete instance;
        return 0;
    }
    prepare_environment(env, instance);

    instance->mpv = mpv_create();
    if (!instance->mpv) {
        if (instance->appCtx)
            env->DeleteGlobalRef(instance->appCtx);
        if (instance->javaObject)
            env->DeleteGlobalRef(instance->javaObject);
        delete instance;
        return 0;
    }

    mpv_request_log_messages(instance->mpv, "v");
    return reinterpret_cast<jlong>(instance);
}

jni_func(void, nativeInit, jlong instance) {
    auto mpv_instance = reinterpret_cast<MPVInstance*>(instance);
    if (!mpv_instance->mpv) {
        die(env, "mpv is not created");
        return;
    }

    if (mpv_initialize(mpv_instance->mpv) < 0) {
        die(env, "mpv init failed");
        return;
    }

    mpv_instance->event_thread_request_exit = false;
    mpv_instance->teardown_request_complete = false;
    mpv_instance->event_thread_start_state = EVENT_THREAD_STARTING;
    pthread_t created_event_thread;
    if (pthread_create(&created_event_thread, nullptr, event_thread, mpv_instance) != 0) {
        mpv_instance->event_thread_id.store(0, std::memory_order_release);
        die(env, "thread create failed");
        return;
    }
    // Publish the pthread id before allowing the child to attach or dispatch callbacks. Without this
    // barrier, a newly scheduled child can reenter Java before nativeInit has finished publishing its
    // identity and relinquishing MPVInstance access.
    mpv_instance->event_thread_id.store(created_event_thread, std::memory_order_release);
    mpv_instance->event_thread_start_state.store(
        EVENT_THREAD_ID_PUBLISHED,
        std::memory_order_release);

    int start_state;
    while ((start_state = mpv_instance->event_thread_start_state.load(std::memory_order_acquire)) ==
        EVENT_THREAD_ID_PUBLISHED) {
        std::this_thread::yield();
    }
    if (start_state == EVENT_THREAD_JNI_ATTACH_FAILED) {
        pthread_join(created_event_thread, nullptr);
        mpv_instance->event_thread_id.store(0, std::memory_order_release);
        die(env, "event thread failed to attach to Java VM");
        return;
    }
    pthread_setname_np(created_event_thread, "event_thread");
    // This is nativeInit's final MPVInstance access. The child cannot enter mpv_wait_event or invoke
    // Java until it acquires this publication, so callback-driven destroy cannot free startup state.
    mpv_instance->event_thread_start_state.store(
        EVENT_THREAD_RUN_ALLOWED,
        std::memory_order_release);
}

jni_func(void, nativeDestroy, jlong instance) {
    auto mpv_instance = reinterpret_cast<MPVInstance*>(instance);
    if (!mpv_instance->mpv) {
        ALOGV("Cannot destroy mpv: mpv is not initialized");
        return;
    }

    const pthread_t event_thread_id =
        mpv_instance->event_thread_id.load(std::memory_order_acquire);
    if (event_thread_id == 0) {
        finalize_mpv_instance(env, mpv_instance);
        return;
    }

    // The event thread is the final-teardown owner whenever it exists. This makes a destroy requested
    // synchronously by a Java event listener safe: nativeDestroy only requests exit and returns, then the
    // event loop unwinds past CallVoidMethod before freeing mpv, GlobalRefs, and MPVInstance. For an
    // ordinary caller, copy the pthread id before wakeup and never dereference mpv_instance after wakeup;
    // the event thread may legally free it before pthread_join returns.
    mpv_instance->event_thread_request_exit = true;
    mpv_wakeup(mpv_instance->mpv);
    // Publish only after the last caller-side dereference. The awakened event thread is allowed to
    // finalize and delete MPVInstance as soon as this release-store becomes visible.
    mpv_instance->teardown_request_complete.store(true, std::memory_order_release);

    if (pthread_equal(pthread_self(), event_thread_id)) {
        const int detach_result = pthread_detach(event_thread_id);
        if (detach_result != 0)
            ALOGE("event thread self-detach failed (%d)", detach_result);
        return;
    }

    const int join_result = pthread_join(event_thread_id, nullptr);
    if (join_result != 0) {
        // Cleanup is still owned by the awakened event thread. A join failure must not fall through and
        // free state that the event loop can still touch. Do not probe the possibly stale pthread handle
        // with pthread_detach: modern bionic aborts the process for invalid non-null thread handles.
        ALOGE("event thread join failed (%d); deferred teardown remains event-thread owned", join_result);
    }
}

// One load command, never retried. Unknown/malformed return data disables metadata admission;
// it does not undo an otherwise successful load or manufacture a playback terminal.
jni_func(jlong, nativeLoadFileWithEntryID, jlong instance, jstring jurl, jstring language) {
    auto mpv_instance = reinterpret_cast<MPVInstance*>(instance);
    if (!mpv_instance || !mpv_instance->mpv || !jurl)
        return -1;
    // A single file-local mpv option. Never accept arbitrary option syntax from a track label.
    char hint[10] = "alang=";
    const jsize length = language ? env->GetStringLength(language) : 0;
    bool valid = length == 2 || length == 3;
    if (valid) {
        jchar code[3];
        env->GetStringRegion(language, 0, length, code);
        if (env->ExceptionCheck()) return -1;
        for (jsize i = 0; i < length; ++i) {
            if (code[i] < 'a' || code[i] > 'z') { valid = false; break; }
            hint[6 + i] = static_cast<char>(code[i]);
        }
    }
    const char *url = env->GetStringUTFChars(jurl, nullptr);
    if (!url)
        return -1;
    const char *arguments[] = { "loadfile", url, "replace", valid ? "-1" : nullptr, valid ? hint : nullptr, nullptr };
    mpv_node result{};
    const int status = mpv_command_ret(mpv_instance->mpv, arguments, &result);
    env->ReleaseStringUTFChars(jurl, url);
    jlong entry_id = -1;
    if (status >= 0 && result.format == MPV_FORMAT_NODE_MAP && result.u.list &&
        result.u.list->num >= 0 && result.u.list->num <= 64 &&
        result.u.list->keys && result.u.list->values) {
        bool found = false;
        for (int i = 0; i < result.u.list->num; ++i) {
            const char *key = result.u.list->keys[i];
            if (!key || std::strcmp(key, "playlist_entry_id") != 0)
                continue;
            const mpv_node &value = result.u.list->values[i];
            if (found || value.format != MPV_FORMAT_INT64 || value.u.int64 < 0) {
                entry_id = -1;
                break;
            }
            found = true;
            entry_id = static_cast<jlong>(value.u.int64);
        }
    }
    mpv_free_node_contents(&result);
    return entry_id;
}

static bool is_af_property(const char *property) {
    return property && (std::strcmp(property, "af") == 0 ||
                        std::strcmp(property, "options/af") == 0 ||
                        std::strcmp(property, "file-local-options/af") == 0);
}

static bool command_may_replace_af(const char *const *args, int count) {
    if (count < 1 || !args[0])
        return false;
    const char *name = args[0];
    if (std::strcmp(name, "af") == 0)
        return true;
    if (std::strcmp(name, "cycle-values") == 0 && count > 2 && args[1] &&
        std::strcmp(args[1], "!reverse") == 0 && is_af_property(args[2]))
        return true;
    if (count > 1 && is_af_property(args[1]) &&
        (std::strcmp(name, "set") == 0 || std::strcmp(name, "set_property") == 0 ||
         std::strcmp(name, "set_property_string") == 0 || std::strcmp(name, "add") == 0 ||
         std::strcmp(name, "cycle") == 0 || std::strcmp(name, "cycle-values") == 0 ||
         std::strcmp(name, "multiply") == 0 || std::strcmp(name, "change-list") == 0))
        return true;
    // Opaque profile/config/script routes can replace AF without naming it in this argument list.
    return std::strcmp(name, "apply-profile") == 0 || std::strcmp(name, "restore-profile") == 0 ||
        std::strcmp(name, "load-config-file") == 0 || std::strcmp(name, "load-script") == 0 ||
        std::strcmp(name, "script-message") == 0 || std::strcmp(name, "script-message-to") == 0 ||
        std::strcmp(name, "script-binding") == 0;
}

jni_func(jboolean, nativeSeek, jlong instance, jlong milliseconds, jboolean relative) {
    auto player = reinterpret_cast<MPVInstance*>(instance);
    if (!player || !player->mpv)
        return JNI_FALSE;
    char seconds[32];
    const int length = std::snprintf(seconds, sizeof(seconds), "%.3f", milliseconds / 1000.0);
    if (length < 0 || static_cast<size_t>(length) >= sizeof(seconds))
        return JNI_FALSE;
    const char *arguments[] = { "seek", seconds, relative ? "relative" : "absolute", nullptr };
    return mpv_command(player->mpv, arguments) >= 0 ? JNI_TRUE : JNI_FALSE;
}

jni_func(void, nativeCommand, jlong instance, jobjectArray jarray) {
    if (!jarray || env->ExceptionCheck())
        return;
    auto mpv_instance = reinterpret_cast<MPVInstance*>(instance);
    if (!mpv_instance || !mpv_instance->mpv) {
        ALOGE("Cannot run command: mpv is not initialized");
        return;
    }

    const char *arguments[128] = { nullptr };
    jstring stringRefs[128] = { nullptr };

    int len = env->GetArrayLength(jarray);
    if (env->ExceptionCheck())
        return;

    if (len >= ARRAYLEN(arguments)) {
        ALOGE("Cannot run command: too many arguments");
        return;
    }

    // Release only acquired chars/refs, including a partial iteration with a pending exception.
    const auto releaseArguments = [&]() {
        for (int i = 0; i < len; ++i) {
            if (arguments[i])
                env->ReleaseStringUTFChars(stringRefs[i], arguments[i]);
            if (stringRefs[i])
                env->DeleteLocalRef(stringRefs[i]);
        }
    };
    for (int i = 0; i < len; ++i) {
        stringRefs[i] = (jstring)env->GetObjectArrayElement(jarray, i);
        if (env->ExceptionCheck() || !stringRefs[i]) {
            releaseArguments();
            return;
        }
        arguments[i] = env->GetStringUTFChars(stringRefs[i], nullptr);
        if (env->ExceptionCheck() || !arguments[i]) {
            releaseArguments();
            return;
        }
    }

    const int status = mpv_command(mpv_instance->mpv, arguments);
    if (status >= 0 && command_may_replace_af(arguments, len))
        mpv_instance->session_audio_preset_owned = 0;

    releaseArguments();
}
