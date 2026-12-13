"""Verify build-time target-package parameterization across native, Java, shell, and packaging."""
import ctypes
import io
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_memory_staging as staging_mod  # noqa: E402


ROOT = Path(__file__).resolve().parents[2]
OFFICIAL = "VirtualDesktop.Android"
CUSTOM_LONG = "com.example.virtualdesktop.custom"


def find_sdk():
    for key in ("ANDROID_SDK_ROOT", "ANDROID_HOME"):
        val = os.environ.get(key)
        if val and Path(val).is_dir():
            return Path(val)
    sdk_file = ROOT / "tools/sdk-path.txt"
    if sdk_file.is_file():
        val = sdk_file.read_text(encoding="utf-8").strip()
        if val and Path(val).is_dir():
            return Path(val)
    default = Path.home() / ".cache/pico-android/sdk"
    return default if default.is_dir() else None


def find_jdk():
    jdk_file = ROOT / "tools/jdk-path.txt"
    if jdk_file.is_file():
        val = jdk_file.read_text(encoding="utf-8").strip()
        if val and (Path(val) / "bin/javac.exe").is_file():
            return Path(val)
    val = os.environ.get("JAVA_HOME")
    if val and (Path(val) / "bin/javac.exe").is_file():
        return Path(val)
    return None


def find_sh():
    git = shutil.which("git")
    if git:
        shell = Path(git).resolve().parent.parent / "bin/sh.exe"
        if shell.is_file():
            return str(shell)
    for cand in (os.environ.get("BASH"), shutil.which("sh")):
        if cand and Path(cand).is_file():
            return cand
    return None


SDK = find_sdk()
JDK = find_jdk()
PWSH = shutil.which("pwsh")
SH = find_sh()
LLVM_BIN = (
    SDK / "ndk/26.1.10909125/toolchains/llvm/prebuilt/windows-x86_64/bin"
    if SDK else None
)


class TargetPackageParameterizationTests(unittest.TestCase):
    @unittest.skipUnless(os.name == "nt" and LLVM_BIN and LLVM_BIN.is_dir(), "Windows NDK clang required")
    def test_module_macro_override_matches_only_custom_package(self):
        parent = Path(tempfile.gettempdir()) / "opencode"
        parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="vd-target-mod-", dir=parent) as tmp:
            out = Path(tmp)
            config = (ROOT / "mod/native/vdhs_config.h").read_text(encoding="utf-8").replace("#include <stdio.h>", "")
            mod_cfg = (ROOT / "zygisk/jni/vdhs_module_config.h").read_text(encoding="utf-8").replace(
                '#include "../../mod/native/vdhs_config.h"', ""
            )
            module = (ROOT / "zygisk/jni/module.cpp").read_text(encoding="utf-8")
            body = module[module.index("#define TAG "):]
            src_path = out / "staging.cpp"
            src_path.write_text(
                staging_mod.HARNESS_HEADER + "\n" + config + "\n" + mod_cfg + "\n" + body + "\n" + staging_mod.HARNESS_FOOTER,
                encoding="utf-8",
                newline="\n",
            )
            obj = out / "staging.obj"
            dll = out / "staging.dll"
            subprocess.run(
                [
                    str(LLVM_BIN / "clang++.exe"),
                    "--target=x86_64-pc-windows-msvc",
                    "-ffreestanding", "-fno-stack-protector", "-fno-builtin",
                    "-fno-exceptions", "-fno-rtti", "-O2",
                    "-Wall", "-Wextra", "-Wno-unused-parameter", "-Werror",
                    f'-DVDHS_TARGET_PACKAGE="{CUSTOM_LONG}"',
                    "-c", str(src_path), "-o", str(obj),
                ],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                [
                    str(LLVM_BIN / "ld.lld.exe"),
                    "-flavor", "link", "/dll", "/noentry", "/nodefaultlib",
                    "/machine:x64", "/out:" + str(dll), str(obj),
                ],
                check=True,
                capture_output=True,
            )
            lib = ctypes.CDLL(str(dll))
            kernel = ctypes.WinDLL("kernel32", use_last_error=True)
            kernel.FreeLibrary.argtypes = [ctypes.c_void_p]
            kernel.FreeLibrary.restype = ctypes.c_int
            try:
                lib.reset_all.argtypes = []
                lib.add_src.argtypes = [
                    ctypes.c_char_p, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                    ctypes.c_uint, ctypes.c_longlong,
                    ctypes.c_char_p, ctypes.c_size_t,
                    ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                ]
                lib.run_pre.argtypes = [ctypes.c_char_p]
                lib.metric.argtypes = [ctypes.c_int]
                lib.metric.restype = ctypes.c_int

                def add_min():
                    for name, data in (
                        (b"payload/mode.txt", b"2\n"),
                        (b"payload/libvdhs.so", b"\x7fELF-vdhs-payload"),
                        (b"payload/VdHsMod.dll", b"MZ-managed-mod"),
                    ):
                        lib.add_src(name, 1, 0, 0, staging_mod.S_IFREG, len(data), data, len(data), 0, 0, 0, 0)

                # Custom target matches and stages.
                lib.reset_all()
                add_min()
                lib.run_pre(CUSTOM_LONG.encode())
                self.assertEqual(lib.metric(0), 1)  # target
                self.assertEqual(lib.metric(1), 1)  # sources_ok
                self.assertEqual(lib.metric(2), 0)  # live_fds

                # Official default and secondary/similar names must NOT match.
                for other in (
                    OFFICIAL.encode(),
                    (CUSTOM_LONG + ":service").encode(),
                    (CUSTOM_LONG + ".other").encode(),
                ):
                    with self.subTest(other=other):
                        lib.reset_all()
                        add_min()
                        lib.run_pre(other)
                        self.assertEqual(lib.metric(0), 0)
                        self.assertEqual(lib.metric(2), 0)
            finally:
                kernel.FreeLibrary(lib._handle)

    @unittest.skipUnless(os.name == "nt" and LLVM_BIN and LLVM_BIN.is_dir(), "Windows NDK clang required")
    def test_shell_macro_override_handles_long_custom_package(self):
        parent = Path(tempfile.gettempdir()) / "opencode"
        parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="vd-target-shell-", dir=parent) as tmp:
            out = Path(tmp)
            shell_src = (ROOT / "mod/native/vdhs_shell.c").read_text(encoding="utf-8")
            snippet = shell_src[shell_src.index("#ifndef VDHS_TARGET_PACKAGE"):shell_src.index("static void* shell_thread(")]
            (out / "string.h").write_text(
                "#include <stddef.h>\n"
                "size_t strlen(const char*);\n"
                "void* memcpy(void*, const void*, size_t);\n"
                "int memcmp(const void*, const void*, size_t);\n",
                encoding="utf-8",
            )
            harness = r'''
#include <stddef.h>
#include "vdhs_shell_abi.h"
#include "vdhs_shell_policy.h"
#define PROP_VALUE_MAX 92
#define LOGI(...) ((void)0)
static unsigned char storage;
static int property_value, original_calls;
size_t strlen(const char* s) { size_t n = 0; while (s[n]) ++n; return n; }
void* memcpy(void* d, const void* s, size_t n) {
    unsigned char* a = d; const unsigned char* b = s;
    for (size_t i = 0; i < n; ++i) a[i] = b[i]; return d;
}
int memcmp(const void* a, const void* b, size_t n) {
    const unsigned char* x = a; const unsigned char* y = b;
    for (size_t i = 0; i < n; ++i) if (x[i] != y[i]) return x[i] - y[i]; return 0;
}
static int __system_property_get(const char* name, char* value) {
    (void)name; if (property_value < 0) return 0;
    value[0] = (char)('0' + property_value); value[1] = 0; return 1;
}
static void fake_original(void* self, const char* pkg, const void* state, int is_self) {
    (void)self; (void)pkg; (void)state; (void)is_self; ++original_calls;
}
''' + snippet + r'''
__declspec(dllexport) int evaluate(int value, const char* name) {
    g_disabled = &storage;
    g_original = fake_original;
    char package[24] = {0};
    size_t length = strlen(name);
    if (length <= 22) {
        package[0] = (char)(length << 1);
        memcpy(package + 1, name, length);
    } else {
        package[0] = 1;
        memcpy(package + 8, &length, sizeof length);
        memcpy(package + 16, &name, sizeof name);
    }
    int state = 6;
    property_value = value; storage = 1; original_calls = 0;
    hook_update(0, package, &state, 0);
    return storage | (original_calls << 8);
}
'''
            src = out / "shell_override.c"
            obj = out / "shell_override.obj"
            dll = out / "shell_override.dll"
            src.write_text(harness, encoding="utf-8", newline="\n")
            subprocess.run(
                [
                    str(LLVM_BIN / "clang.exe"),
                    "--target=x86_64-pc-windows-msvc",
                    "-ffreestanding", "-fno-stack-protector", "-fno-builtin",
                    "-O2", "-Wall", "-Wextra", "-Wno-unused-variable", "-Werror",
                    "-I", str(out), "-I", str(ROOT / "mod/native"),
                    f'-DVDHS_TARGET_PACKAGE="{CUSTOM_LONG}"',
                    "-c", str(src), "-o", str(obj),
                ],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                [
                    str(LLVM_BIN / "ld.lld.exe"),
                    "-flavor", "link", "/dll", "/noentry", "/nodefaultlib",
                    "/machine:x64", "/out:" + str(dll), str(obj),
                ],
                check=True,
                capture_output=True,
            )
            lib = ctypes.CDLL(str(dll))
            kernel = ctypes.WinDLL("kernel32", use_last_error=True)
            kernel.FreeLibrary.argtypes = [ctypes.c_void_p]
            kernel.FreeLibrary.restype = ctypes.c_int
            try:
                lib.evaluate.argtypes = [ctypes.c_int, ctypes.c_char_p]
                lib.evaluate.restype = ctypes.c_int
                self.assertEqual(lib.evaluate(1, CUSTOM_LONG.encode()), 1)
                self.assertEqual(lib.evaluate(0, CUSTOM_LONG.encode()), 0)
                for other in (
                    OFFICIAL.encode(),
                    (CUSTOM_LONG + ":service").encode(),
                    (CUSTOM_LONG + ".other").encode(),
                ):
                    self.assertEqual(lib.evaluate(1, other), 257)
            finally:
                kernel.FreeLibrary(lib._handle)

    @unittest.skipUnless(os.name == "nt" and LLVM_BIN and LLVM_BIN.is_dir(), "Windows NDK clang required")
    def test_mixedvr_local_macro_override(self):
        parent = Path(tempfile.gettempdir()) / "opencode"
        parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="vd-target-mvr-", dir=parent) as tmp:
            out = Path(tmp)
            local_files = (ROOT / "mixedvr/headset/local_files.h").read_text(encoding="utf-8")
            macro_block = local_files[local_files.index("#ifndef VDHS_TARGET_PACKAGE"):local_files.index("#define LOCAL_REQUEST")]
            src = out / "check_local.c"
            obj = out / "check_local.obj"
            dll = out / "check_local.dll"
            src.write_text(
                macro_block + "\n"
                "__declspec(dllexport) const char* get_local_app(void) { return LOCAL_APP; }\n",
                encoding="utf-8",
                newline="\n",
            )
            subprocess.run(
                [
                    str(LLVM_BIN / "clang.exe"),
                    "--target=x86_64-pc-windows-msvc",
                    "-ffreestanding", "-fno-stack-protector", "-O2", "-Wall", "-Wextra", "-Werror",
                    f'-DVDHS_TARGET_PACKAGE="{CUSTOM_LONG}"',
                    "-c", str(src), "-o", str(obj),
                ],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                [
                    str(LLVM_BIN / "ld.lld.exe"),
                    "-flavor", "link", "/dll", "/noentry", "/nodefaultlib",
                    "/machine:x64", "/out:" + str(dll), str(obj),
                ],
                check=True,
                capture_output=True,
            )
            lib = ctypes.CDLL(str(dll))
            kernel = ctypes.WinDLL("kernel32", use_last_error=True)
            kernel.FreeLibrary.argtypes = [ctypes.c_void_p]
            kernel.FreeLibrary.restype = ctypes.c_int
            try:
                lib.get_local_app.restype = ctypes.c_char_p
                self.assertEqual(lib.get_local_app(), CUSTOM_LONG.encode())
            finally:
                kernel.FreeLibrary(lib._handle)

    @unittest.skipUnless(SH, "sh unavailable")
    def test_service_script_uses_target_package_variable(self):
        parent = Path(tempfile.gettempdir()) / "opencode"
        parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="vd-target-svc-", dir=parent) as tmp:
            root = Path(tmp)
            (root / "payload").mkdir()
            (root / "payload/mode.txt").write_bytes(b"2\n")
            (root / "data" / CUSTOM_LONG / "vdhs").mkdir(parents=True)
            (root / "data" / OFFICIAL / "vdhs").mkdir(parents=True)
            (root / "data" / CUSTOM_LONG / "vdhs/system_gestures.txt").write_bytes(b"1\n")
            (root / "data" / OFFICIAL / "vdhs/system_gestures.txt").write_bytes(b"0\n")

            source = (ROOT / "zygisk/service.sh").read_text(encoding="utf-8")
            self.assertIn(f"TARGET_PACKAGE={OFFICIAL}", source)
            source = source.replace(f"TARGET_PACKAGE={OFFICIAL}", f"TARGET_PACKAGE={CUSTOM_LONG}", 1)
            source = source.replace("/data/adb/vdhs_zygisk.log", "./service.log")
            source = source.replace("/data/data/$TARGET_PACKAGE", "./data/$TARGET_PACKAGE")
            (root / "service.sh").write_bytes(source.encode("utf-8"))
            runner = """getprop() { printf '1'; }
date() { printf 'now'; }
setprop() { printf '%s=%s\\n' "$1" "$2" >> ./props.log; }
sleep() { exit 0; }
. ./service.sh
wait
"""
            (root / "run.sh").write_bytes(runner.encode("utf-8"))
            res = subprocess.run([SH, "./run.sh"], cwd=root, capture_output=True, text=True, timeout=15)
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual((root / "props.log").read_text().splitlines(), ["vdhs.system_gestures=1"])

    @unittest.skipUnless(PWSH and SDK and JDK, "pwsh, Android SDK, and JDK 17 required")
    def test_coldstart_custom_target_build_keeps_source_clean(self):
        target_java = ROOT / "coldstart/java/org/vdpico/capability/CapabilityTarget.java"
        before = target_java.read_bytes()
        parent = Path(tempfile.gettempdir()) / "opencode"
        parent.mkdir(exist_ok=True)
        with tempfile.TemporaryDirectory(prefix="vd-target-cap-", dir=parent) as tmp:
            res = subprocess.run(
                [
                    PWSH, "-NoProfile", "-File", str(ROOT / "coldstart/build.ps1"),
                    "-SdkRoot", str(SDK), "-JdkRoot", str(JDK),
                    "-TargetPackage", CUSTOM_LONG, "-OutputPath", tmp,
                ],
                capture_output=True,
                text=True,
                timeout=60,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            dex = (Path(tmp) / "dex/classes.dex").read_bytes()
            self.assertIn(CUSTOM_LONG.encode(), dex)
            self.assertNotIn(OFFICIAL.encode(), dex)
            with zipfile.ZipFile(Path(tmp) / "control.jar") as jar:
                jar_dex = jar.read("classes.dex")
                self.assertIn(CUSTOM_LONG.encode(), jar_dex)
                self.assertNotIn(OFFICIAL.encode(), jar_dex)
        self.assertEqual(target_java.read_bytes(), before)

    @unittest.skipUnless(PWSH, "pwsh required")
    def test_build_scripts_reject_invalid_target_packages(self):
        invalid = [
            "",
            "SingleSegment",
            "VirtualDesktop.Android:service",
            "../etc.passwd",
            "com.example.bad pkg",
            "com.example.bad;id",
            "com.example.123bad",
            "com." + "a" * 126,
        ]
        for script in (ROOT / "zygisk/build.ps1", ROOT / "coldstart/build.ps1"):
            for pkg in invalid:
                with self.subTest(script=script.name, pkg=pkg):
                    res = subprocess.run(
                        [PWSH, "-NoProfile", "-File", str(script), "-TargetPackage", pkg],
                        capture_output=True,
                        text=True,
                        timeout=30,
                    )
                    self.assertNotEqual(res.returncode, 0, f"Unexpectedly accepted {pkg!r}")
                    self.assertIn("Invalid -TargetPackage", res.stdout + res.stderr)

    @unittest.skipUnless(PWSH and SDK and JDK, "pwsh, Android SDK, and JDK 17 required")
    def test_end_to_end_custom_target_pack_and_isolation(self):
        default_zip = ROOT / "zygisk/dist/vdhs_zygisk.zip"
        default_zip_before = default_zip.read_bytes() if default_zip.is_file() else None
        custom_dir = ROOT / "zygisk/dist/custom" / CUSTOM_LONG
        if custom_dir.exists():
            shutil.rmtree(custom_dir)
        try:
            res = subprocess.run(
                [
                    PWSH, "-NoProfile", "-File", str(ROOT / "zygisk/build.ps1"),
                    "-Pack", "-TargetPackage", CUSTOM_LONG,
                ],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=240,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

            # Default archive must remain completely untouched.
            if default_zip_before is not None:
                self.assertEqual(default_zip.read_bytes(), default_zip_before)

            custom_zip = custom_dir / "vdhs_zygisk.zip"
            custom_installer = custom_dir / "install-vd-picoenhance.ps1"
            custom_mesh = custom_dir / "hand_mesh_fb.bin"
            self.assertTrue(custom_zip.is_file())
            self.assertEqual(custom_installer.read_bytes(), (ROOT / "tools/install-vd-picoenhance.ps1").read_bytes())
            self.assertEqual(custom_mesh.read_bytes(), (ROOT / "assets/mesh/hand_mesh_fb.bin").read_bytes())

            custom_bytes = CUSTOM_LONG.encode()
            official_bytes = OFFICIAL.encode()
            with zipfile.ZipFile(custom_zip) as archive:
                for entry in (
                    "zygisk/arm64-v8a.so",
                    "payload/libvdhs_shell.so",
                    "capability/classes.dex",
                    "bin/vdhs-mixedvrd",
                    "service.sh",
                    "customize.sh",
                    "module.prop",
                ):
                    data = archive.read(entry)
                    self.assertIn(custom_bytes, data, f"{entry} missing custom package")
                    self.assertNotIn(official_bytes, data, f"{entry} leaked official package")
                with zipfile.ZipFile(io.BytesIO(archive.read("capability/control.jar"))) as jar:
                    jar_dex = jar.read("classes.dex")
                    self.assertIn(custom_bytes, jar_dex)
                    self.assertNotIn(official_bytes, jar_dex)
                self.assertEqual(archive.read("payload/hand_mesh_fb.bin"), custom_mesh.read_bytes())

                for text_entry in ("service.sh", "customize.sh", "module.prop"):
                    raw = archive.read(text_entry)
                    self.assertFalse(raw.startswith(b"\xef\xbb\xbf"), f"{text_entry} has BOM")
                    self.assertNotIn(b"\r", raw, f"{text_entry} has CRLF")

                prop = archive.read("module.prop").decode("utf-8")
                self.assertIn("id=vdhs_zygisk\n", prop)
                self.assertIn(f"name=VD-PicoEnhance ({CUSTOM_LONG})\n", prop)
                self.assertIn(f"targetPackage={CUSTOM_LONG}\n", prop)
        finally:
            if custom_dir.exists():
                shutil.rmtree(custom_dir)
            custom_parent = ROOT / "zygisk/dist/custom"
            if custom_parent.is_dir() and not any(custom_parent.iterdir()):
                custom_parent.rmdir()


if __name__ == "__main__":
    unittest.main()
