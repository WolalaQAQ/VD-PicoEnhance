using System;
using System.IO;
using System.Runtime.CompilerServices;

namespace VdHsMod
{
    /// <summary>
    /// Runtime configuration. Kept deliberately dumb so it can be changed on
    /// the device without rebuilding the module. Read only from the process
    /// environment: the app's trimmed BCL is missing System.IO methods (e.g.
    /// File.ReadAllLines, File.ReadAllBytes is unproven), so the NATIVE payload
    /// parses payload/backend.txt and exports it as VDHS_BACKEND.
    ///
    ///   env  VDHS_BACKEND  = auto|harmony|redirect|dataonly|none
    ///   env  VDHS_PAYLOAD_DIR = staged payload directory
    ///
    /// Backends:
    ///   auto      (default) redirect if a patched Xenko.OpenXR.dll is staged,
    ///             else harmony if compiled in and 0Harmony is present,
    ///             else dataonly.
    ///   redirect  preload a pre-patched Xenko.OpenXR.{patched.}dll (survives
    ///             the official APK's AOT images; see docs).
    ///   harmony   runtime IL patches via HarmonyLib (must build with
    ///             -p:VdHsHarmony=true and stage 0Harmony.dll).
    ///   dataonly  reflection-only data injection (enum name table + extension
    ///             array). Enables the PICO extension but cannot change
    ///             IsControllerActive's return value.
    ///   none      do nothing (Layer-1 injection smoke test).
    /// </summary>
    internal sealed class PayloadConfig
    {
        public string Backend = "auto";

        public static PayloadConfig Load()
        {
            var cfg = new PayloadConfig();
            try
            {
                string env = Environment.GetEnvironmentVariable("VDHS_BACKEND");
                if (!string.IsNullOrEmpty(env))
                    cfg.Backend = env.Trim().ToLowerInvariant();
            }
            catch (Exception ex)
            {
                ModLog.Warn("PayloadConfig.Load: " + ex.Message);
            }
            return cfg;
        }

        public static bool EnvBool(string name, bool fallback)
        {
            try
            {
                string v = Environment.GetEnvironmentVariable(name);
                if (string.IsNullOrEmpty(v)) return fallback;
                v = v.Trim().ToLowerInvariant();
                if (v == "0" || v == "false" || v == "no" || v == "off") return false;
                if (v == "1" || v == "true" || v == "yes" || v == "on") return true;
            }
            catch { }
            return fallback;
        }

        internal static string PayloadDir()
        {
            try
            {
                string loc = typeof(PayloadConfig).Assembly.Location;
                if (!string.IsNullOrEmpty(loc))
                {
                    string dir = Path.GetDirectoryName(loc);
                    if (!string.IsNullOrEmpty(dir)) return dir;
                }
            }
            catch { }
            try
            {
                string env = Environment.GetEnvironmentVariable("VDHS_PAYLOAD_DIR");
                if (!string.IsNullOrEmpty(env)) return env.Trim();
            }
            catch { }
            return null;
        }

        internal static bool ReadBoolOption(string fileName, string key, bool fallback)
        {
            try
            {
                string dir = PayloadDir();
                if (string.IsNullOrEmpty(dir)) return fallback;
                string path = Path.Combine(dir, fileName);
                if (!File.Exists(path)) return fallback;
                string text = ReadAllText(path);
                if (string.IsNullOrEmpty(text)) return fallback;
                if (text[0] == '\uFEFF') text = text.Substring(1);
                bool result = fallback;
                foreach (string raw in text.Split('\n'))
                {
                    string line = raw.Trim();
                    if (line.Length == 0 || line[0] == '#') continue;
                    int hash = line.IndexOf('#');
                    if (hash >= 0) line = line.Substring(0, hash).Trim();
                    int eq = line.IndexOf('=');
                    if (eq <= 0) continue;
                    string k = line.Substring(0, eq).Trim();
                    if (!string.Equals(k, key, StringComparison.Ordinal)) continue;
                    string v = line.Substring(eq + 1).Trim().ToLowerInvariant();
                    if (v == "0" || v == "false" || v == "no" || v == "off") result = false;
                    else if (v == "1" || v == "true" || v == "yes" || v == "on") result = true;
                }
                return result;
            }
            catch { return fallback; }
        }

        // Keep each trimmed-runtime read strategy in its own NoInlining method
        // so missing BCL methods do not fail JIT of fallback paths.
        internal static string ReadAllText(string path)
        {
            try { return ReadViaFile(path); }
            catch (Exception ex) { ModLog.Info("read text: File.ReadAllText unavailable (" + ex.Message + ")"); }
            try { return ReadViaStreamReader(path); }
            catch (Exception ex) { ModLog.Info("read text: StreamReader unavailable (" + ex.Message + ")"); }
            try { return ReadViaFileStream(path); }
            catch (Exception ex) { ModLog.Error("read text: FileStream unavailable (" + ex.Message + ")"); }
            return null;
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        private static string ReadViaFile(string path)
        {
            return File.ReadAllText(path);
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        private static string ReadViaStreamReader(string path)
        {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var reader = new StreamReader(fs)) return reader.ReadToEnd();
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        internal static string ReadViaFileStream(string path)
        {
            using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            {
                var buffer = new byte[fs.Length];
                int read = 0;
                while (read < buffer.Length)
                {
                    int n = fs.Read(buffer, read, buffer.Length - read);
                    if (n <= 0) break;
                    read += n;
                }
                int offset = (read >= 3 && buffer[0] == 0xEF && buffer[1] == 0xBB && buffer[2] == 0xBF) ? 3 : 0;
                return System.Text.Encoding.UTF8.GetString(buffer, offset, read - offset);
            }
        }
    }
}
