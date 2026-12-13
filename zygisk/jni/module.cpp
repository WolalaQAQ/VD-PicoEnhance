// VD-PicoEnhance - Zygisk loader.
//
// Thin by design: match the target process, read payload files into memory
// before specialization so no module FDs cross into the app sandbox (avoiding
// Zygisk exemptFd() ABI/USAP differences), write them atomically into the
// app's private data dir, dlopen libvdhs.so and hand control to
// vdhs_payload_main(). All managed-mod logic lives in VdHsMod.dll; the payload
// only bridges into Mono.
//
// Process matching uses the real package name, confirmed from the official
// APK's AndroidManifest (observed): VirtualDesktop.Android.
//
// No C++ STL is used (the Zygisk sample requires APP_STL=none); only libc.
#include <sys/types.h>   // dev_t / ino_t used by zygisk.hpp before it includes them
#include "zygisk.hpp"
#include "vd_capability.h"
#include "vdhs_module_config.h"

#include <android/log.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/stat.h>
#include <sys/system_properties.h>
#include <unistd.h>

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define TAG "vdhs-zygisk"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, TAG, __VA_ARGS__)

// Default target observed from the untouched official APK (Virtual Desktop_1.34.22.0.apk).
// May be overridden at build time via -DVDHS_TARGET_PACKAGE="...".
#ifndef VDHS_TARGET_PACKAGE
#define VDHS_TARGET_PACKAGE "VirtualDesktop.Android"
#endif
static const char* kTargetProcess = VDHS_TARGET_PACKAGE;
static const char* kShellProcess = "com.picoxr.xrshell";
static constexpr size_t kMaxPayloadFileBytes = 16u * 1024u * 1024u;
static constexpr size_t kMaxTotalPayloadBytes = 32u * 1024u * 1024u;
static constexpr size_t kMaxModeFileBytes = 4096u;

// Files staged from <module>/payload/<name> into <app_data_dir>/vdhs/<basename>.
// Present files are buffered in memory during preAppSpecialize and closed
// immediately so no module FDs survive across specialization. Absent optional
// entries are removed from the stage so backend/config defaults cannot be
// overridden by a previous installation. The install-if-missing mesh is the
// exception: a user's existing copy is preserved.
struct StagedFile {
    const char* name;
    bool required;
    bool install_if_missing;
    bool present;
    unsigned char* data;
    size_t size;
};

static StagedFile g_files[] = {
    {"payload/libvdhs.so", true, false, false, nullptr, 0},
    {"payload/VdHsMod.dll", true, false, false, nullptr, 0},
    {"payload/ui_zh.txt", false, false, false, nullptr, 0},
    {"payload/Xenko.OpenXR.patched.dll", false, false, false, nullptr, 0},
    {"payload/0Harmony.dll", false, false, false, nullptr, 0},
    {"payload/backend.txt", false, false, false, nullptr, 0},
    {"payload/mode.txt", false, false, false, nullptr, 0},
    {"payload/hand_mesh_fb.bin", false, true, false, nullptr, 0},
};
static const int g_fileCount = (int)(sizeof(g_files) / sizeof(g_files[0]));
static StagedFile g_shell_files[] = {
    {"payload/libvdhs_shell.so", true, false, false, nullptr, 0},
};
static const int g_shellFileCount = (int)(sizeof(g_shell_files) / sizeof(g_shell_files[0]));
static StagedFile* g_active = g_files;
static int g_active_count = g_fileCount;

static bool g_target = false;
static bool g_sources_ok = false;
static bool g_shell = false;
static int g_mode = 2;

static int read_module_setting(int directory, const char* name, int fallback) {
    int fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return errno == ENOENT ? fallback : 0;
    struct stat st {};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 ||
        static_cast<unsigned long long>(st.st_size) > kMaxModeFileBytes) {
        close(fd);
        return 0;
    }
    FILE* stream = fdopen(fd, "r");
    if (!stream) { close(fd); return 0; }
    int value = vdhs_config_read(stream, fallback);
    if (ferror(stream)) value = 0;
    fclose(stream);
    return value;
}

static const char* base_name(const char* path) {
    const char* slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

static void release_staged_entries(StagedFile* files, int count) {
    for (int i = 0; i < count; i++) {
        free(files[i].data);
        files[i].data = nullptr;
        files[i].size = 0;
        files[i].present = false;
    }
}

static void release_staged_buffers() {
    release_staged_entries(g_files, g_fileCount);
    release_staged_entries(g_shell_files, g_shellFileCount);
}

static bool read_fd_to_buffer(int fd, size_t expected_size, unsigned char** out_data, size_t* out_size) {
    *out_data = nullptr;
    *out_size = 0;
    if (expected_size > kMaxPayloadFileBytes) {
        errno = EFBIG;
        return false;
    }
    unsigned char* buf = nullptr;
    if (expected_size > 0) {
        buf = static_cast<unsigned char*>(malloc(expected_size));
        if (!buf) {
            errno = ENOMEM;
            return false;
        }
        size_t off = 0;
        while (off < expected_size) {
            ssize_t n = read(fd, buf + off, expected_size - off);
            if (n < 0 && errno == EINTR) continue;
            if (n < 0) {
                int err = errno;
                free(buf);
                errno = err;
                return false;
            }
            if (n == 0) {
                free(buf);
                errno = EIO;
                return false;
            }
            off += static_cast<size_t>(n);
        }
    }
    // Verify EOF so a file that grew after fstat() is rejected instead of truncated.
    unsigned char extra = 0;
    for (;;) {
        ssize_t n = read(fd, &extra, 1);
        if (n < 0 && errno == EINTR) continue;
        if (n == 0) break;
        int err = n < 0 ? errno : EIO;
        free(buf);
        errno = err;
        return false;
    }
    *out_data = buf;
    *out_size = expected_size;
    return true;
}

static bool load_staged_sources(int dir) {
    release_staged_buffers();
    size_t total_bytes = 0;
    for (int i = 0; i < g_active_count; i++) {
        int fd = openat(dir, g_active[i].name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
        if (fd < 0) {
            if (errno == ENOENT && !g_active[i].required) {
                LOGI("stage: optional %s not present", g_active[i].name);
                continue;
            }
            LOGE("stage open %s: %s", g_active[i].name, strerror(errno));
            release_staged_buffers();
            return false;
        }
        struct stat st {};
        if (fstat(fd, &st) != 0) {
            LOGE("stage stat %s: %s", g_active[i].name, strerror(errno));
            close(fd);
            release_staged_buffers();
            return false;
        }
        bool must_be_non_empty = g_active[i].required || g_active[i].install_if_missing;
        if (!S_ISREG(st.st_mode) || st.st_size < 0 ||
            (must_be_non_empty && st.st_size == 0) ||
            static_cast<unsigned long long>(st.st_size) > kMaxPayloadFileBytes ||
            static_cast<unsigned long long>(st.st_size) > kMaxTotalPayloadBytes - total_bytes) {
            LOGE("stage: invalid payload file %s (size=%lld)", g_active[i].name, (long long)st.st_size);
            close(fd);
            release_staged_buffers();
            return false;
        }
        unsigned char* data = nullptr;
        size_t size = 0;
        bool ok = read_fd_to_buffer(fd, static_cast<size_t>(st.st_size), &data, &size);
        int read_err = ok ? 0 : errno;
        close(fd);
        if (!ok) {
            LOGE("stage read %s: %s", g_active[i].name, strerror(read_err));
            release_staged_buffers();
            return false;
        }
        total_bytes += size;
        g_active[i].data = data;
        g_active[i].size = size;
        g_active[i].present = true;
        LOGI("stage: buffered %s (%zu bytes)", g_active[i].name, size);
    }
    return true;
}

static bool write_buffer_to_file(
    const unsigned char* data, size_t size, const char* dst, bool no_overwrite, bool* out_existed) {
    if (out_existed) *out_existed = false;
    char tmp[1280];
    int len = snprintf(tmp, sizeof tmp, "%s.XXXXXX", dst);
    if (len < 0 || static_cast<size_t>(len) >= sizeof tmp) {
        errno = ENAMETOOLONG;
        return false;
    }
    int out = mkostemp(tmp, O_CLOEXEC);
    if (out < 0) return false;
    bool ok = true;
    size_t off = 0;
    while (off < size) {
        ssize_t w = write(out, data + off, size - off);
        if (w < 0 && errno == EINTR) continue;
        if (w <= 0) {
            if (w == 0) errno = EIO;
            ok = false;
            break;
        }
        off += static_cast<size_t>(w);
    }
    int error = ok ? 0 : errno;
    if (close(out) != 0 && ok) {
        error = errno;
        ok = false;
    }
    if (ok) {
        if (no_overwrite) {
            if (link(tmp, dst) != 0) {
                if (errno == EEXIST) {
                    if (out_existed) *out_existed = true;
                } else {
                    error = errno;
                    ok = false;
                }
            }
            // Temp name is always removed after link() attempt (whether linked or EEXIST).
            unlink(tmp);
        } else if (rename(tmp, dst) != 0) {
            error = errno;
            ok = false;
        }
    }
    if (!ok) {
        if (!no_overwrite) unlink(tmp);
        errno = error;
    }
    return ok;
}

static bool flush_staged_files(const char* dir, int* out_staged) {
    if (mkdir(dir, 0700) != 0 && errno != EEXIST) {
        LOGE("mkdir %s: %s", dir, strerror(errno));
        release_staged_buffers();
        return false;
    }

    int staged = 0;
    bool stage_ok = true;
    for (int i = 0; i < g_active_count; i++) {
        char dst[1200];
        int dst_len = snprintf(dst, sizeof dst, "%s/%s", dir, base_name(g_active[i].name));
        if (dst_len < 0 || static_cast<size_t>(dst_len) >= sizeof dst) {
            LOGE("stage: destination path too long for %s", g_active[i].name);
            stage_ok = false;
            break;
        }
        if (g_active[i].install_if_missing) {
            // Install the bundled mesh on first launch; never unlink or overwrite a user's mesh.
            if (!g_active[i].present) continue;
            struct stat st {};
            if (lstat(dst, &st) == 0) {
                if (!S_ISREG(st.st_mode)) {
                    LOGE("stage: existing mesh is not a regular file: %s", dst);
                    stage_ok = false;
                    break;
                }
                LOGI("stage: preserving existing %s", dst);
                continue;
            }
            if (errno != ENOENT) {
                LOGE("stage stat %s: %s", dst, strerror(errno));
                stage_ok = false;
                break;
            }
            bool existed = false;
            if (!write_buffer_to_file(g_active[i].data, g_active[i].size, dst, true, &existed)) {
                LOGE("stage write %s: %s", dst, strerror(errno));
                stage_ok = false;
                break;
            }
            if (existed) {
                struct stat race_st {};
                if (lstat(dst, &race_st) != 0 || !S_ISREG(race_st.st_mode)) {
                    LOGE("stage: existing mesh is not a regular file: %s", dst);
                    stage_ok = false;
                    break;
                }
                LOGI("stage: preserving existing %s", dst);
            } else {
                staged++;
            }
            continue;
        }
        if (!g_active[i].present) {
            if (unlink(dst) != 0 && errno != ENOENT) {
                LOGE("stage remove %s: %s", dst, strerror(errno));
                stage_ok = false;
                break;
            }
        } else if (write_buffer_to_file(g_active[i].data, g_active[i].size, dst, false, nullptr)) {
            staged++;
        } else {
            LOGE("stage write %s: %s", dst, strerror(errno));
            stage_ok = false;
            break;
        }
    }
    release_staged_buffers();
    if (out_staged) *out_staged = staged;
    return stage_ok;
}

static void* open_payload_library(const char* path) {
    void* handle = dlopen(path, RTLD_NOW | RTLD_GLOBAL);
    if (handle) return handle;
    // Standalone Zygisk implementations (e.g. ReZygisk) hide module libraries from
    // the linker soinfo list, so plain dlopen() falls back to the isolated anonymous
    // namespace and rejects app data paths. Retry through bionic's __loader_dlopen
    // using a default-namespace caller (liblog) so the payload loads in the default
    // linker namespace just as it does under built-in Zygisk.
    const char* primary_err = dlerror();
    char primary_copy[256] = {};
    if (primary_err) snprintf(primary_copy, sizeof primary_copy, "%s", primary_err);

    using LoaderDlopen = void* (*)(const char*, int, const void*);
    void* libdl = dlopen("libdl.so", RTLD_LAZY | RTLD_NOLOAD);
    void* liblog = dlopen("liblog.so", RTLD_LAZY | RTLD_NOLOAD);
    auto loader_dlopen = reinterpret_cast<LoaderDlopen>(
        dlsym(libdl ? libdl : RTLD_DEFAULT, "__loader_dlopen"));
    const void* caller = liblog ? dlsym(liblog, "__android_log_print") : nullptr;
    if (loader_dlopen && caller) {
        handle = loader_dlopen(path, RTLD_NOW | RTLD_GLOBAL, caller);
    } else {
        LOGE("dlopen fallback unavailable (primary: %s)", primary_copy[0] ? primary_copy : "unknown");
    }
    if (liblog) dlclose(liblog);
    if (libdl) dlclose(libdl);
    return handle;
}

static void stage_payload(const char* dir, JavaVM* vm) {
    int staged = 0;
    if (!flush_staged_files(dir, &staged)) {
        LOGE("payload staging failed; injection skipped");
        return;
    }
    LOGI("postAppSpecialize: staged %d file(s) into %s", staged, dir);

    char payload[1200];
    int payload_len = snprintf(payload, sizeof payload, "%s/%s", dir, g_shell ? "libvdhs_shell.so" : "libvdhs.so");
    if (payload_len < 0 || static_cast<size_t>(payload_len) >= sizeof payload) {
        LOGE("payload path too long");
        return;
    }
    void* handle = open_payload_library(payload);
    if (!handle) { LOGE("dlopen %s failed: %s", payload, dlerror()); return; }

    typedef int (*PayloadMain)(void*, int);
    const char* entry_name = g_shell ? "vdhs_shell_main" : "vdhs_payload_main";
    PayloadMain entry = (PayloadMain)dlsym(handle, entry_name);
    if (!entry) { LOGE("%s not found in payload", entry_name); return; }

    int rc = entry(vm, g_mode);
    LOGI("postAppSpecialize: payload started rc=%d mode=%d", rc, g_mode);
}

static void* shell_loader(void* context) {
    pthread_setname_np(pthread_self(), "vdhs-shell-boot");
    char completed[PROP_VALUE_MAX];
    while (__system_property_get("sys.boot_completed", completed) != 1 || completed[0] != '1') sleep(1);
    LOGI("boot_completed=1; loading Shell payload");
    auto* directory = static_cast<char*>(context);
    stage_payload(directory, nullptr);
    free(directory);
    return nullptr;
}

class VdHsModule : public zygisk::ModuleBase {
public:
    void onLoad(zygisk::Api* api, JNIEnv* env) override {
        api_ = api;
        env_ = env;
    }

    void preServerSpecialize(zygisk::ServerSpecializeArgs*) override {
        int directory = api_->getModuleDir();
        if (vd_capability_prepare(directory)) {
            errno = 0;
            vd_capability_capture(directory, api_->connectCompanion());
        }
        if (directory >= 0) close(directory);
    }

    void postServerSpecialize(const zygisk::ServerSpecializeArgs*) override {
        if (!vd_capability_start(env_)) api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
    }

    void preAppSpecialize(zygisk::AppSpecializeArgs* args) override {
        release_staged_buffers();
        g_target = false;
        g_sources_ok = false;
        g_shell = false;
        if (!args || !args->nice_name) {
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }

        const char* name = env_->GetStringUTFChars(args->nice_name, nullptr);
        bool match = name && strcmp(name, kTargetProcess) == 0;
        bool shell = name && strcmp(name, kShellProcess) == 0;
        if (name) env_->ReleaseStringUTFChars(args->nice_name, name);
        if (!match && !shell) {
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }

        int dir = api_->getModuleDir();
        if (dir < 0) {
            LOGE("getModuleDir failed");
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }

        const char* environment_mode = getenv("VDHS_MODE");
        int fallback_mode = environment_mode && *environment_mode ? atoi(environment_mode) : 2;
        g_mode = read_module_setting(dir, "payload/mode.txt", fallback_mode);
        if (shell && !vdhs_shell_requested(g_mode)) {
            close(dir);
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }
        g_target = true;
        g_shell = shell;
        g_active = shell ? g_shell_files : g_files;
        g_active_count = shell ? g_shellFileCount : g_fileCount;
        LOGI("preAppSpecialize: target process %s", shell ? kShellProcess : kTargetProcess);

        g_sources_ok = load_staged_sources(dir);
        close(dir);
    }

    void postAppSpecialize(const zygisk::AppSpecializeArgs* args) override {
        if (!g_target) return;
        if (!g_sources_ok) {
            LOGE("payload unavailable; injection skipped");
            release_staged_buffers();
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }
        if (!args || !args->app_data_dir) {
            LOGE("no app_data_dir");
            release_staged_buffers();
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }

        const char* data = env_->GetStringUTFChars(args->app_data_dir, nullptr);
        if (!data) {
            LOGE("app_data_dir unavailable");
            release_staged_buffers();
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }
        char dir[1024];
        int len = snprintf(dir, sizeof dir, "%s/vdhs", data);
        env_->ReleaseStringUTFChars(args->app_data_dir, data);
        if (len < 0 || (size_t)len >= sizeof dir) {
            LOGE("app_data_dir path too long");
            release_staged_buffers();
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }

        if (g_shell) {
            char* directory = strdup(dir);
            int rc = ENOMEM;
            if (directory) {
                pthread_t thread;
                pthread_attr_t attributes;
                pthread_attr_init(&attributes);
                pthread_attr_setdetachstate(&attributes, PTHREAD_CREATE_DETACHED);
                rc = pthread_create(&thread, &attributes, shell_loader, directory);
                pthread_attr_destroy(&attributes);
                if (rc == 0) return; // Worker still executes this module's code; keep it mapped.
            }
            free(directory);
            release_staged_buffers();
            LOGE("Cannot start Shell loader (%d); injection skipped", rc);
            api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
            return;
        }

        JavaVM* vm = nullptr;
        env_->GetJavaVM(&vm);

        stage_payload(dir, vm);
        api_->setOption(zygisk::DLCLOSE_MODULE_LIBRARY);
    }

private:
    zygisk::Api* api_ = nullptr;
    JNIEnv* env_ = nullptr;
};

REGISTER_ZYGISK_MODULE(VdHsModule)
REGISTER_ZYGISK_COMPANION(vd_capability_companion)
