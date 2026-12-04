#include "vd_capability.h"
#include "vdhs_module_config.h"
#include <android/log.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/system_properties.h>
#include <unistd.h>

namespace {
constexpr const char* kTag = "vdhs-capability";
constexpr size_t kMaxDex = 512 * 1024;
constexpr size_t kMaxPayloadFileBytes = 16u * 1024u * 1024u;
constexpr size_t kMaxModeFileBytes = 4096u;
unsigned char* dex_bytes;
size_t dex_size;
bool requested;
bool explicit_request;
jobject retained_loader, retained_bytes;

bool read_exact(int fd, void* data, size_t length) {
    auto* output = static_cast<unsigned char*>(data);
    while (length) {
        ssize_t count = read(fd, output, length);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return false;
        output += count; length -= static_cast<size_t>(count);
    }
    return true;
}

bool small_file(int directory, const char* name, char* text, size_t capacity, bool* missing) {
    *missing = false;
    int fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) { *missing = errno == ENOENT; return false; }
    struct stat st {};
    bool valid = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == 0 &&
                 (st.st_mode & 0022) == 0 && st.st_size > 0 && static_cast<size_t>(st.st_size) < capacity;
    if (valid) {
        valid = read_exact(fd, text, static_cast<size_t>(st.st_size));
        if (valid) text[st.st_size] = 0;
    }
    close(fd);
    return valid;
}

void saved_request(char* reply) {
    *reply = 'E';
    char setting[32]; bool missing;
    bool saved = small_file(AT_FDCWD, "/data/adb/vdhs-vd-capability/requested", setting, sizeof setting, &missing);
    if (!saved && !missing) return;
    if (missing) *reply = 'M';
    else if (!strcmp(setting, "VDC2 0\n")) *reply = '0';
    else if (!strcmp(setting, "VDC2 1\n")) *reply = '1';
}

bool full_mode(int directory) {
    int fd = openat(directory, "payload/mode.txt", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return errno == ENOENT;
    struct stat st {};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != 0 || (st.st_mode & 0022) ||
        st.st_size < 0 || static_cast<unsigned long long>(st.st_size) > kMaxModeFileBytes) {
        close(fd);
        return false;
    }
    FILE* stream = fdopen(fd, "r");
    if (!stream) { close(fd); return false; }
    int mode = vdhs_config_read(stream, 2);
    bool valid = !ferror(stream) && mode == 2;
    fclose(stream);
    return valid;
}

bool payload_ready(int directory, const char* name, bool native) {
    int fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return false;
    struct stat st {};
    unsigned char header[20] {};
    bool valid = fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == 0 &&
                 (st.st_mode & 0022) == 0 && st.st_size > 512 &&
                 static_cast<unsigned long long>(st.st_size) <= kMaxPayloadFileBytes &&
                 read_exact(fd, header, sizeof header);
    close(fd);
    if (!valid) return false;
    return native ? (!memcmp(header, "\177ELF", 4) && header[4] == 2 && header[5] == 1 && header[18] == 183 && header[19] == 0) :
                    (header[0] == 'M' && header[1] == 'Z');
}

bool checked(JNIEnv* env, const char* step) {
    if (!env->ExceptionCheck()) return true;
    env->ExceptionClear();
    __android_log_print(ANDROID_LOG_ERROR, kTag, "DEX bootstrap failed at %s; capability not confirmed", step);
    return false;
}
} // namespace

void vd_capability_companion(int client) {
    // The callback borrows Magisk's socket; no paths or commands arrive from the peer.
    char reply;
    errno = 0;
    saved_request(&reply);
    if (reply == 'E') {
        __android_log_print(ANDROID_LOG_ERROR, kTag, "stage=saved-request errno=%d; helper skipped", errno);
    }
    if (send(client, &reply, 1, MSG_NOSIGNAL | MSG_DONTWAIT) != 1) {
        __android_log_print(ANDROID_LOG_ERROR, kTag, "stage=companion-send errno=%d", errno);
    }
}

bool vd_capability_prepare(int directory) {
    if (dex_bytes) { free(dex_bytes); dex_bytes = nullptr; dex_size = 0; }
    requested = true;
    explicit_request = false;
    return directory >= 0 && full_mode(directory) &&
           payload_ready(directory, "payload/libvdhs.so", true) && payload_ready(directory, "payload/VdHsMod.dll", false);
}

void vd_capability_capture(int directory, int companion) {
    if (companion < 0) {
        __android_log_print(ANDROID_LOG_ERROR, kTag, "stage=companion-connect errno=%d; helper skipped", errno);
        return;
    }
    pollfd wait {companion, POLLIN, 0};
    int ready = poll(&wait, 1, 1000);
    char reply = 'E';
    ssize_t count = -1;
    int error = ready == 0 ? ETIMEDOUT : errno;
    if (ready > 0) {
        count = recv(companion, &reply, 1, MSG_DONTWAIT);
        error = count < 0 ? errno : EIO;
    }
    close(companion);
    if (count != 1 || (reply != 'M' && reply != '0' && reply != '1')) {
        __android_log_print(ANDROID_LOG_ERROR, kTag, "stage=companion-reply errno=%d; helper skipped", error);
        return;
    }
    if (reply == '0') { requested = false; explicit_request = true; }
    else if (reply == '1') { requested = true; explicit_request = true; }
    if (reply == 'M') {
        char setting[32]; bool missing;
        errno = 0;
        if (small_file(directory, "vd-capability.txt", setting, sizeof setting, &missing)) {
            if (!strcmp(setting, "VDC2 0\n")) { requested = false; explicit_request = true; }
            else if (!strcmp(setting, "VDC2 1\n")) { requested = true; explicit_request = true; }
            else {
                __android_log_print(ANDROID_LOG_ERROR, kTag, "stage=module-request errno=0; helper skipped");
                return;
            }
        } else if (!missing) {
            __android_log_print(ANDROID_LOG_ERROR, kTag, "stage=module-request errno=%d; helper skipped", errno);
            return;
        }
    }
    int fd = openat(directory, "capability/classes.dex", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) {
        __android_log_print(ANDROID_LOG_ERROR, kTag, "stage=dex-open errno=%d; helper skipped", errno);
        return;
    }
    struct stat st {};
    if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == 0 && (st.st_mode & 0022) == 0 &&
        st.st_size >= 112 && static_cast<size_t>(st.st_size) <= kMaxDex) {
        auto* bytes = static_cast<unsigned char*>(malloc(static_cast<size_t>(st.st_size)));
        if (bytes && read_exact(fd, bytes, static_cast<size_t>(st.st_size)) && !memcmp(bytes, "dex\n", 4)) {
            dex_bytes = bytes; dex_size = static_cast<size_t>(st.st_size);
        } else free(bytes);
    }
    close(fd);
}

static void bootstrap(JNIEnv* env) {
    if (env->PushLocalFrame(32) != JNI_OK) { checked(env, "local frame"); free(dex_bytes); dex_bytes = nullptr; dex_size = 0; return; }
    // Match Java's Build.VERSION.SDK_INT and Build.FINGERPRINT directly via JNI (no PROP_VALUE_MAX truncation)
    // before loading the helper DEX. Default-on stays limited to the verified build; other eligible
    // PICO 4 / 4 Pro Android 10 builds start disabled until explicitly opted in with coldstart.sh enable.
    bool start_enabled = requested;
    auto check_firmware = [&]() -> bool {
        jclass ver_cls = env->FindClass("android/os/Build$VERSION");
        if (!checked(env, "Build.VERSION") || !ver_cls) return false;
        jfieldID sdk_fid = env->GetStaticFieldID(ver_cls, "SDK_INT", "I");
        if (!checked(env, "SDK_INT field") || !sdk_fid) return false;
        if (env->GetStaticIntField(ver_cls, sdk_fid) != 29) return false;
        jclass build_cls = env->FindClass("android/os/Build");
        if (!checked(env, "Build") || !build_cls) return false;
        jfieldID fp_fid = env->GetStaticFieldID(build_cls, "FINGERPRINT", "Ljava/lang/String;");
        if (!checked(env, "FINGERPRINT field") || !fp_fid) return false;
        auto fp_obj = static_cast<jstring>(env->GetStaticObjectField(build_cls, fp_fid));
        if (!checked(env, "FINGERPRINT value") || !fp_obj) return false;
        const char* raw = env->GetStringUTFChars(fp_obj, nullptr);
        if (!raw) return false;
        constexpr const char* kVerified =
            "Pico/Phoenix/PICOA8110:10/5.13.7/smartcm.1761755159:user/dev-keys";
        bool verified = strcmp(raw, kVerified) == 0;
        bool eligible = false;
        size_t len = strlen(raw);
        if (len >= 5 && (raw[0] == 'P' || raw[0] == 'p') && (raw[1] == 'i' || raw[1] == 'I') &&
            (raw[2] == 'c' || raw[2] == 'C') && (raw[3] == 'o' || raw[3] == 'O') && raw[4] == '/') {
            char* lower = static_cast<char*>(malloc(len + 1));
            if (lower) {
                for (size_t i = 0; i < len; ++i) {
                    unsigned char c = static_cast<unsigned char>(raw[i]);
                    lower[i] = (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : static_cast<char>(c);
                }
                lower[len] = 0;
                eligible = strstr(lower, "/picoa8110:") != nullptr || strstr(lower, "/a8110:") != nullptr ||
                           strncmp(lower, "pico/phoenix/", 13) == 0 || strncmp(lower, "pico/phoenix_", 13) == 0 ||
                           strncmp(lower, "pico/pico4/", 11) == 0;
                free(lower);
            }
        }
        env->ReleaseStringUTFChars(fp_obj, raw);
        if (!eligible) return false;
        if (!explicit_request && !verified) start_enabled = false;
        return true;
    };
    if (!check_firmware()) {
        __android_log_print(ANDROID_LOG_INFO, kTag, "firmware not eligible for VD-only helper; DEX not loaded");
        env->PopLocalFrame(nullptr);
        free(dex_bytes); dex_bytes = nullptr; dex_size = 0;
        return;
    }
    // Heap ByteBuffer and ClassLoader are retained for the system_server lifetime.
    // Only boot-framework classes are resolved on this attached native worker;
    // PMS reflection uses its own loader after boot, never the specialize thread.
    auto boot = [&]() -> bool {
        jbyteArray bytes = env->NewByteArray(static_cast<jsize>(dex_size));
        if (!checked(env, "byte array") || !bytes) return false;
        env->SetByteArrayRegion(bytes, 0, static_cast<jsize>(dex_size), reinterpret_cast<const jbyte*>(dex_bytes));
        if (!checked(env, "DEX bytes")) return false;
        jclass buffer_class = env->FindClass("java/nio/ByteBuffer");
        if (!checked(env, "ByteBuffer") || !buffer_class) return false;
        jmethodID wrap = env->GetStaticMethodID(buffer_class, "wrap", "([B)Ljava/nio/ByteBuffer;");
        if (!checked(env, "ByteBuffer.wrap") || !wrap) return false;
        jobject buffer = env->CallStaticObjectMethod(buffer_class, wrap, bytes);
        if (!checked(env, "ByteBuffer instance") || !buffer) return false;
        jclass parent_class = env->FindClass("java/lang/ClassLoader");
        if (!checked(env, "ClassLoader") || !parent_class) return false;
        jmethodID get_parent = env->GetStaticMethodID(parent_class, "getSystemClassLoader", "()Ljava/lang/ClassLoader;");
        if (!checked(env, "getSystemClassLoader") || !get_parent) return false;
        jobject parent = env->CallStaticObjectMethod(parent_class, get_parent);
        if (!checked(env, "parent ClassLoader") || !parent) return false;
        jclass memory_class = env->FindClass("dalvik/system/InMemoryDexClassLoader");
        if (!checked(env, "InMemoryDexClassLoader") || !memory_class) return false;
        jmethodID constructor = env->GetMethodID(memory_class, "<init>", "(Ljava/nio/ByteBuffer;Ljava/lang/ClassLoader;)V");
        if (!checked(env, "DEX loader constructor") || !constructor) return false;
        jobject loader = env->NewObject(memory_class, constructor, buffer, parent);
        if (!checked(env, "DEX loader") || !loader) return false;
        jmethodID load = env->GetMethodID(parent_class, "loadClass", "(Ljava/lang/String;)Ljava/lang/Class;");
        if (!checked(env, "loadClass method") || !load) return false;
        jstring name = env->NewStringUTF("org.vdpico.capability.CapabilityServer");
        if (!checked(env, "helper name") || !name) return false;
        auto server = static_cast<jclass>(env->CallObjectMethod(loader, load, name));
        if (!checked(env, "helper class") || !server) return false;
        jmethodID start = env->GetStaticMethodID(server, "start", "(Z)V");
        if (!checked(env, "helper start method") || !start) return false;
        jobject loader_ref = env->NewGlobalRef(loader);
        if (!checked(env, "retain loader") || !loader_ref) return false;
        jobject bytes_ref = env->NewGlobalRef(bytes);
        if (!checked(env, "retain DEX bytes") || !bytes_ref) { env->DeleteGlobalRef(loader_ref); return false; }
        env->CallStaticVoidMethod(server, start, start_enabled ? JNI_TRUE : JNI_FALSE);
        if (!checked(env, "helper start")) { env->DeleteGlobalRef(loader_ref); env->DeleteGlobalRef(bytes_ref); return false; }
        retained_loader = loader_ref; retained_bytes = bytes_ref;
        return true;
    };
    bool started = boot();
    env->PopLocalFrame(nullptr);
    free(dex_bytes); dex_bytes = nullptr; dex_size = 0;
    if (started) __android_log_print(ANDROID_LOG_INFO, kTag, "VD-only declaration worker started; readback still required (requested=%d)", start_enabled);
}

static bool system_server_started() {
    // Android 10 sets argv[0] in handleSystemServerProcess after ART's
    // postForkCommon completes. boot_completed can already be 1
    // when system_server restarts within the same boot.
    char name[32] {};
    int fd = open("/proc/self/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) return false;
    ssize_t count = read(fd, name, sizeof name - 1);
    close(fd);
    return count > 0 && !strcmp(name, "system_server");
}

static void* capability_thread(void* context) {
    pthread_setname_np(pthread_self(), "vdhs-cap-boot");
    char completed[PROP_VALUE_MAX];
    while (__system_property_get("sys.boot_completed", completed) != 1 || completed[0] != '1' ||
           !system_server_started()) sleep(1);
    auto* vm = static_cast<JavaVM*>(context);
    JNIEnv* env = nullptr;
    if (vm->AttachCurrentThreadAsDaemon(&env, nullptr) == JNI_OK) {
        __android_log_print(ANDROID_LOG_INFO, kTag, "boot_completed=1; starting VD-only DEX bootstrap");
        bootstrap(env);
        vm->DetachCurrentThread();
    } else {
        __android_log_print(ANDROID_LOG_ERROR, kTag, "Cannot attach capability worker; helper skipped");
        free(dex_bytes); dex_bytes = nullptr; dex_size = 0;
    }
    return nullptr;
}

bool vd_capability_start(JNIEnv* env) {
    if (!env || !dex_bytes || !dex_size) return false;
    JavaVM* vm = nullptr;
    int rc = env->GetJavaVM(&vm);
    if (rc == JNI_OK) {
        pthread_t thread;
        pthread_attr_t attributes;
        pthread_attr_init(&attributes);
        pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
        rc = pthread_create(&thread, &attributes, capability_thread, vm);
        pthread_attr_destroy(&attributes);
        if (rc == 0) return true;
    }
    __android_log_print(ANDROID_LOG_ERROR, kTag, "Cannot start capability worker (%d); helper skipped", rc);
    free(dex_bytes); dex_bytes = nullptr; dex_size = 0;
    return false;
}
