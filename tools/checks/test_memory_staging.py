"""Execute production Zygisk memory-staging code offline with host doubles."""
import ctypes
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]

HARNESS_HEADER = r'''
#include <stddef.h>
#include <stdint.h>
typedef long long ssize_t;
typedef int pthread_t;
typedef int pthread_attr_t;
typedef const char* jstring;

#define PROP_VALUE_MAX 92
#define ANDROID_LOG_INFO 4
#define ANDROID_LOG_ERROR 6
#define O_RDONLY 1
#define O_CLOEXEC 2
#define O_NOFOLLOW 4
#define O_NONBLOCK 8
#define PTHREAD_CREATE_DETACHED 1
#define RTLD_NOW 2
#define RTLD_LAZY 1
#define RTLD_GLOBAL 256
#define RTLD_NOLOAD 4
#define RTLD_DEFAULT ((void*)0)
#define EOF (-1)

#define ENOENT 2
#define EINTR 4
#define EIO 5
#define ENOMEM 12
#define EACCES 13
#define EEXIST 17
#define EFBIG 27
#define ENOSPC 28
#define ENAMETOOLONG 36
#define ELOOP 40

#define S_IFMT   0170000u
#define S_IFREG  0100000u
#define S_IFDIR  0040000u
#define S_IFLNK  0120000u
#define S_ISREG(m) (((m) & S_IFMT) == S_IFREG)

struct stat {
    unsigned st_mode;
    long long st_size;
};

struct FILE {
    const char* data;
    size_t size;
    size_t offset;
    int fd;
};

static int errno;

// Heap tracking (fixed pool of slots, freestanding)
static constexpr int kMaxAllocs = 32;
struct AllocSlot {
    bool in_use;
    size_t size;
    unsigned char* ptr;
};
static unsigned char g_heap_arena[1024 * 1024];
static size_t g_heap_bump;
static AllocSlot g_allocs[kMaxAllocs];
static int g_alloc_calls, g_free_calls, g_live_allocs, g_fail_malloc_at;
static int g_violations;

// FD tracking
static constexpr int kMaxFds = 64;
struct OpenFd {
    bool open;
    bool is_write;
    int src_index;
    size_t offset;
    int eintr_left;
    int short_chunk;
    int dst_slot;
};
static OpenFd g_fds[kMaxFds];
static int g_live_fds;
static int g_max_live_fds;
static int g_openat_calls;

// Virtual source files inside module dir (fd 3)
struct SrcFile {
    const char* name;
    bool exists;
    int open_error;
    int fstat_error;
    unsigned mode;
    long long stat_size;
    const unsigned char* bytes;
    size_t actual_size;
    int read_eintr_count;
    int read_chunk;
    int read_error_at;
    int read_error;
};
static SrcFile g_src[16];
static int g_src_count;

// Virtual destination directory files
struct DstFile {
    bool exists;
    unsigned mode;
    int lstat_error;
    int unlink_error;
    char path[256];
    unsigned char bytes[256];
    size_t size;
};
static DstFile g_dst[24];
static int g_dst_count;

// Fault injection knobs
static int g_mkdir_error;
static int g_mkdir_calls;
static int g_mkstemp_error;
static int g_write_eintr_count;
static int g_write_chunk;
static int g_write_error_at;
static int g_write_error;
static int g_write_zero_at;
static int g_close_out_error;
static int g_rename_error;
static int g_link_error;
static int g_inject_mesh_race_on_link;
static unsigned g_mesh_race_mode;
static int g_temp_unlinks;
static int g_dlopen_calls;
static int g_payload_starts;
static int g_last_payload_mode;
static int g_pthread_create_error;
static int g_pthread_created;
static int g_dlclose_options;
static int g_module_dir_error;
static int g_app_data_utf_null;
static int g_logs_error;
static int g_write_calls_on_out;
static void* (*g_deferred_fn)(void*);
static void* g_deferred_ctx;

// Freestanding libc helpers
extern "C" void* memset(void* p, int v, size_t n) {
    auto* b = static_cast<unsigned char*>(p);
    for (size_t i = 0; i < n; ++i) b[i] = static_cast<unsigned char>(v);
    return p;
}
extern "C" void* memcpy(void* d, const void* s, size_t n) {
    auto* out = static_cast<unsigned char*>(d);
    const auto* in = static_cast<const unsigned char*>(s);
    for (size_t i = 0; i < n; ++i) out[i] = in[i];
    return d;
}
static size_t strlen(const char* s) {
    size_t n = 0;
    while (s[n]) ++n;
    return n;
}
static int strcmp(const char* a, const char* b) {
    while (*a && *a == *b) { ++a; ++b; }
    return (unsigned char)*a - (unsigned char)*b;
}
static const char* strrchr(const char* s, int c) {
    const char* last = nullptr;
    for (; *s; ++s) if (*s == (char)c) last = s;
    return c == 0 ? s : last;
}
static const char* strerror(int) { return "err"; }
static const char* getenv(const char*) { return nullptr; }
static int atoi(const char* s) {
    int v = 0;
    while (*s >= '0' && *s <= '9') { v = v * 10 + (*s - '0'); ++s; }
    return v;
}

static void* malloc(size_t n) {
    ++g_alloc_calls;
    if (g_fail_malloc_at > 0 && g_alloc_calls == g_fail_malloc_at) return nullptr;
    if (n == 0) n = 1;
    size_t aligned = (n + 15u) & ~size_t(15u);
    if (g_heap_bump + aligned > sizeof(g_heap_arena)) return nullptr;
    for (int i = 0; i < kMaxAllocs; ++i) {
        if (!g_allocs[i].in_use) {
            g_allocs[i].in_use = true;
            g_allocs[i].size = n;
            g_allocs[i].ptr = g_heap_arena + g_heap_bump;
            g_heap_bump += aligned;
            ++g_live_allocs;
            return g_allocs[i].ptr;
        }
    }
    return nullptr;
}

static void free(void* p) {
    if (!p) return;
    ++g_free_calls;
    for (int i = 0; i < kMaxAllocs; ++i) {
        if (g_allocs[i].in_use && g_allocs[i].ptr == p) {
            g_allocs[i].in_use = false;
            g_allocs[i].ptr = nullptr;
            g_allocs[i].size = 0;
            --g_live_allocs;
            return;
        }
    }
    ++g_violations; // double free or invalid pointer
}

static char* strdup(const char* s) {
    size_t n = strlen(s) + 1;
    char* p = static_cast<char*>(malloc(n));
    if (p) memcpy(p, s, n);
    return p;
}

// Minimal snprintf supporting the exact patterns used in module.cpp:
// "%s/%s", "%s.XXXXXX", "%s/vdhs"
static int snprintf(char* out, size_t cap, const char* fmt, ...) {
    __builtin_va_list ap;
    __builtin_va_start(ap, fmt);
    size_t pos = 0;
    for (const char* p = fmt; *p; ++p) {
        if (*p == '%' && p[1] == 's') {
            ++p;
            const char* s = __builtin_va_arg(ap, const char*);
            if (!s) s = "";
            while (*s) {
                if (pos + 1 < cap) out[pos] = *s;
                ++pos;
                ++s;
            }
        } else {
            if (pos + 1 < cap) out[pos] = *p;
            ++pos;
        }
    }
    __builtin_va_end(ap);
    if (cap > 0) out[pos < cap ? pos : cap - 1] = 0;
    return static_cast<int>(pos);
}

static int __android_log_print(int prio, const char*, const char*, ...) {
    if (prio == ANDROID_LOG_ERROR) ++g_logs_error;
    return 0;
}

static int alloc_fd() {
    for (int i = 10; i < kMaxFds; ++i) {
        if (!g_fds[i].open) {
            g_fds[i] = {};
            g_fds[i].open = true;
            ++g_live_fds;
            if (g_live_fds > g_max_live_fds) g_max_live_fds = g_live_fds;
            return i;
        }
    }
    ++g_violations;
    errno = ENOMEM;
    return -1;
}

static int close(int fd) {
    if (fd < 0 || fd >= kMaxFds || !g_fds[fd].open) {
        ++g_violations;
        return -1;
    }
    bool was_write = g_fds[fd].is_write;
    g_fds[fd].open = false;
    --g_live_fds;
    if (was_write && g_close_out_error) {
        errno = g_close_out_error;
        return -1;
    }
    return 0;
}

static int openat(int dir, const char* name, int flags) {
    ++g_openat_calls;
    if (dir != 3 || flags != (O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)) {
        ++g_violations;
    }
    for (int i = 0; i < g_src_count; ++i) {
        if (strcmp(g_src[i].name, name) == 0) {
            if (!g_src[i].exists) {
                errno = ENOENT;
                return -1;
            }
            if (g_src[i].open_error) {
                errno = g_src[i].open_error;
                return -1;
            }
            int fd = alloc_fd();
            if (fd < 0) return -1;
            g_fds[fd].is_write = false;
            g_fds[fd].src_index = i;
            g_fds[fd].offset = 0;
            g_fds[fd].eintr_left = g_src[i].read_eintr_count;
            g_fds[fd].short_chunk = g_src[i].read_chunk;
            return fd;
        }
    }
    errno = ENOENT;
    return -1;
}

static int fstat(int fd, struct stat* st) {
    if (fd < 0 || fd >= kMaxFds || !g_fds[fd].open || g_fds[fd].is_write) {
        ++g_violations;
        errno = EIO;
        return -1;
    }
    SrcFile& s = g_src[g_fds[fd].src_index];
    if (s.fstat_error) {
        errno = s.fstat_error;
        return -1;
    }
    st->st_mode = s.mode;
    st->st_size = s.stat_size;
    return 0;
}

static ssize_t read(int fd, void* out, size_t n) {
    if (fd < 0 || fd >= kMaxFds || !g_fds[fd].open || g_fds[fd].is_write) {
        ++g_violations;
        errno = EIO;
        return -1;
    }
    OpenFd& f = g_fds[fd];
    SrcFile& s = g_src[f.src_index];
    if (f.eintr_left > 0) {
        --f.eintr_left;
        errno = EINTR;
        return -1;
    }
    if (s.read_error && (int)f.offset >= s.read_error_at) {
        errno = s.read_error;
        return -1;
    }
    if (f.offset >= s.actual_size) return 0;
    size_t avail = s.actual_size - f.offset;
    size_t take = n < avail ? n : avail;
    if (f.short_chunk > 0 && take > static_cast<size_t>(f.short_chunk)) {
        take = static_cast<size_t>(f.short_chunk);
    }
    memcpy(out, s.bytes + f.offset, take);
    f.offset += take;
    return static_cast<ssize_t>(take);
}

static FILE g_mode_file;
static FILE* fdopen(int fd, const char*) {
    if (fd < 0 || fd >= kMaxFds || !g_fds[fd].open) return nullptr;
    SrcFile& s = g_src[g_fds[fd].src_index];
    g_mode_file = {reinterpret_cast<const char*>(s.bytes), s.actual_size, 0, fd};
    return &g_mode_file;
}
static int fgetc(FILE* f) {
    if (f->offset >= f->size) return EOF;
    return (unsigned char)f->data[f->offset++];
}
static int ferror(FILE*) { return 0; }
static int fclose(FILE* f) { return close(f->fd); }

static int find_dst(const char* path) {
    for (int i = 0; i < g_dst_count; ++i) {
        if (g_dst[i].exists && strcmp(g_dst[i].path, path) == 0) return i;
    }
    return -1;
}

static int alloc_dst(const char* path) {
    int idx = find_dst(path);
    if (idx >= 0) return idx;
    for (int i = 0; i < g_dst_count; ++i) {
        if (!g_dst[i].exists) {
            idx = i;
            break;
        }
    }
    if (idx < 0) {
        if (g_dst_count >= 24) { ++g_violations; return -1; }
        idx = g_dst_count++;
    }
    g_dst[idx] = {};
    g_dst[idx].exists = true;
    g_dst[idx].mode = S_IFREG | 0600u;
    size_t len = strlen(path);
    if (len >= sizeof(g_dst[idx].path)) len = sizeof(g_dst[idx].path) - 1;
    memcpy(g_dst[idx].path, path, len);
    g_dst[idx].path[len] = 0;
    return idx;
}

static int mkdir(const char*, unsigned) {
    ++g_mkdir_calls;
    if (g_mkdir_error) { errno = g_mkdir_error; return -1; }
    return 0;
}

static int lstat(const char* path, struct stat* st) {
    int idx = find_dst(path);
    if (idx < 0) { errno = ENOENT; return -1; }
    if (g_dst[idx].lstat_error) { errno = g_dst[idx].lstat_error; return -1; }
    st->st_mode = g_dst[idx].mode;
    st->st_size = static_cast<long long>(g_dst[idx].size);
    return 0;
}

static int g_tmp_seq;
static int mkostemp(char* tmpl, int flags) {
    if ((flags & O_CLOEXEC) == 0) {
        ++g_violations;
        errno = EIO;
        return -1;
    }
    if (g_mkstemp_error) { errno = g_mkstemp_error; return -1; }
    size_t len = strlen(tmpl);
    if (len < 6 || strcmp(tmpl + len - 6, "XXXXXX") != 0) {
        ++g_violations;
        errno = EIO;
        return -1;
    }
    ++g_tmp_seq;
    tmpl[len - 6] = 't';
    tmpl[len - 5] = 'm';
    tmpl[len - 4] = 'p';
    tmpl[len - 3] = (char)('0' + (g_tmp_seq / 100) % 10);
    tmpl[len - 2] = (char)('0' + (g_tmp_seq / 10) % 10);
    tmpl[len - 1] = (char)('0' + g_tmp_seq % 10);
    int slot = alloc_dst(tmpl);
    if (slot < 0) { errno = ENOMEM; return -1; }
    g_dst[slot].size = 0;
    int fd = alloc_fd();
    if (fd < 0) return -1;
    g_fds[fd].is_write = true;
    g_fds[fd].dst_slot = slot;
    g_fds[fd].eintr_left = g_write_eintr_count;
    g_write_calls_on_out = 0;
    return fd;
}

static int link(const char* oldp, const char* newp) {
    if (g_inject_mesh_race_on_link) {
        g_inject_mesh_race_on_link = 0;
        int raced = alloc_dst(newp);
        if (raced >= 0) {
            g_dst[raced].mode = g_mesh_race_mode ? g_mesh_race_mode : (S_IFREG | 0600u);
            const char* race_msg = "RACED-USER-MESH";
            size_t rlen = strlen(race_msg);
            memcpy(g_dst[raced].bytes, race_msg, rlen);
            g_dst[raced].size = rlen;
        }
        errno = EEXIST;
        return -1;
    }
    if (g_link_error) { errno = g_link_error; return -1; }
    int src = find_dst(oldp);
    if (src < 0) { errno = ENOENT; return -1; }
    if (find_dst(newp) >= 0) { errno = EEXIST; return -1; }
    int dst = alloc_dst(newp);
    if (dst < 0) { errno = ENOMEM; return -1; }
    g_dst[dst].mode = g_dst[src].mode;
    g_dst[dst].size = g_dst[src].size;
    if (g_dst[src].size > 0 && g_dst[src].size <= sizeof(g_dst[dst].bytes)) {
        memcpy(g_dst[dst].bytes, g_dst[src].bytes, g_dst[src].size);
    }
    return 0;
}

static ssize_t write(int fd, const void* buf, size_t n) {
    if (fd < 0 || fd >= kMaxFds || !g_fds[fd].open || !g_fds[fd].is_write) {
        ++g_violations;
        errno = EIO;
        return -1;
    }
    ++g_write_calls_on_out;
    OpenFd& f = g_fds[fd];
    if (f.eintr_left > 0) {
        --f.eintr_left;
        errno = EINTR;
        return -1;
    }
    if (g_write_zero_at > 0 && g_write_calls_on_out == g_write_zero_at) {
        return 0;
    }
    if (g_write_error && g_write_calls_on_out == g_write_error_at) {
        errno = g_write_error;
        return -1;
    }
    size_t take = n;
    if (g_write_chunk > 0 && take > static_cast<size_t>(g_write_chunk)) {
        take = static_cast<size_t>(g_write_chunk);
    }
    DstFile& d = g_dst[f.dst_slot];
    if (take > sizeof(d.bytes) - d.size) {
        ++g_violations;
        errno = ENOSPC;
        return -1;
    }
    memcpy(d.bytes + d.size, buf, take);
    d.size += take;
    return static_cast<ssize_t>(take);
}

static int rename(const char* oldp, const char* newp) {
    if (g_rename_error) { errno = g_rename_error; return -1; }
    int src = find_dst(oldp);
    if (src < 0) { errno = ENOENT; return -1; }
    int dst = find_dst(newp);
    if (dst >= 0 && dst != src) g_dst[dst].exists = false;
    size_t len = strlen(newp);
    if (len >= sizeof(g_dst[src].path)) len = sizeof(g_dst[src].path) - 1;
    memcpy(g_dst[src].path, newp, len);
    g_dst[src].path[len] = 0;
    return 0;
}

static int unlink(const char* path) {
    int idx = find_dst(path);
    if (idx < 0) { errno = ENOENT; return -1; }
    if (g_dst[idx].unlink_error) { errno = g_dst[idx].unlink_error; return -1; }
    // Track temp file cleanups (.tmpNNN)
    size_t len = strlen(path);
    if (len >= 7 && path[len - 7] == '.' && path[len - 6] == 't' && path[len - 5] == 'm' && path[len - 4] == 'p') {
        ++g_temp_unlinks;
    }
    g_dst[idx].exists = false;
    return 0;
}

static int fake_payload_main(void*, int mode) {
    ++g_payload_starts;
    g_last_payload_mode = mode;
    return 0;
}

static void* dlopen(const char* path, int) {
    if (path && strcmp(path, "libdl.so") != 0 && strcmp(path, "liblog.so") != 0) {
        ++g_dlopen_calls;
        return (void*)0x1234;
    }
    return nullptr;
}
static void* dlsym(void*, const char*) { return (void*)&fake_payload_main; }
static int dlclose(void*) { return 0; }
static const char* dlerror() { return "dlerr"; }
static int __system_property_get(const char*, char* out) { out[0] = '1'; out[1] = 0; return 1; }
static unsigned sleep(unsigned) { return 0; }
static pthread_t pthread_self() { return 1; }
static int pthread_setname_np(pthread_t, const char*) { return 0; }
static int pthread_attr_init(pthread_attr_t*) { return 0; }
static int pthread_attr_setdetachstate(pthread_attr_t*, int) { return 0; }
static int pthread_attr_destroy(pthread_attr_t*) { return 0; }
static int pthread_create(pthread_t*, pthread_attr_t*, void* (*fn)(void*), void* ctx) {
    ++g_pthread_created;
    if (g_pthread_create_error) return g_pthread_create_error;
    g_deferred_fn = fn;
    g_deferred_ctx = ctx;
    return 0;
}

struct JavaVM {};
struct JNIEnv {
    const char* GetStringUTFChars(jstring s, void*) {
        if (g_app_data_utf_null && s && s[0] == '/') return nullptr;
        return s;
    }
    void ReleaseStringUTFChars(jstring, const char*) {}
    int GetJavaVM(JavaVM** out) { *out = nullptr; return 0; }
};

// Intentionally omit exemptFd() from Api and fds_to_ignore from AppSpecializeArgs
// so any re-introduction fails to compile.
namespace zygisk {
enum Option : int { FORCE_DENYLIST_UNMOUNT = 0, DLCLOSE_MODULE_LIBRARY = 1 };
struct AppSpecializeArgs {
    jstring nice_name;
    jstring app_data_dir;
};
struct ServerSpecializeArgs {};
struct Api {
    int getModuleDir() {
        if (g_module_dir_error) return -1;
        g_fds[3] = {};
        g_fds[3].open = true;
        ++g_live_fds;
        if (g_live_fds > g_max_live_fds) g_max_live_fds = g_live_fds;
        return 3;
    }
    int connectCompanion() { return -1; }
    void setOption(Option opt) {
        if (opt == DLCLOSE_MODULE_LIBRARY) ++g_dlclose_options;
    }
};
class ModuleBase {
public:
    virtual void onLoad(Api*, JNIEnv*) {}
    virtual void preAppSpecialize(AppSpecializeArgs*) {}
    virtual void postAppSpecialize(const AppSpecializeArgs*) {}
    virtual void preServerSpecialize(ServerSpecializeArgs*) {}
    virtual void postServerSpecialize(const ServerSpecializeArgs*) {}
};
} // namespace zygisk

static bool vd_capability_prepare(int) { return false; }
static void vd_capability_capture(int, int) {}
static bool vd_capability_start(JNIEnv*) { return false; }
#define REGISTER_ZYGISK_MODULE(clazz)
#define REGISTER_ZYGISK_COMPANION(func)
'''

HARNESS_FOOTER = r'''
static VdHsModule g_mod;
static zygisk::Api g_api;
static JNIEnv g_env;

extern "C" __declspec(dllexport) void reset_all() {
    release_staged_buffers();
    g_heap_bump = 0;
    for (int i = 0; i < kMaxAllocs; ++i) g_allocs[i] = {};
    g_alloc_calls = g_free_calls = g_live_allocs = g_fail_malloc_at = 0;
    g_violations = 0;
    for (int i = 0; i < kMaxFds; ++i) g_fds[i] = {};
    g_live_fds = g_max_live_fds = g_openat_calls = 0;
    g_src_count = g_dst_count = 0;
    g_mkdir_error = g_mkdir_calls = g_mkstemp_error = 0;
    g_write_eintr_count = g_write_chunk = g_write_error_at = g_write_error = g_write_zero_at = 0;
    g_close_out_error = g_rename_error = g_link_error = g_inject_mesh_race_on_link = g_temp_unlinks = 0;
    g_mesh_race_mode = 0;
    g_dlopen_calls = g_payload_starts = g_last_payload_mode = 0;
    g_pthread_create_error = g_pthread_created = g_dlclose_options = 0;
    g_module_dir_error = g_app_data_utf_null = g_logs_error = 0;
    g_tmp_seq = 0;
    g_deferred_fn = nullptr;
    g_deferred_ctx = nullptr;
    errno = 0;
    g_mod.onLoad(&g_api, &g_env);
}

extern "C" __declspec(dllexport) void add_src(
    const char* name, int exists, int open_err, int fstat_err,
    unsigned mode, long long stat_size,
    const unsigned char* bytes, size_t actual_size,
    int eintr_count, int chunk, int read_err_at, int read_err) {
    static char names[16][64];
    static unsigned char storage[16][512];
    if (g_src_count >= 16 || actual_size > sizeof(storage[0])) {
        ++g_violations;
        return;
    }
    int idx = g_src_count++;
    size_t nlen = strlen(name);
    if (nlen >= 64) nlen = 63;
    memcpy(names[idx], name, nlen);
    names[idx][nlen] = 0;
    if (bytes && actual_size > 0) {
        memcpy(storage[idx], bytes, actual_size);
    }
    g_src[idx] = {
        names[idx], exists != 0, open_err, fstat_err, mode, stat_size,
        storage[idx], actual_size, eintr_count, chunk, read_err_at, read_err
    };
}

extern "C" __declspec(dllexport) void add_dst(
    const char* path, unsigned mode, const unsigned char* bytes, size_t size,
    int lstat_err, int unlink_err) {
    if (size > sizeof(g_dst[0].bytes)) {
        ++g_violations;
        return;
    }
    int slot = alloc_dst(path);
    if (slot < 0) return;
    g_dst[slot].mode = mode;
    g_dst[slot].lstat_error = lstat_err;
    g_dst[slot].unlink_error = unlink_err;
    g_dst[slot].size = size;
    if (bytes && size > 0) {
        memcpy(g_dst[slot].bytes, bytes, size);
    }
}

extern "C" __declspec(dllexport) void set_mesh_race(int enabled, unsigned mode, int link_err) {
    g_inject_mesh_race_on_link = enabled;
    g_mesh_race_mode = mode;
    g_link_error = link_err;
}

extern "C" __declspec(dllexport) void set_faults(
    int fail_malloc_at, int mkdir_err, int mkstemp_err,
    int write_eintr, int write_chunk, int write_err_at, int write_err, int write_zero_at,
    int close_out_err, int rename_err, int pthread_err, int app_data_utf_null) {
    g_fail_malloc_at = fail_malloc_at;
    g_mkdir_error = mkdir_err;
    g_mkstemp_error = mkstemp_err;
    g_write_eintr_count = write_eintr;
    g_write_chunk = write_chunk;
    g_write_error_at = write_err_at;
    g_write_error = write_err;
    g_write_zero_at = write_zero_at;
    g_close_out_error = close_out_err;
    g_rename_error = rename_err;
    g_pthread_create_error = pthread_err;
    g_app_data_utf_null = app_data_utf_null;
}

extern "C" __declspec(dllexport) void inject_stale_buffer() {
    g_files[0].data = static_cast<unsigned char*>(malloc(16));
    g_files[0].size = 16;
    g_files[0].present = true;
}

extern "C" __declspec(dllexport) void run_pre(const char* process_name) {
    zygisk::AppSpecializeArgs args { process_name, nullptr };
    g_mod.preAppSpecialize(process_name ? &args : nullptr);
}

extern "C" __declspec(dllexport) void run_post(const char* app_data_dir, int pass_null_args) {
    zygisk::AppSpecializeArgs args { nullptr, app_data_dir };
    g_mod.postAppSpecialize(pass_null_args ? nullptr : &args);
}

extern "C" __declspec(dllexport) void run_deferred_shell() {
    if (g_deferred_fn) {
        auto fn = g_deferred_fn;
        auto ctx = g_deferred_ctx;
        g_deferred_fn = nullptr;
        g_deferred_ctx = nullptr;
        fn(ctx);
    }
}

extern "C" __declspec(dllexport) int metric(int index) {
    int values[] = {
        g_target ? 1 : 0,
        g_sources_ok ? 1 : 0,
        g_live_fds,
        g_live_allocs,
        g_violations,
        g_dlopen_calls,
        g_payload_starts,
        g_dlclose_options,
        g_temp_unlinks,
        g_pthread_created,
        g_logs_error,
        g_alloc_calls,
        g_free_calls,
        g_max_live_fds,
    };
    return values[index];
}

extern "C" __declspec(dllexport) int read_dst(const char* path, unsigned char* out, size_t cap) {
    int idx = find_dst(path);
    if (idx < 0) return -1;
    size_t n = g_dst[idx].size;
    if (out && n > 0) {
        size_t copy = n < cap ? n : cap;
        memcpy(out, g_dst[idx].bytes, copy);
    }
    return static_cast<int>(n);
}
'''

S_IFREG = 0o100644
S_IFDIR = 0o040755
S_IFLNK = 0o120777
MAX_PAYLOAD_BYTES = 16 * 1024 * 1024


@unittest.skipUnless(os.name == "nt", "freestanding Windows memory-staging fixture")
class MemoryStagingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        parent = Path(tempfile.gettempdir()) / "opencode"
        parent.mkdir(exist_ok=True)
        cls.temp = tempfile.TemporaryDirectory(prefix="vd-mem-staging-", dir=parent)
        cls.addClassCleanup(cls.temp.cleanup)
        out = Path(cls.temp.name)

        config = (ROOT / "mod/native/vdhs_config.h").read_text(encoding="utf-8")
        config = config.replace("#include <stdio.h>", "")
        mod_cfg = (ROOT / "zygisk/jni/vdhs_module_config.h").read_text(encoding="utf-8")
        mod_cfg = mod_cfg.replace('#include "../../mod/native/vdhs_config.h"', "")
        module = (ROOT / "zygisk/jni/module.cpp").read_text(encoding="utf-8")
        body = module[module.index("#define TAG "):]

        src_path = out / "staging.cpp"
        src_path.write_text(
            HARNESS_HEADER + "\n" + config + "\n" + mod_cfg + "\n" + body + "\n" + HARNESS_FOOTER,
            encoding="utf-8",
            newline="\n",
        )

        sdk_env = os.environ.get("ANDROID_SDK_ROOT") or os.environ.get("ANDROID_HOME")
        if not sdk_env:
            sdk_file = ROOT / "tools/sdk-path.txt"
            if sdk_file.is_file():
                sdk_env = sdk_file.read_text(encoding="utf-8").strip()
        sdk = Path(sdk_env) if sdk_env else (Path.home() / ".cache/pico-android/sdk")
        llvm = sdk / "ndk/26.1.10909125/toolchains/llvm/prebuilt/windows-x86_64/bin"
        commands = [
            [
                str(llvm / "clang++.exe"),
                "--target=x86_64-pc-windows-msvc",
                "-ffreestanding",
                "-fno-stack-protector",
                "-fno-builtin",
                "-fno-exceptions",
                "-fno-rtti",
                "-O2",
                "-Wall",
                "-Wextra",
                "-Wno-unused-parameter",
                "-Werror",
                "-c",
                str(src_path),
                "-o",
                str(out / "staging.obj"),
            ],
            [
                str(llvm / "ld.lld.exe"),
                "-flavor",
                "link",
                "/dll",
                "/noentry",
                "/nodefaultlib",
                "/machine:x64",
                "/out:" + str(out / "staging.dll"),
                str(out / "staging.obj"),
            ],
        ]
        for cmd in commands:
            res = subprocess.run(cmd, capture_output=True, timeout=60)
            if res.returncode:
                raise AssertionError(res.stdout.decode("utf-8", "replace") + res.stderr.decode("utf-8", "replace"))

        cls.lib = ctypes.CDLL(str(out / "staging.dll"))
        cls.lib.reset_all.argtypes = []
        cls.lib.add_src.argtypes = [
            ctypes.c_char_p, ctypes.c_int, ctypes.c_int, ctypes.c_int,
            ctypes.c_uint, ctypes.c_longlong,
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
        ]
        cls.lib.add_dst.argtypes = [
            ctypes.c_char_p, ctypes.c_uint, ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_int, ctypes.c_int,
        ]
        cls.lib.set_faults.argtypes = [ctypes.c_int] * 12
        cls.lib.set_mesh_race.argtypes = [ctypes.c_int, ctypes.c_uint, ctypes.c_int]
        cls.lib.inject_stale_buffer.argtypes = []
        cls.lib.run_pre.argtypes = [ctypes.c_char_p]
        cls.lib.run_post.argtypes = [ctypes.c_char_p, ctypes.c_int]
        cls.lib.run_deferred_shell.argtypes = []
        cls.lib.metric.argtypes = [ctypes.c_int]
        cls.lib.metric.restype = ctypes.c_int
        cls.lib.read_dst.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_size_t]
        cls.lib.read_dst.restype = ctypes.c_int

        kernel = ctypes.WinDLL("kernel32", use_last_error=True)
        kernel.FreeLibrary.argtypes = [ctypes.c_void_p]
        kernel.FreeLibrary.restype = ctypes.c_int
        cls.addClassCleanup(lambda: kernel.FreeLibrary(cls.lib._handle))

    def setUp(self):
        self.lib.reset_all()

    def add_src(
        self, name, data=b"", *, exists=True, open_err=0, fstat_err=0,
        mode=S_IFREG, stat_size=None, eintr=0, chunk=0, read_err_at=0, read_err=0,
    ):
        if stat_size is None:
            stat_size = len(data)
        self.lib.add_src(
            name.encode(), int(exists), open_err, fstat_err,
            mode, stat_size, data, len(data), eintr, chunk, read_err_at, read_err,
        )

    def add_dst(self, path, data=b"", *, mode=S_IFREG, lstat_err=0, unlink_err=0):
        self.lib.add_dst(path.encode(), mode, data, len(data), lstat_err, unlink_err)

    def set_faults(
        self, *, fail_malloc_at=0, mkdir_err=0, mkstemp_err=0,
        write_eintr=0, write_chunk=0, write_err_at=0, write_err=0, write_zero_at=0,
        close_out_err=0, rename_err=0, pthread_err=0, app_data_utf_null=0,
    ):
        self.lib.set_faults(
            fail_malloc_at, mkdir_err, mkstemp_err,
            write_eintr, write_chunk, write_err_at, write_err, write_zero_at,
            close_out_err, rename_err, pthread_err, app_data_utf_null,
        )

    def metrics(self):
        names = [
            "target", "sources_ok", "live_fds", "live_allocs", "violations",
            "dlopen_calls", "payload_starts", "dlclose_options", "temp_unlinks",
            "pthread_created", "logs_error", "alloc_calls", "free_calls", "max_live_fds",
        ]
        return {name: self.lib.metric(i) for i, name in enumerate(names)}

    def read_dst(self, path):
        buf = ctypes.create_string_buffer(256)
        n = self.lib.read_dst(path.encode(), buf, 256)
        if n < 0:
            return None
        return buf.raw[:n]

    def add_minimal_vd_sources(self):
        self.add_src("payload/mode.txt", b"2\n")
        self.add_src("payload/libvdhs.so", b"\x7fELF-vdhs-payload")
        self.add_src("payload/VdHsMod.dll", b"MZ-managed-mod")
        self.add_src("payload/hand_mesh_fb.bin", b"VDHM-default-mesh")

    def test_full_memory_staging_closes_all_fds_and_frees_all_buffers(self):
        self.add_src("payload/mode.txt", b"2\n")
        self.add_src("payload/libvdhs.so", b"\x7fELF-payload-bytes", eintr=2, chunk=5)
        self.add_src("payload/VdHsMod.dll", b"MZ-mod-bytes", eintr=1, chunk=3)
        self.add_src("payload/ui_zh.txt", b"zh-table")
        self.add_src("payload/backend.txt", b"")  # 0-byte optional file is allowed
        self.add_src("payload/hand_mesh_fb.bin", b"VDHM-bundled")
        # Stale optional file should be unlinked because source is absent.
        self.add_dst("/app/vdhs/0Harmony.dll", b"stale-harmony")
        self.set_faults(write_eintr=2, write_chunk=4)

        self.lib.run_pre(b"VirtualDesktop.Android")
        m_pre = self.metrics()
        self.assertEqual(m_pre["target"], 1)
        self.assertEqual(m_pre["sources_ok"], 1)
        self.assertEqual(m_pre["live_fds"], 0, "payload FDs must not survive preAppSpecialize")
        self.assertGreater(m_pre["live_allocs"], 0)
        self.assertEqual(m_pre["violations"], 0)

        self.lib.run_post(b"/app", 0)
        m_post = self.metrics()
        self.assertEqual(m_post["live_fds"], 0)
        self.assertEqual(m_post["live_allocs"], 0, "all staged buffers must be freed")
        self.assertEqual(m_post["violations"], 0)
        self.assertEqual(m_post["dlopen_calls"], 1)
        self.assertEqual(m_post["payload_starts"], 1)
        self.assertEqual(m_post["dlclose_options"], 1)
        self.assertEqual(self.read_dst("/app/vdhs/libvdhs.so"), b"\x7fELF-payload-bytes")
        self.assertEqual(self.read_dst("/app/vdhs/VdHsMod.dll"), b"MZ-mod-bytes")
        self.assertEqual(self.read_dst("/app/vdhs/ui_zh.txt"), b"zh-table")
        self.assertEqual(self.read_dst("/app/vdhs/backend.txt"), b"")
        self.assertEqual(self.read_dst("/app/vdhs/hand_mesh_fb.bin"), b"VDHM-bundled")
        self.assertIsNone(self.read_dst("/app/vdhs/0Harmony.dll"))

    def test_install_if_missing_preserves_existing_regular_mesh(self):
        self.add_minimal_vd_sources()
        self.add_dst("/app/vdhs/hand_mesh_fb.bin", b"USER-CUSTOM-MESH", mode=S_IFREG)

        self.lib.run_pre(b"VirtualDesktop.Android")
        self.lib.run_post(b"/app", 0)
        m = self.metrics()
        self.assertEqual(m["live_fds"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)
        self.assertEqual(m["payload_starts"], 1)
        self.assertEqual(self.read_dst("/app/vdhs/hand_mesh_fb.bin"), b"USER-CUSTOM-MESH")

    def test_install_if_missing_rejects_non_regular_existing_mesh(self):
        self.add_minimal_vd_sources()
        self.add_dst("/app/vdhs/hand_mesh_fb.bin", b"", mode=S_IFLNK)

        self.lib.run_pre(b"VirtualDesktop.Android")
        self.lib.run_post(b"/app", 0)
        m = self.metrics()
        self.assertEqual(m["live_fds"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)
        self.assertEqual(m["dlopen_calls"], 0)
        self.assertEqual(m["payload_starts"], 0)

    def test_max_size_guard_rejects_oversized_file_and_cleans_up(self):
        self.add_src("payload/mode.txt", b"2\n")
        self.add_src("payload/libvdhs.so", b"\x7fELF-ok")
        self.add_src("payload/VdHsMod.dll", b"MZ-too-big", stat_size=MAX_PAYLOAD_BYTES + 1)

        self.lib.run_pre(b"VirtualDesktop.Android")
        m = self.metrics()
        self.assertEqual(m["sources_ok"], 0)
        self.assertEqual(m["live_fds"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)

        self.lib.run_post(b"/app", 0)
        m_post = self.metrics()
        self.assertEqual(m_post["dlopen_calls"], 0)
        self.assertEqual(m_post["live_allocs"], 0)
        self.assertEqual(m_post["dlclose_options"], 1)

    def test_required_empty_non_regular_shrunk_and_grown_files_fail_cleanly(self):
        cases = [
            ("required empty", dict(data=b"", stat_size=0)),
            ("non-regular dir", dict(data=b"abc", mode=S_IFDIR)),
            ("negative size", dict(data=b"abc", stat_size=-1)),
            ("file shrank before EOF", dict(data=b"short", stat_size=10)),
            ("file grew after fstat", dict(data=b"0123456789EXTRA", stat_size=10)),
            ("optional 0-byte grew", dict(opt=True, data=b"X", stat_size=0)),
            ("read I/O error mid-stream", dict(data=b"0123456789", chunk=4, read_err_at=4, read_err=5)),
            ("fstat error", dict(data=b"0123456789", fstat_err=13)),
        ]
        for label, cfg in cases:
            with self.subTest(label=label):
                self.lib.reset_all()
                self.add_src("payload/mode.txt", b"2\n")
                self.add_src("payload/libvdhs.so", b"\x7fELF-first-buffered")
                if cfg.pop("opt", False):
                    self.add_src("payload/VdHsMod.dll", b"MZ-ok")
                    self.add_src("payload/ui_zh.txt", **cfg)
                else:
                    self.add_src("payload/VdHsMod.dll", **cfg)
                self.lib.run_pre(b"VirtualDesktop.Android")
                m = self.metrics()
                self.assertEqual(m["sources_ok"], 0, label)
                self.assertEqual(m["live_fds"], 0, label)
                self.assertEqual(m["live_allocs"], 0, label)
                self.assertEqual(m["violations"], 0, label)

    def test_malloc_failure_frees_previously_buffered_files(self):
        self.add_minimal_vd_sources()
        # First malloc succeeds (libvdhs.so), second fails (VdHsMod.dll).
        self.set_faults(fail_malloc_at=2)
        self.lib.run_pre(b"VirtualDesktop.Android")
        m = self.metrics()
        self.assertEqual(m["sources_ok"], 0)
        self.assertEqual(m["live_fds"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)

    def test_default_build_ignores_alternate_clients_and_secondary_processes(self):
        for name in (
            b"com.example.vd",
            b"com.example.virtualdesktop.custom",
            b"VirtualDesktop.Android:service",
            b"VirtualDesktop.Android.other",
        ):
            with self.subTest(process=name):
                self.lib.reset_all()
                self.add_minimal_vd_sources()
                self.lib.run_pre(name)
                self.assertEqual(self.metrics()["target"], 0)
                self.assertEqual(self.metrics()["live_fds"], 0)

    def test_defensive_cleanup_at_start_of_pre_app_specialize(self):
        self.lib.inject_stale_buffer()
        self.assertEqual(self.metrics()["live_allocs"], 1)
        # Non-target process still clears leftover buffers before returning.
        self.lib.run_pre(b"com.example.unrelated")
        m = self.metrics()
        self.assertEqual(m["target"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["dlclose_options"], 1)
        self.assertEqual(m["violations"], 0)

    def test_post_app_specialize_error_paths_free_all_buffers(self):
        # 1) null args, 2) null app_data_dir, 3) GetStringUTFChars returns null,
        # 4) path too long, 5) shell pthread_create failure.
        long_path = b"/" + b"a" * 1025
        cases = [
            ("null args", b"VirtualDesktop.Android", None, 1, {}),
            ("null app_data_dir", b"VirtualDesktop.Android", None, 0, {}),
            ("null utf chars", b"VirtualDesktop.Android", b"/app", 0, dict(app_data_utf_null=1)),
            ("path too long", b"VirtualDesktop.Android", long_path, 0, {}),
            ("shell pthread failure", b"com.picoxr.xrshell", b"/shell", 0, dict(pthread_err=11)),
        ]
        for label, proc, data_dir, null_args, faults in cases:
            with self.subTest(label=label):
                self.lib.reset_all()
                self.add_minimal_vd_sources()
                self.add_src("payload/libvdhs_shell.so", b"\x7fELF-shell")
                self.set_faults(**faults)
                self.lib.run_pre(proc)
                self.assertEqual(self.metrics()["sources_ok"], 1, label)
                self.assertGreater(self.metrics()["live_allocs"], 0, label)
                self.lib.run_post(data_dir, null_args)
                m = self.metrics()
                self.assertEqual(m["live_fds"], 0, label)
                self.assertEqual(m["live_allocs"], 0, label)
                self.assertEqual(m["dlopen_calls"], 0, label)
                self.assertEqual(m["dlclose_options"], 1, label)
                self.assertEqual(m["violations"], 0, label)

    def test_write_close_rename_and_mkdir_failures_unlink_temp_and_free_buffers(self):
        cases = [
            ("mkdir EACCES", dict(mkdir_err=13), 0),
            ("mkostemp EMFILE", dict(mkstemp_err=24), 0),
            ("write ENOSPC", dict(write_err_at=1, write_err=28), 1),
            ("write returns 0", dict(write_zero_at=1), 1),
            ("close EIO", dict(close_out_err=5), 1),
            ("rename EIO", dict(rename_err=5), 1),
        ]
        for label, faults, expected_unlinks in cases:
            with self.subTest(label=label):
                self.lib.reset_all()
                self.add_minimal_vd_sources()
                self.add_dst("/app/vdhs/libvdhs.so", b"PREVIOUS-GOOD-PAYLOAD")
                self.set_faults(**faults)
                self.lib.run_pre(b"VirtualDesktop.Android")
                self.lib.run_post(b"/app", 0)
                m = self.metrics()
                self.assertEqual(m["live_fds"], 0, label)
                self.assertEqual(m["live_allocs"], 0, label)
                self.assertEqual(m["dlopen_calls"], 0, label)
                self.assertEqual(m["temp_unlinks"], expected_unlinks, label)
                self.assertEqual(m["violations"], 0, label)
                self.assertEqual(self.read_dst("/app/vdhs/libvdhs.so"), b"PREVIOUS-GOOD-PAYLOAD", label)

    def test_mesh_no_overwrite_race_and_absent_bundled_mesh_never_unlinks_user_mesh(self):
        # 1) Absent bundled mesh must NEVER unlink an existing user mesh.
        self.add_src("payload/mode.txt", b"2\n")
        self.add_src("payload/libvdhs.so", b"\x7fELF-ok")
        self.add_src("payload/VdHsMod.dll", b"MZ-ok")
        self.add_dst("/app/vdhs/hand_mesh_fb.bin", b"USER-MESH-KEEP")
        self.lib.run_pre(b"VirtualDesktop.Android")
        self.lib.run_post(b"/app", 0)
        m = self.metrics()
        self.assertEqual(m["payload_starts"], 1)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)
        self.assertEqual(self.read_dst("/app/vdhs/hand_mesh_fb.bin"), b"USER-MESH-KEEP")

        # 2) Empty bundled mesh must be rejected at preAppSpecialize.
        self.lib.reset_all()
        self.add_src("payload/mode.txt", b"2\n")
        self.add_src("payload/libvdhs.so", b"\x7fELF-ok")
        self.add_src("payload/VdHsMod.dll", b"MZ-ok")
        self.add_src("payload/hand_mesh_fb.bin", b"", stat_size=0)
        self.lib.run_pre(b"VirtualDesktop.Android")
        m = self.metrics()
        self.assertEqual(m["sources_ok"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)

        # 3) Concurrent regular mesh appearing before link() is preserved without overwrite.
        self.lib.reset_all()
        self.add_minimal_vd_sources()
        self.lib.set_mesh_race(1, S_IFREG, 0)
        self.lib.run_pre(b"VirtualDesktop.Android")
        self.lib.run_post(b"/app", 0)
        m = self.metrics()
        self.assertEqual(m["payload_starts"], 1)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["temp_unlinks"], 1)
        self.assertEqual(m["violations"], 0)
        self.assertEqual(self.read_dst("/app/vdhs/hand_mesh_fb.bin"), b"RACED-USER-MESH")

        # 4) Concurrent non-regular entry appearing before link() fails closed.
        self.lib.reset_all()
        self.add_minimal_vd_sources()
        self.lib.set_mesh_race(1, S_IFLNK, 0)
        self.lib.run_pre(b"VirtualDesktop.Android")
        self.lib.run_post(b"/app", 0)
        m = self.metrics()
        self.assertEqual(m["payload_starts"], 0)
        self.assertEqual(m["dlopen_calls"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["temp_unlinks"], 1)
        self.assertEqual(m["violations"], 0)

    def test_optional_absent_mesh_and_open_lstat_unlink_errors(self):
        # Missing optional mesh source + missing destination succeeds cleanly.
        self.add_src("payload/mode.txt", b"2\n")
        self.add_src("payload/libvdhs.so", b"\x7fELF-ok")
        self.add_src("payload/VdHsMod.dll", b"MZ-ok")
        self.lib.run_pre(b"VirtualDesktop.Android")
        self.lib.run_post(b"/app", 0)
        m = self.metrics()
        self.assertEqual(m["sources_ok"], 1)
        self.assertEqual(m["payload_starts"], 1)
        self.assertEqual(m["live_fds"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)

        # Symlink (ELOOP) on optional file must fail closed and free earlier buffers.
        self.lib.reset_all()
        self.add_minimal_vd_sources()
        self.add_src("payload/ui_zh.txt", b"x", open_err=40)
        self.lib.run_pre(b"VirtualDesktop.Android")
        m = self.metrics()
        self.assertEqual(m["sources_ok"], 0)
        self.assertEqual(m["live_fds"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)

        # lstat EACCES on install_if_missing fails closed and frees buffers.
        self.lib.reset_all()
        self.add_minimal_vd_sources()
        self.add_dst("/app/vdhs/hand_mesh_fb.bin", b"x", lstat_err=13)
        self.lib.run_pre(b"VirtualDesktop.Android")
        self.lib.run_post(b"/app", 0)
        m = self.metrics()
        self.assertEqual(m["dlopen_calls"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)

        # unlink EACCES on stale optional file fails closed and frees buffers.
        self.lib.reset_all()
        self.add_minimal_vd_sources()
        self.add_dst("/app/vdhs/0Harmony.dll", b"stale", unlink_err=13)
        self.lib.run_pre(b"VirtualDesktop.Android")
        self.lib.run_post(b"/app", 0)
        m = self.metrics()
        self.assertEqual(m["dlopen_calls"], 0)
        self.assertEqual(m["live_allocs"], 0)
        self.assertEqual(m["violations"], 0)

    def test_shell_deferred_loader_stages_from_memory_and_frees_buffers(self):
        self.add_src("payload/mode.txt", b"2\n")
        self.add_src("payload/libvdhs_shell.so", b"\x7fELF-shell-payload")

        self.lib.run_pre(b"com.picoxr.xrshell")
        m_pre = self.metrics()
        self.assertEqual(m_pre["sources_ok"], 1)
        self.assertEqual(m_pre["live_fds"], 0)
        self.assertEqual(m_pre["live_allocs"], 1)

        self.lib.run_post(b"/shell", 0)
        m_post = self.metrics()
        self.assertEqual(m_post["pthread_created"], 1)
        self.assertEqual(m_post["dlclose_options"], 0, "must stay mapped while shell_loader runs")
        self.assertEqual(m_post["dlopen_calls"], 0)

        self.lib.run_deferred_shell()
        m_done = self.metrics()
        self.assertEqual(m_done["live_fds"], 0)
        self.assertEqual(m_done["live_allocs"], 0)
        self.assertEqual(m_done["dlopen_calls"], 1)
        self.assertEqual(m_done["payload_starts"], 1)
        self.assertEqual(m_done["violations"], 0)
        self.assertEqual(self.read_dst("/shell/vdhs/libvdhs_shell.so"), b"\x7fELF-shell-payload")


if __name__ == "__main__":
    unittest.main(verbosity=2)
