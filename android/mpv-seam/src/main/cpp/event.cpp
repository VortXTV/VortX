// Forked from jarnedemeulemeester/libmpv-android v1.0.0 (MIT), file libmpv/src/main/cpp/event.cpp.
//
// Terminal payload transport (VortX audit W1-B / AND-PLY-01): upstream's event loop
// dispatches MPV_EVENT_END_FILE through the generic default branch, which forwards ONLY the event id
// and drops mpv_event->data -- so the Kotlin side can never learn WHY a file ended. This fork adds an
// explicit MPV_EVENT_END_FILE case that reads struct mpv_event_end_file and calls
// MpvSeam.eventEndFile(int reason, int error):
//   - reason is mpv_event_end_file.reason verbatim (client.h MPV_END_FILE_REASON_*: EOF=0, STOP=2,
//     QUIT=3, ERROR=4, REDIRECT=5; unknown future codes pass through untouched for fail-safe handling).
//   - error is .error when reason==MPV_END_FILE_REASON_ERROR, else 0. client.h documents .error as
//     present only for the ERROR reason, so other reasons deliberately carry 0 rather than a stale or
//     meaningless value.
// Event ORDERING IS PRESERVED: END_FILE still leaves mpv's per-client queue in FIFO order relative to
// START_FILE and every other event, which is what lets the Kotlin terminal reducer bind its
// replacement-suppression window to START_FILE. Defensive payload guards below preserve that valid-event
// protocol while dropping malformed/null native payloads instead of dereferencing them.
// START_FILE additionally carries its original 64-bit entry ID for metadata-only source ownership;
// its original generic notification still follows exactly once, preserving terminal ordering.
#include <jni.h>
#include <thread>

#include <mpv/client.h>

#include "globals.h"
#include "jni_utils.h"
#include "log.h"
#include "subtitle_reference.h"

// A Java observer must not poison mpv's long-lived native event thread. JNI leaves a thrown Java
// exception pending after CallVoidMethod; every later JNI call is then invalid until it is cleared.
// Log the failed callback, describe it for a device receipt, clear it, and drop only that event.
static void containJavaCallbackException(JNIEnv *env, const char *callback) {
    if (!env->ExceptionCheck())
        return;
    ALOGE("Java callback %s threw; dropping callback and continuing mpv event loop", callback);
    env->ExceptionDescribe();
    env->ExceptionClear();
}

static void sendPropertyUpdateToJava(JNIEnv *env, MPVInstance* instance, mpv_event_property *prop) {
    if (!prop || !prop->name)
        return;
    jstring jprop = env->NewStringUTF(prop->name);
    if (!jprop) {
        containJavaCallbackException(env, "eventProperty/name");
        return;
    }
    jstring jvalue = nullptr;
    switch (prop->format) {
    case MPV_FORMAT_NONE:
        env->CallVoidMethod(instance->javaObject, seam_MpvSeam_eventProperty_S, jprop);
        break;
    case MPV_FORMAT_FLAG:
        if (prop->data)
            env->CallVoidMethod(instance->javaObject, seam_MpvSeam_eventProperty_Sb, jprop, *(int*)prop->data);
        break;
    case MPV_FORMAT_INT64:
        if (prop->data)
            env->CallVoidMethod(instance->javaObject, seam_MpvSeam_eventProperty_Sl, jprop, *(int64_t*)prop->data);
        break;
    case MPV_FORMAT_DOUBLE:
        if (prop->data)
            env->CallVoidMethod(instance->javaObject, seam_MpvSeam_eventProperty_Sd, jprop, *(double*)prop->data);
        break;
    case MPV_FORMAT_STRING:
        if (prop->data && *(const char**)prop->data) {
            jvalue = env->NewStringUTF(*(const char**)prop->data);
            if (jvalue)
                env->CallVoidMethod(instance->javaObject, seam_MpvSeam_eventProperty_SS, jprop, jvalue);
        }
        break;
    default:
        ALOGV("sendPropertyUpdateToJava: Unknown property update format received in callback: %d!", prop->format);
        break;
    }
    containJavaCallbackException(env, "eventProperty");
    if (jprop)
        env->DeleteLocalRef(jprop);
    if (jvalue)
        env->DeleteLocalRef(jvalue);
}

static void sendEventToJava(JNIEnv *env, MPVInstance* instance, int event) {
    env->CallVoidMethod(instance->javaObject, seam_MpvSeam_event, event);
    containJavaCallbackException(env, "event");
}

static void sendEndFileToJava(JNIEnv *env, MPVInstance* instance, int reason, int error) {
    env->CallVoidMethod(instance->javaObject, seam_MpvSeam_eventEndFile_II, reason, error);
    containJavaCallbackException(env, "eventEndFile");
}

static void sendLogMessageToJava(JNIEnv *env, MPVInstance* instance, mpv_event_log_message *msg) {
    if (!msg || !msg->prefix || !msg->level || !msg->text)
        return;
    // filter the most obvious cases of invalid utf-8, since Java would choke on it
    const auto invalid_utf8 = [] (unsigned char c) {
        return c == 0xc0 || c == 0xc1 || c >= 0xf5;
    };
    for (int i = 0; msg->text[i]; i++) {
        if (invalid_utf8(static_cast<unsigned char>(msg->text[i])))
            return;
    }

    jstring jprefix = env->NewStringUTF(msg->prefix);
    jstring jtext = env->NewStringUTF(msg->text);

    if (jprefix && jtext) {
        env->CallVoidMethod(instance->javaObject, seam_MpvSeam_logMessage_SiS,
            jprefix, (jint) msg->log_level, jtext);
    }
    containJavaCallbackException(env, "logMessage");

    if (jprefix)
        env->DeleteLocalRef(jprefix);
    if (jtext)
        env->DeleteLocalRef(jtext);
}

void *event_thread(void *arg) {
    auto instance = static_cast<MPVInstance*>(arg);

    // pthread_create may schedule the child before returning to nativeInit. Wait until the parent has
    // published event_thread_id so neither startup nor a later destroy observes a half-started thread.
    while (instance->event_thread_start_state.load(std::memory_order_acquire) ==
        EVENT_THREAD_STARTING) {
        std::this_thread::yield();
    }

    JNIEnv *env = nullptr;
    acquire_jni_env(instance->vm, &env);
    if (!env) {
        ALOGE("failed to acquire java env");
        instance->event_thread_start_state.store(
            EVENT_THREAD_JNI_ATTACH_FAILED,
            std::memory_order_release);
        return nullptr;
    }
    instance->event_thread_start_state.store(EVENT_THREAD_JNI_READY, std::memory_order_release);

    // nativeInit still owns startup state after JNI attachment. It publishes RUN_ALLOWED only after its
    // last instance access, preventing an immediate queued event from reentering destroy too early.
    while (instance->event_thread_start_state.load(std::memory_order_acquire) ==
        EVENT_THREAD_JNI_READY) {
        std::this_thread::yield();
    }

    while (true) {
        mpv_event *mp_event;
        mpv_event_property *mp_property;
        mpv_event_log_message *msg;

        if (instance->event_thread_request_exit)
            break;

        mp_event = mpv_wait_event(instance->mpv, -1.0);

        if (instance->event_thread_request_exit)
            break;

        if (mp_event->event_id == MPV_EVENT_NONE)
            continue;

        switch (mp_event->event_id) {
        case MPV_EVENT_COMMAND_REPLY:
            // Deep-copy typed bounded reply data before the next wait invalidates this event.
            // Internal request completion survives ordinary observer removal during destroy.
            send_reference_reply(env, instance, mp_event);
            sendEventToJava(env, instance, mp_event->event_id); // preserve original generic FIFO event
            break;
        case MPV_EVENT_LOG_MESSAGE:
            msg = (mpv_event_log_message*)mp_event->data;
            if (msg && msg->prefix && msg->level && msg->text) {
                ALOGV("[%s:%s] %s", msg->prefix, msg->level, msg->text);
                sendLogMessageToJava(env, instance, msg);
            }
            break;
        case MPV_EVENT_PROPERTY_CHANGE:
            mp_property = (mpv_event_property*)mp_event->data;
            sendPropertyUpdateToJava(env, instance, mp_property);
            break;
        case MPV_EVENT_START_FILE: {
            const auto *start = static_cast<const mpv_event_start_file*>(mp_event->data);
            // A missing identity explicitly retires metadata; retain the original generic lifecycle
            // notification exactly once so terminal classification is not changed by this addition.
            const jlong entry_id = start ? static_cast<jlong>(start->playlist_entry_id) : -1;
            env->CallVoidMethod(instance->javaObject, seam_MpvSeam_eventStartFile_J, entry_id);
            containJavaCallbackException(env, "eventStartFile");
            sendEventToJava(env, instance, mp_event->event_id);
            break;
        }
        case MPV_EVENT_END_FILE: {
            // The W1-B payload seam. See the file comment: forward the real end-file reason, plus the
            // native error code for ERROR terminations only.
            mpv_event_end_file *end_file = (mpv_event_end_file*)mp_event->data;
            if (end_file && end_file->reason == MPV_END_FILE_REASON_REDIRECT) {
                // The inserted entries belong to this redirect only. Deliver one typed END_FILE
                // with the original entry and inserted range before any child START_FILE.
                env->CallVoidMethod(instance->javaObject, seam_MpvSeam_eventRedirect_JJI,
                    static_cast<jlong>(end_file->playlist_entry_id),
                    static_cast<jlong>(end_file->playlist_insert_id),
                    static_cast<jint>(end_file->playlist_insert_num_entries));
                containJavaCallbackException(env, "eventRedirect");
            } else if (end_file) {
                sendEndFileToJava(env, instance, (int)end_file->reason,
                    end_file->reason == MPV_END_FILE_REASON_ERROR ? (int)end_file->error : 0);
            }
            break;
        }
        default:
            ALOGV("event: %s\n", mpv_event_name(mp_event->event_id));
            sendEventToJava(env, instance, mp_event->event_id);
            break;
        }

        // A listener can synchronously call MpvSeam.destroy from inside CallVoidMethod. Stop before the
        // next wait and defer all final cleanup until the Java callback and JNI local-ref handling above
        // have fully unwound.
        if (instance->event_thread_request_exit)
            break;
    }

    // nativeDestroy sets the exit flag before mpv_wakeup. Do not delete mpv/MPVInstance until its
    // caller has completed the wakeup and every remaining instance dereference.
    while (!instance->teardown_request_complete.load(std::memory_order_acquire)) {
        std::this_thread::yield();
    }

    JavaVM *vm = instance->vm;
    finalize_mpv_instance(env, instance);
    vm->DetachCurrentThread();

    return nullptr;
}
