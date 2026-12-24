#include <errno.h>
#include <fcntl.h>
#include <jni.h>
#include <limits.h>
#include <linux/fs.h>
#include <string.h>
#include <sys/syscall.h>
#include <unistd.h>

// Use the same UTF-8 bytes as Android's file APIs, including supplementary characters.
static int path_bytes(JNIEnv *env, jbyteArray bytes, char *out, size_t capacity) {
    jsize length = (*env)->GetArrayLength(env, bytes);
    if (length <= 0 || (size_t)length >= capacity) return 0;
    (*env)->GetByteArrayRegion(env, bytes, 0, length, (jbyte *)out);
    if ((*env)->ExceptionCheck(env) || memchr(out, 0, (size_t)length)) return 0;
    out[length] = 0;
    return 1;
}

static int leaf(const char *name) {
    return !strchr(name, '/') && strcmp(name, ".") && strcmp(name, "..");
}

JNIEXPORT jint JNICALL
Java_com_vortx_android_engine_FirstFileInstall_renameNew(
        JNIEnv *env, jobject self, jbyteArray parent, jbyteArray source, jbyteArray destination) {
    (void)self;
    char directory[PATH_MAX], from[NAME_MAX + 1], to[NAME_MAX + 1];
    if (!parent || !source || !destination ||
        !path_bytes(env, parent, directory, sizeof(directory)) || directory[0] != '/' ||
        !path_bytes(env, source, from, sizeof(from)) || !leaf(from) ||
        !path_bytes(env, destination, to, sizeof(to)) || !leaf(to)) return -EINVAL;
    int fd = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return -errno;
    // Bionic exposes its renameat2 wrapper from API 30. The NDK syscall number is ABI-specific.
    // Never fall back to an overwriting rename or a partially written destination.
    long result = syscall(SYS_renameat2, fd, from, fd, to, RENAME_NOREPLACE);
    int error = errno;
    close(fd);
    if (result == 0) return 0;
    return error == EEXIST ? 1 : -error;
}
