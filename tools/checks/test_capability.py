"""Exercise the production VD-only PMS overlay with small Android host doubles."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
JDK = Path(os.environ['JAVA_HOME']) if os.environ.get('JAVA_HOME') else None
JAVAC = str(JDK / 'bin/javac.exe') if JDK else shutil.which('javac')
JAVA = str(JDK / 'bin/java.exe') if JDK else shutil.which('java')
SDK = Path(os.environ['ANDROID_SDK_ROOT']) if os.environ.get('ANDROID_SDK_ROOT') else None

STUBS = {
    'android/os/Bundle.java': '''package android.os;
public class Bundle {
    private final java.util.Map<String,Object> values = new java.util.HashMap<String,Object>();
    public Bundle() { }
    public Bundle(Bundle source) { values.putAll(source.values); }
    public boolean containsKey(String key) { return values.containsKey(key); }
    public Object get(String key) { return values.get(key); }
    public java.util.Set<String> keySet() { return values.keySet(); }
    public void putInt(String key, int value) { values.put(key, Integer.valueOf(value)); }
    public void putString(String key, String value) { values.put(key, value); }
    public void putAll(Bundle source) { values.putAll(source.values); }
    public void remove(String key) { values.remove(key); }
    public boolean isEmpty() { return values.isEmpty(); }
}''',
    'android/os/Process.java': '''package android.os;
public class Process { public static int myPid() { return 123; } public static int myUid() { return 1000; } }''',
    'android/os/IBinder.java': '''package android.os;
public interface IBinder { Object queryLocalInterface(String descriptor); }''',
    'android/os/ServiceManager.java': '''package android.os;
public class ServiceManager {
    public static Object current;
    public static boolean failNextCheck;
    public static IBinder checkService(String name) {
        if (failNextCheck) { failNextCheck = false; throw new RuntimeException("transient binder failure"); }
        if (!"package".equals(name) || current == null) return null;
        return new IBinder() { public Object queryLocalInterface(String descriptor) { return current; } };
    }
}''',
    'android/net/Credentials.java': '''package android.net;
public class Credentials {
    public int getUid() { return 1000; }
    public int getPid() { return 123; }
}''',
    'android/net/LocalSocketAddress.java': '''package android.net;
public class LocalSocketAddress {
    public enum Namespace { ABSTRACT }
    public LocalSocketAddress(String name, Namespace ns) { }
}''',
    'android/net/LocalSocket.java': '''package android.net;
public class LocalSocket implements java.io.Closeable {
    public void connect(LocalSocketAddress a) throws java.io.IOException { }
    public void setSoTimeout(int ms) throws java.io.IOException { }
    public Credentials getPeerCredentials() throws java.io.IOException { return new Credentials(); }
    public java.io.OutputStream getOutputStream() throws java.io.IOException { return null; }
    public java.io.InputStream getInputStream() throws java.io.IOException { return null; }
    public void shutdownOutput() throws java.io.IOException { }
    public void close() throws java.io.IOException { }
}''',
    'android/system/ErrnoException.java': '''package android.system;
public class ErrnoException extends Exception {
    private static final long serialVersionUID = 1L;
    public final int errno;
    public ErrnoException(String f, int e) { this.errno = e; }
}''',
    'android/system/OsConstants.java': '''package android.system;
public final class OsConstants { public static final int ECONNREFUSED = 111, ENOENT = 2; }''',
    'android/system/Os.java': '''package android.system;
public final class Os { public static String strerror(int e) { return "err-" + e; } }''',
    'android/util/ArrayMap.java': '''package android.util;
public class ArrayMap<K,V> extends java.util.HashMap<K,V> { private static final long serialVersionUID = 1L; }''',
    'android/util/Log.java': '''package android.util;
public class Log { public static int i(String tag, String text) { return 0; } }''',
    'android/content/pm/PackageManager.java': '''package android.content.pm;
public class PackageManager { public static final int GET_META_DATA = 128; }''',
    'android/content/pm/ApplicationInfo.java': '''package android.content.pm;
public class ApplicationInfo { public String packageName; public android.os.Bundle metaData; }''',
    'android/content/pm/PackageParser.java': '''package android.content.pm;
public class PackageParser {
    public static class Package { public String packageName; public android.os.Bundle mAppMetaData; }
}''',
    'com/android/server/pm/PackageManagerService.java': '''package com.android.server.pm;
public class PackageManagerService {
    public final android.util.ArrayMap<String,Object> mPackages =
        new android.util.ArrayMap<String,Object>();
    public int reads, failRead;
    public android.content.pm.ApplicationInfo getApplicationInfo(String name, int flags, int user) {
        if (++reads == failRead) throw new IllegalStateException("test read failure");
        Object raw = mPackages.get(name);
        if (!(raw instanceof android.content.pm.PackageParser.Package)) return null;
        android.content.pm.PackageParser.Package pkg = (android.content.pm.PackageParser.Package) raw;
        android.content.pm.ApplicationInfo info = new android.content.pm.ApplicationInfo();
        info.packageName = pkg.packageName;
        info.metaData = pkg.mAppMetaData == null ? null : new android.os.Bundle(pkg.mAppMetaData);
        return info;
    }
}''',
}

HARNESS = r'''import android.os.Bundle;
import android.content.pm.PackageParser.Package;
import com.android.server.pm.PackageManagerService;
import java.lang.reflect.*;

public class CapabilityHarness {
    static final String TARGET = "VirtualDesktop.Android", KEY = "handtracking";
    static final Class<?> ENGINE;
    static final Constructor<?> NEW;
    static final Method COMMAND;
    static {
        try {
            ENGINE = Class.forName("org.vdpico.capability.CapabilityServer$Engine");
            NEW = ENGINE.getDeclaredConstructor(boolean.class); NEW.setAccessible(true);
            COMMAND = ENGINE.getDeclaredMethod("command", String.class); COMMAND.setAccessible(true);
        } catch (Exception error) { throw new RuntimeException(error); }
    }
    static void check(boolean ok, String message) { if (!ok) throw new AssertionError(message); }
    static Object field(Object value, String name) throws Exception {
        Field field = value.getClass().getDeclaredField(name); field.setAccessible(true); return field.get(value);
    }
    static Package pkg(Bundle metadata) {
        Package value = new Package(); value.packageName = TARGET; value.mAppMetaData = metadata; return value;
    }
    static Object command(Object engine, String command, String expected) throws Exception {
        Object value = COMMAND.invoke(engine, command);
        check(expected.equals(field(value, "phase")), "unexpected phase: " + field(value, "phase"));
        return value;
    }
    public static void main(String[] args) throws Exception {
        String scenario = args[0];
        if (scenario.equals("firmware")) {
            Class<?> protocol = Class.forName("org.vdpico.capability.CapabilityProtocol");
            Method verified = protocol.getDeclaredMethod("isVerifiedFirmware", int.class, String.class);
            Method eligible = protocol.getDeclaredMethod("isEligibleFirmware", int.class, String.class);
            verified.setAccessible(true);
            eligible.setAccessible(true);
            String verifiedFp = "Pico/Phoenix/PICOA8110:10/5.13.7/smartcm.1761755159:user/dev-keys";
            check(Boolean.TRUE.equals(verified.invoke(null, 29, verifiedFp)), "rejected verified 5.13.7");
            check(Boolean.TRUE.equals(eligible.invoke(null, 29, verifiedFp)), "verified build not eligible");
            String[] eligibleOnly = {
                "Pico/Phoenix_G/PICOA8110:10/5.13.3/smartcm.1750000000:user/release-keys",
                "Pico/Phoenix/PICOA8110:10/5.9.2/smartcm.1700000000:user/release-keys",
                "Pico/PICO4/A8110:10/5.12.0/smartcm.1720000000:user/release-keys",
            };
            for (String fp : eligibleOnly) {
                check(Boolean.FALSE.equals(verified.invoke(null, 29, fp)), "unverified build treated as verified: " + fp);
                check(Boolean.TRUE.equals(eligible.invoke(null, 29, fp)), "rejected PICO 4/4 Pro Android 10 firmware: " + fp);
                check(Boolean.FALSE.equals(eligible.invoke(null, 34, fp)), "accepted non-API-29 firmware: " + fp);
            }
            for (String fp : new String[] {
                null, "", "Oculus/hollywood/hollywood:10/...", "PicoDevice/x",
                "pico/Neo3/PICOA7H10:10/5.11.0/smartcm.1710000000:user/release-keys"
            }) {
                check(Boolean.FALSE.equals(eligible.invoke(null, 29, fp)), "accepted ineligible firmware: " + fp);
            }
            System.out.println("PASS firmware");
            return;
        }
        if (scenario.equals("client-unsupported")) {
            Class<?> client = Class.forName("org.vdpico.capability.CapabilityClient");
            Method parse = client.getDeclaredMethod("parseResponse", String.class, int.class, String.class);
            parse.setAccessible(true);
            Object st = parse.invoke(null, "status", 123, "VDC1 123 1 unsupported unobserved 0 error");
            check(((Integer) field(st, "exit")).intValue() == 2, "status unsupported must exit 2");
            Object en = parse.invoke(null, "enable", 123, "VDC1 123 1 unsupported unobserved 0 error");
            check(((Integer) field(en, "exit")).intValue() == 2, "enable unsupported must exit 2");
            Object dis = parse.invoke(null, "disable", 123, "VDC1 123 0 unsupported unobserved 0 ok");
            check(((Integer) field(dis, "exit")).intValue() == 0, "disable unsupported must exit 0");
            System.out.println("PASS client-unsupported");
            return;
        }
        if (scenario.equals("unsupported-layout")) {
            android.os.ServiceManager.current = new Object();
            Object engine = NEW.newInstance(true);
            command(engine, "status", "unsupported");
            command(engine, "enable", "unsupported");
            Object disabled = command(engine, "disable", "unsupported");
            Method line = disabled.getClass().getDeclaredMethod("line", boolean.class);
            line.setAccessible(true);
            check(((String) line.invoke(disabled, true)).endsWith(" unsupported unobserved 0 ok\n"),
                "disable on unsupported layout should acknowledge ok");
            Method monitor = ENGINE.getDeclaredMethod("monitorLoop");
            monitor.setAccessible(true);
            monitor.invoke(engine); // Must return immediately instead of spinning every second.
            System.out.println("PASS unsupported-layout");
            return;
        }
        if (scenario.equals("transient-bind")) {
            PackageManagerService pms = new PackageManagerService();
            android.os.ServiceManager.current = pms;
            Package target = pkg(new Bundle());
            pms.mPackages.put(TARGET, target);
            android.os.ServiceManager.failNextCheck = true;
            Object engine = NEW.newInstance(true);
            command(engine, "status", "error"); // Transient failure must NOT latch unsupported.
            command(engine, "status", "applied"); // Next attempt recovers cleanly.
            System.out.println("PASS transient-bind");
            return;
        }
        if (scenario.equals("bad-package-object")) {
            PackageManagerService pms = new PackageManagerService();
            android.os.ServiceManager.current = pms;
            pms.mPackages.put(TARGET, new Object());
            Object engine = NEW.newInstance(true);
            command(engine, "status", "unsupported");
            command(engine, "enable", "unsupported");
            System.out.println("PASS bad-package-object");
            return;
        }
        PackageManagerService pms = new PackageManagerService(); android.os.ServiceManager.current = pms;
        Bundle baseline = scenario.equals("null") ? null : new Bundle();
        if (scenario.equals("string")) baseline.putString(KEY, "1");
        if (scenario.equals("native")) baseline.putInt(KEY, 1);
        if (baseline != null) baseline.putString("other", "original");
        Package target = pkg(baseline); pms.mPackages.put(TARGET, target);
        Package other = new Package(); other.packageName = "com.example.other"; other.mAppMetaData = new Bundle();
        pms.mPackages.put(other.packageName, other); Bundle otherBundle = other.mAppMetaData;
        Object engine = NEW.newInstance(!scenario.equals("disabled"));
        if (scenario.equals("waiting")) {
            android.os.ServiceManager.current = null; command(engine, "status", "waiting");
            check(target.mAppMetaData == baseline, "waiting changed metadata");
            android.os.ServiceManager.current = pms;
        }
        if (scenario.equals("read-failure")) {
            pms.failRead = 2;
            command(engine, "status", "error");
            check(target.mAppMetaData != null && !target.mAppMetaData.containsKey(KEY), "failed readback left declaration behind");
            return;
        }
        if (scenario.equals("disabled")) {
            command(engine, "status", "disabled");
            check(target.mAppMetaData == baseline, "disabled helper changed metadata");
        } else {
            Object first = command(engine, "status", scenario.equals("native") ? "native" : "applied");
            check("int1".equals(field(first, "actual")), "normal getter did not confirm int1");
            check(target.mAppMetaData.get(KEY) instanceof Integer, "declaration must be an integer");
            if (scenario.equals("conflict")) {
                target.mAppMetaData = new Bundle(target.mAppMetaData);
                target.mAppMetaData.putInt(KEY, 0);
                Bundle external = target.mAppMetaData;
                command(engine, "status", "conflict"); command(engine, "enable", "conflict");
                command(engine, "disable", "conflict");
                check(target.mAppMetaData == external && ((Integer)external.get(KEY)).intValue() == 0,
                    "overwrote external ownership");
                return;
            }
            if (scenario.equals("update")) {
                long generation = ((Long)field(first, "generation")).longValue();
                Bundle replacement = new Bundle(); replacement.putString(KEY, "updated-baseline");
                target = pkg(replacement); pms.mPackages.put(TARGET, target);
                Object updated = command(engine, "status", "applied");
                check(((Long)field(updated, "generation")).longValue() > generation, "new package did not advance generation");
            }
            if (scenario.equals("other-key")) target.mAppMetaData.putString("later", "keep");
            command(engine, "disable", "disabled");
            if (scenario.equals("native")) check(((Integer)target.mAppMetaData.get(KEY)).intValue() == 1, "removed native declaration");
            else if (scenario.equals("string")) check("1".equals(target.mAppMetaData.get(KEY)), "lost original type/value");
            else if (scenario.equals("update")) check("updated-baseline".equals(target.mAppMetaData.get(KEY)), "restored previous package baseline");
            else if (scenario.equals("null")) check(target.mAppMetaData == null, "null Bundle was not restored");
            else check(!target.mAppMetaData.containsKey(KEY), "declaration was not removed");
            if (scenario.equals("other-key")) check("keep".equals(target.mAppMetaData.get("later")), "lost another key's later update");
        }
        check(other.mAppMetaData == otherBundle && !otherBundle.containsKey(KEY), "modified another package");
        System.out.println("PASS " + scenario);
    }
}'''


@unittest.skipUnless(JAVAC and JAVA and SDK, 'JAVA_HOME and ANDROID_SDK_ROOT required')
class CapabilityOverlayTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        parent = Path(tempfile.gettempdir()) / 'opencode'
        parent.mkdir(exist_ok=True)
        cls.temp = tempfile.TemporaryDirectory(prefix='vd-capability-', dir=parent)
        cls.addClassCleanup(cls.temp.cleanup)
        output = Path(cls.temp.name)
        cls.classes = output / 'classes'
        cls.classes.mkdir()
        android = SDK / 'platforms/android-35/android.jar'
        sources = []
        for name, text in {**STUBS, 'CapabilityHarness.java': HARNESS}.items():
            path = output / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text, encoding='utf-8')
            sources.append(path)
        production = ROOT / 'coldstart/java/org/vdpico/capability'
        sources += [production / name for name in ['CapabilityTarget.java', 'CapabilityProtocol.java', 'CapabilityServer.java', 'CapabilityClient.java']]
        result = subprocess.run([JAVAC, '-J-Dfile.encoding=UTF-8', '-encoding', 'UTF-8',
                                 '-source', '8', '-target', '8', '-Xlint:all,-options,-deprecation', '-Werror',
                                 '-classpath', str(android), '-d', str(cls.classes), *map(str, sources)],
                                capture_output=True, text=True, encoding='utf-8', timeout=60)
        if result.returncode:
            raise AssertionError(result.stdout + result.stderr)
        cls.classpath = str(cls.classes) + os.pathsep + str(android)

    def run_scenario(self, scenario):
        result = subprocess.run([JAVA, '-Dfile.encoding=UTF-8', '-cp', self.classpath, 'CapabilityHarness', scenario],
                                capture_output=True, text=True, encoding='utf-8', timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_enable_and_restore_only_the_target_package(self): self.run_scenario('normal')
    def test_restore_original_null_metadata(self): self.run_scenario('null')
    def test_restore_original_key_type_and_value(self): self.run_scenario('string')
    def test_keep_native_integer_declaration(self): self.run_scenario('native')
    def test_keep_later_changes_to_other_keys(self): self.run_scenario('other-key')
    def test_external_conflict_is_not_overwritten(self): self.run_scenario('conflict')
    def test_package_update_gets_its_own_baseline(self): self.run_scenario('update')
    def test_wait_for_package_service_before_modifying(self): self.run_scenario('waiting')
    def test_disabled_helper_does_not_modify_metadata(self): self.run_scenario('disabled')
    def test_failed_readback_compensates_the_declaration(self): self.run_scenario('read-failure')
    def test_supports_pico_android_10_builds_and_rejects_others(self): self.run_scenario('firmware')
    def test_client_handles_unsupported_phase(self): self.run_scenario('client-unsupported')
    def test_incompatible_pms_layout_latches_unsupported_and_stops_monitor(self): self.run_scenario('unsupported-layout')
    def test_transient_bind_error_retries_and_recovers(self): self.run_scenario('transient-bind')
    def test_incompatible_package_object_latches_unsupported(self): self.run_scenario('bad-package-object')


class CapabilityIntegrationTests(unittest.TestCase):
    def test_uses_server_callback_without_loading_vd_runtime_into_system_server(self):
        source = (ROOT / 'zygisk/jni/module.cpp').read_text()
        start = source.index('void preServerSpecialize(')
        server = source[start:source.index('void preAppSpecialize(', start)]
        self.assertIn('vd_capability_prepare(directory)', server)
        self.assertIn('vd_capability_start(env_)', server)
        self.assertNotIn('dlopen', server)
        native = (ROOT / 'zygisk/jni/vd_capability.cpp').read_text()
        self.assertIn('vdhs_config_read(stream, 2)', native)
        self.assertIn('requested = true;', native)

    def test_capability_declaration_stays_independent_of_optional_mixedvr(self):
        build = (ROOT / 'zygisk/build.ps1').read_text()
        self.assertIn("'coldstart'", build)
        self.assertIn("'capability'", build)
        service = (ROOT / 'zygisk/service.sh').read_text()
        self.assertIn('sh "$MODDIR/mixedvr.sh" disable', service)
        self.assertNotIn('mixedvr.sh" enable', service)
        self.assertNotIn('mixedvr.sh" start', service)
        self.assertIn('mixedvr.sh', (ROOT / 'zygisk/uninstall.sh').read_text())
        source = (ROOT / 'zygisk/coldstart.sh').read_text()
        self.assertNotIn('setprop', source)
        self.assertNotIn('sys_tracking_hand_enable', source)


if __name__ == '__main__':
    unittest.main()
