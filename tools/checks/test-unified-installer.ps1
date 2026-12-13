# Owned bundle, native ADB exe with disposable device-FS state, and elevation fixtures; never touches a real installation.
param([Parameter(Mandatory=$true)][string]$InstallerPath)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
function Assert([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Rejects([scriptblock]$Operation,[string]$Pattern) {
    $errorRecord=$null
    try { & $Operation } catch { $errorRecord=$_ }
    Assert ($null -ne $errorRecord -and $errorRecord.Exception.Message -match $Pattern) "Unexpected failure: $errorRecord"
}
$repoRoot = Split-Path -Parent (Split-Path -Parent (Resolve-Path -LiteralPath $InstallerPath).ProviderPath)
$realMesh = Join-Path $repoRoot 'assets/mesh/hand_mesh_fb.bin'
Assert (Test-Path -LiteralPath $realMesh -PathType Leaf) "Expected real hand mesh at $realMesh"

$work=Join-Path ([IO.Path]::GetTempPath()) ('opencode/vd-unified-'+[Guid]::NewGuid().ToString('N'))
$bundle=Join-Path $work 'bundle with spaces'
New-Item -ItemType Directory -Path (Join-Path $bundle 'pc') | Out-Null
$installer=Join-Path $bundle 'install-vd-picoenhance.ps1'
Copy-Item -LiteralPath $InstallerPath -Destination $installer
$rawInstaller=[IO.File]::ReadAllText($installer)
$installerNonAdmin=Join-Path $bundle 'install-nonadmin.ps1'
$installerAdmin=Join-Path $bundle 'install-admin.ps1'
$adminAssign='$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)'
Assert ($rawInstaller.Contains($adminAssign)) 'Expected elevation check line in installer.'
[IO.File]::WriteAllText($installerNonAdmin, $rawInstaller.Replace($adminAssign, '$isAdmin = $false'))
[IO.File]::WriteAllText($installerAdmin, $rawInstaller.Replace($adminAssign, '$isAdmin = $true'))

$saved=$env:VD_UNIFIED_FIXTURE
$savedLocal=$env:LOCALAPPDATA
$env:LOCALAPPDATA=Join-Path $work 'profile'
$env:VD_UNIFIED_FIXTURE=$work
$utf8=[Text.UTF8Encoding]::new($false)
$log=Join-Path $work 'calls.txt'
function Calls { if (Test-Path -LiteralPath $log) { return [IO.File]::ReadAllText($log) }; return '' }
function Clear-Calls { [IO.File]::WriteAllText($log,''); Clear-Flag 'rebooted' }
function Set-Flag([string]$Name,[string]$Value='1') { [IO.File]::WriteAllText((Join-Path $work $Name),$Value,$utf8) }
function Clear-Flag([string]$Name) { $p=Join-Path $work $Name; if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } }
function Reset-DevFs {
    $dfs = Join-Path $work 'devfs'
    if (Test-Path -LiteralPath $dfs) { Remove-Item -LiteralPath $dfs -Recurse -Force }
    New-Item -ItemType Directory -Path (Join-Path $dfs 'data/adb/modules') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dfs 'data/adb/modules_update') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $dfs 'data/data/VirtualDesktop.Android') -Force | Out-Null
    Clear-Flag 'rebooted'
}
Reset-DevFs

$fixture=@{Running=$false; CancelUac=$false; EmptyLog=$false}
function Get-Process { param([string]$Name,[string]$ErrorAction) if ($fixture.Running) { [pscustomobject]@{ProcessName='vrserver'} } }
function Start-Process {
    param([string]$FilePath,[string[]]$ArgumentList,[string]$Verb,[switch]$Wait,[switch]$PassThru)
    Assert ($Verb -eq 'RunAs' -and $Wait -and $PassThru) 'PC elevation did not wait for completion.'
    Assert ($FilePath -match 'powershell\.exe$') 'Unexpected elevated executable.'
    if ($fixture.CancelUac) {
        throw (New-Object InvalidOperationException('This command cannot be run due to the error: The operation was canceled by the user.'))
    }
    $index=[Array]::IndexOf($ArgumentList,'-Action')
    $operation=$ArgumentList[$index+1]
    $logIndex=[Array]::IndexOf($ArgumentList,'-LogPath')
    [IO.File]::AppendAllText($log,"pc $operation`n")
    $failed = Test-Path -LiteralPath (Join-Path $work 'fail-pc')
    if ($logIndex -ge 0) {
        $logTarget = $ArgumentList[$logIndex+1].Trim('"')
        if ($failed) {
            [IO.File]::WriteAllText($logTarget,"Elevated fixture detail`n",$utf8)
        } elseif ($fixture.EmptyLog) {
            [IO.File]::WriteAllText($logTarget,"",$utf8)
        } else {
            [IO.File]::WriteAllText($logTarget,"Elevated ok`n",$utf8)
        }
    }
    [pscustomobject]@{ExitCode= $(if ($failed) { 1 } else { 0 })}
}

# Build a real native Windows adb.exe fixture with disposable device filesystem semantics.
$csc = 'C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe'
Assert (Test-Path -LiteralPath $csc -PathType Leaf) "Expected .NET csc.exe at $csc"
$adbCs = Join-Path $work 'adb_fixture.cs'
$adb = Join-Path $work 'adb.exe'
$adbCode = @'
using System;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

class AdbFixture {
    static string Root;
    static string DevFs;
    static bool Has(string name) { return File.Exists(Path.Combine(Root, name)); }
    static string Read(string name, string fallback) {
        string p = Path.Combine(Root, name);
        return File.Exists(p) ? File.ReadAllText(p).Trim() : fallback;
    }
    static void Log(string line) { File.AppendAllText(Path.Combine(Root, "calls.txt"), line + "\n", new UTF8Encoding(false)); }
    static string DevPath(string unix) { return Path.Combine(DevFs, unix.TrimStart('/').Replace('/', Path.DirectorySeparatorChar)); }
    static string Sha256File(string path) {
        using (var sha = SHA256.Create())
        using (var fs = File.OpenRead(path)) {
            byte[] h = sha.ComputeHash(fs);
            return BitConverter.ToString(h).Replace("-", "").ToLowerInvariant();
        }
    }

    static int Main(string[] args) {
        Root = Environment.GetEnvironmentVariable("VD_UNIFIED_FIXTURE");
        DevFs = Path.Combine(Root, "devfs");
        Log("adb " + string.Join(" ", args));
        if (args.Length == 0) return 1;
        if (args[0] == "devices") {
            Console.WriteLine("List of devices attached");
            if (Has("unauthorized")) { Console.WriteLine("FIXTURE-HEADSET\tunauthorized"); return 0; }
            if (Has("offline")) { Console.WriteLine("FIXTURE-HEADSET\toffline"); return 0; }
            if (Has("wireless")) { Console.WriteLine("192.0.2.50:5555\tdevice"); return 0; }
            if (Has("mixed-phone")) {
                Console.WriteLine("FIXTURE-PICO\tunauthorized");
                Console.WriteLine("PHONE-123\tdevice");
                return 0;
            }
            Console.WriteLine("FIXTURE-HEADSET\tdevice");
            return 0;
        }
        int i = 0;
        if (args.Length >= 2 && args[0] == "-s") i = 2;
        if (i >= args.Length) return 1;
        string sub = args[i];
        if (Has("rebooted")) {
            Console.Error.WriteLine("adb: error: device disconnected after reboot");
            return 1;
        }
        if (sub == "push") {
            if (i + 2 >= args.Length) return 1;
            string src = args[i + 1], dst = args[i + 2];
            if (Has("fail-second-push") && dst.EndsWith("hand_mesh_fb.bin")) {
                Console.Error.WriteLine("adb: error: failed to copy mesh");
                return 1;
            }
            string localDst = DevPath(dst);
            Directory.CreateDirectory(Path.GetDirectoryName(localDst));
            File.Copy(src, localDst, true);
            return 0;
        }
        if (sub == "reboot") {
            if (Has("fail-reboot")) { Console.Error.WriteLine("adb: error: reboot failed"); return 1; }
            File.WriteAllText(Path.Combine(Root, "rebooted"), "1");
            return 0;
        }
        if (sub != "shell" || i + 1 >= args.Length) {
            Console.Error.WriteLine("FIXTURE_ERR: unknown adb subcommand: " + sub);
            return 99;
        }

        string cmd = args[i + 1];
        if (cmd.Contains("\"")) {
            Console.Error.WriteLine("FIXTURE_ERR: embedded double quote in adb shell arg");
            return 2;
        }
        if (cmd.StartsWith("mkdir -p ")) {
            string p = cmd.Substring(9).Trim();
            Directory.CreateDirectory(DevPath(p));
            File.AppendAllText(Path.Combine(Root, "stages.txt"), "+" + p + "\n");
            return 0;
        }
        if (cmd.StartsWith("rm -rf ")) {
            string p = cmd.Substring(7).Trim();
            if (Has("fail-cleanup")) { Console.Error.WriteLine("rm failed"); return 1; }
            string lp = DevPath(p);
            if (Directory.Exists(lp)) Directory.Delete(lp, true);
            File.AppendAllText(Path.Combine(Root, "stages.txt"), "-" + p + "\n");
            return 0;
        }
        if (cmd.Contains("getprop ro.product.manufacturer")) {
            if (Has("wrong-device") || Has("mixed-phone")) {
                Console.WriteLine("Google\n__SEP__\ngoogle\n__SEP__\nPixel 8 Pro\n__SEP__\nhusky\n__SEP__\narm64-v8a\n__SEP__\ngoogle/husky:14/test:user/release-keys");
            } else if (Has("redmi-phoenix")) {
                Console.WriteLine("Xiaomi\n__SEP__\nRedmi\n__SEP__\nRedmi K30\n__SEP__\nphoenix\n__SEP__\narm64-v8a\n__SEP__\nRedmi/phoenix/phoenix:11/test:user/release-keys");
            } else if (Has("pico4-ultra")) {
                Console.WriteLine("Pico\n__SEP__\nPICO\n__SEP__\nPICO 4 Ultra\n__SEP__\nPICOA9210\n__SEP__\narm64-v8a\n__SEP__\nPico/PICOA9210/PICOA9210:12/5.11.0/test:user/release-keys");
            } else if (Has("neo3-device")) {
                Console.WriteLine("Pico\n__SEP__\nPICO\n__SEP__\nPICO Neo 3\n__SEP__\nPICOA7H10\n__SEP__\narm64-v8a\n__SEP__\nPico/Neo3/PICOA7H10:10/5.11.0/test:user/release-keys");
            } else {
                Console.WriteLine("Pico\n__SEP__\nPICO\n__SEP__\nPICO 4 Pro\n__SEP__\nPICOA8110\n__SEP__\narm64-v8a\n__SEP__\nPico/Phoenix_G/PICOA8110:10/5.13.3/test:user/release-keys");
            }
            return 0;
        }
        if (!cmd.StartsWith("su -c '") || !cmd.EndsWith("'")) {
            Console.Error.WriteLine("FIXTURE_ERR: unexpected shell command: " + cmd);
            return 99;
        }
        string inner = cmd.Substring(7, cmd.Length - 8);
        if (inner.Contains("'") || inner.Contains("\"")) {
            Console.Error.WriteLine("FIXTURE_ERR: unescaped quote inside su -c: " + inner);
            return 2;
        }
        if (inner == "id") {
            if (Has("su-denied-exit")) { Console.Error.WriteLine("Permission denied"); return 1; }
            Console.WriteLine(Has("no-root") ? "uid=2000(shell)" : "uid=0(root)");
            return 0;
        }
        if (inner.Contains("echo MGR=ksud:")) {
            Console.WriteLine(Read("mgr.txt", "MGR=magisk:magisk"));
            return 0;
        }
        if (inner.Contains("OWNED_MOD=")) {
            string modProp = DevPath("/data/adb/modules/vdhs_zygisk/module.prop");
            string updProp = DevPath("/data/adb/modules_update/vdhs_zygisk/module.prop");
            bool owned = (File.Exists(modProp) && File.ReadAllText(modProp).Contains("id=vdhs_zygisk")) ||
                         (File.Exists(updProp) && File.ReadAllText(updProp).Contains("id=vdhs_zygisk"));
            Console.WriteLine("OWNED_MOD=" + (owned ? "1" : "0"));
            return 0;
        }
        var appCheckMatch = Regex.Match(inner, @"^if \[ -d (/data/data/[A-Za-z0-9._]+) \]");
        if (appCheckMatch.Success) {
            Console.WriteLine(Directory.Exists(DevPath(appCheckMatch.Groups[1].Value)) ? "present" : "missing");
            return 0;
        }
        if (inner.Contains("--install-module ") || inner.Contains(" module install ")) {
            if (Has("fail-module")) { Console.Error.WriteLine("! Install failed"); return 1; }
            if (!Has("stale-module-only")) {
                var m = Regex.Match(inner, @"(/data/local/tmp/[^\s]+\.zip)");
                if (!m.Success) return 2;
                string zipLocal = DevPath(m.Groups[1].Value);
                string updDir = DevPath("/data/adb/modules_update/vdhs_zygisk");
                string actDir = DevPath("/data/adb/modules/vdhs_zygisk");
                if (Directory.Exists(updDir)) Directory.Delete(updDir, true);
                Directory.CreateDirectory(updDir);
                ZipFile.ExtractToDirectory(zipLocal, updDir);
                // Real Magisk/KSU/APatch first-install placeholder: active dir with update + module.prop, NO payload/ or uninstall.sh.
                if (!Directory.Exists(Path.Combine(actDir, "payload"))) {
                    Directory.CreateDirectory(actDir);
                    File.WriteAllText(Path.Combine(actDir, "update"), "");
                    File.Copy(Path.Combine(updDir, "module.prop"), Path.Combine(actDir, "module.prop"), true);
                }
            }
            if (!Has("quiet-module")) Console.WriteLine("- Installed module");
            return 0;
        }
        if (inner.Contains("Module-payload-directory-not-found")) {
            string upd = DevPath("/data/adb/modules_update/vdhs_zygisk");
            string act = DevPath("/data/adb/modules/vdhs_zygisk");
            string target = Directory.Exists(Path.Combine(upd, "payload")) ? upd :
                            Directory.Exists(Path.Combine(act, "payload")) ? act : null;
            if (target == null) { Console.Error.WriteLine("Module-payload-directory-not-found"); return 1; }
            string prop = File.ReadAllText(Path.Combine(target, "module.prop"));
            var vm = Regex.Match(inner, @"\[ x\$mver = x([^\s\]]+) \]");
            var tm = Regex.Match(inner, @"\[ x\$tpkg = x([A-Za-z0-9._]+) \]");
            var zm = Regex.Match(inner, @"\[ x\$zygh = x([0-9a-f]{64}) \]");
            var xm = Regex.Match(inner, @"\[ x\$dexh = x([0-9a-f]{64}) \]");
            var lm = Regex.Match(inner, @"\[ x\$libh = x([0-9a-f]{64}) \]");
            var dm = Regex.Match(inner, @"\[ x\$dllh = x([0-9a-f]{64}) \]");
            var mm = Regex.Match(inner, @"echo ([12]) > \$target/payload/mode\.txt");
            if (!vm.Success || !tm.Success || !zm.Success || !xm.Success || !lm.Success || !dm.Success || !mm.Success) {
                Console.Error.WriteLine("FIXTURE_ERR: mode/hash verification missing expected checks");
                return 2;
            }
            if (!prop.Contains("id=vdhs_zygisk") || !prop.Contains("version=" + vm.Groups[1].Value)) {
                Console.Error.WriteLine("Module-version-mismatch"); return 1;
            }
            var propTarget = Regex.Match(prop, @"(?m)^targetPackage=([^\r\n]+)");
            string actualTarget = propTarget.Success ? propTarget.Groups[1].Value.Trim() : "VirtualDesktop.Android";
            if (actualTarget != tm.Groups[1].Value) {
                Console.Error.WriteLine("Module-target-mismatch"); return 1;
            }
            if (Sha256File(Path.Combine(target, "zygisk", "arm64-v8a.so")) != zm.Groups[1].Value) {
                Console.Error.WriteLine("Module-zygisk-hash-mismatch"); return 1;
            }
            if (Sha256File(Path.Combine(target, "capability", "classes.dex")) != xm.Groups[1].Value) {
                Console.Error.WriteLine("Module-dex-hash-mismatch"); return 1;
            }
            if (Sha256File(Path.Combine(target, "payload", "libvdhs.so")) != lm.Groups[1].Value) {
                Console.Error.WriteLine("Module-libvdhs-hash-mismatch"); return 1;
            }
            if (Sha256File(Path.Combine(target, "payload", "VdHsMod.dll")) != dm.Groups[1].Value) {
                Console.Error.WriteLine("Module-dll-hash-mismatch"); return 1;
            }
            File.WriteAllText(Path.Combine(target, "payload", "mode.txt"), mm.Groups[1].Value + "\n");
            Console.WriteLine("TARGET=" + (target == upd ? "/data/adb/modules_update/vdhs_zygisk" : "/data/adb/modules/vdhs_zygisk"));
            return 0;
        }
        if (inner.Contains("MESH_DEFERRED=1")) {
            var dmApp = Regex.Match(inner, @"d=(/data/data/[A-Za-z0-9._]+);");
            if (!dmApp.Success) { Console.Error.WriteLine("FIXTURE_ERR: mesh command missing app dir"); return 2; }
            string appDir = DevPath(dmApp.Groups[1].Value);
            bool replace = inner.Contains("[ 1 -eq 1 ]");
            if (!Directory.Exists(appDir)) {
                if (replace) { Console.Error.WriteLine("VirtualDesktop-not-installed"); return 1; }
                Console.WriteLine("MESH_DEFERRED=1");
                return 0;
            }
            if (!inner.Contains("hand_mesh_fb.bin.tmp.") || !inner.Contains("set -C") || !inner.Contains("mv -f") || !inner.Contains("[ ! -f $dest ]")) {
                Console.Error.WriteLine("FIXTURE_ERR: mesh publish missing regular-file check or unique exclusive temp/rename");
                return 2;
            }
            if (Has("fail-mesh-step")) { Console.Error.WriteLine("mesh copy failed"); return 1; }
            string vdhsDir = Path.Combine(appDir, "vdhs");
            string dest = Path.Combine(vdhsDir, "hand_mesh_fb.bin");
            if (Directory.Exists(dest)) {
                Console.Error.WriteLine("Unsafe-mesh-destination");
                return 1;
            }
            var sm = Regex.Match(inner, @"cat (/data/local/tmp/[^\s]+/hand_mesh_fb\.bin)");
            if (!sm.Success) return 2;
            Directory.CreateDirectory(vdhsDir);
            if (!File.Exists(dest) || replace) File.Copy(DevPath(sm.Groups[1].Value), dest, true);
            Console.WriteLine("-rw-r--r-- 1 u0_a100 u0_a100 " + new FileInfo(dest).Length + " hand_mesh_fb.bin");
            return 0;
        }
        if (inner.Contains("UNINSTALL_STATE=")) {
            if (Has("bad-uninstall-output")) { Console.WriteLine("garbled"); return 0; }
            string act = DevPath("/data/adb/modules/vdhs_zygisk");
            string upd = DevPath("/data/adb/modules_update/vdhs_zygisk");
            string state = "absent";
            bool isFirstInstallPlaceholder = Directory.Exists(act) && File.Exists(Path.Combine(act, "update")) &&
                                             !Directory.Exists(Path.Combine(act, "payload")) && !File.Exists(Path.Combine(act, "uninstall.sh"));
            if (Directory.Exists(upd) && (!Directory.Exists(act) || isFirstInstallPlaceholder)) {
                Directory.Delete(upd, true);
                if (isFirstInstallPlaceholder) Directory.Delete(act, true);
                state = "pending_cancelled";
            } else if (Directory.Exists(act)) {
                if (Has("fail-mgr-uninstall") && inner.Contains("module uninstall")) {
                    Console.Error.WriteLine("ksud uninstall failed");
                    return 1;
                }
                File.WriteAllText(Path.Combine(act, "remove"), "");
                if (Directory.Exists(upd)) Directory.Delete(upd, true);
                state = "active_removed";
            }
            Console.WriteLine("UNINSTALL_STATE=" + state);
            return 0;
        }
        Console.Error.WriteLine("FIXTURE_ERR: unhandled command: " + inner);
        return 99;
    }
}
'@
[IO.File]::WriteAllText($adbCs, $adbCode, $utf8)
$cscOut = & $csc /nologo /optimize+ /r:System.IO.Compression.dll /r:System.IO.Compression.FileSystem.dll /out:$adb $adbCs 2>&1
Assert ($LASTEXITCODE -eq 0) "Failed to compile native adb fixture: $cscOut"

$pcSource=@'
param([string]$Action,[string]$DriverPath,[string]$PackagePath)
[IO.File]::AppendAllText((Join-Path $env:VD_UNIFIED_FIXTURE 'calls.txt'),"pc $Action $DriverPath`n")
if ($Action -eq 'Status') {
    $unsupported = Test-Path (Join-Path $env:VD_UNIFIED_FIXTURE 'unsupported')
    $owned = Test-Path (Join-Path $env:VD_UNIFIED_FIXTURE 'owned-patch')
    $noReceipt = Test-Path (Join-Path $env:VD_UNIFIED_FIXTURE 'no-receipt')
    $badReceipt = Test-Path (Join-Path $env:VD_UNIFIED_FIXTURE 'bad-receipt')
    $badBackup = Test-Path (Join-Path $env:VD_UNIFIED_FIXTURE 'bad-backup')
    [pscustomobject]@{
        driver=$DriverPath
        official=(-not $unsupported -and -not $owned -and -not $badReceipt)
        owned_patch=$owned
        receipt_present=(-not $noReceipt)
        receipt_invalid=$badReceipt
        backup_present=(-not $badBackup)
        backup_valid=(-not $badBackup)
    }
    return
}
if (Test-Path (Join-Path $env:VD_UNIFIED_FIXTURE 'fail-pc')) { throw 'PC fixture install failed' }
'@
[IO.File]::WriteAllText((Join-Path $bundle 'pc/install.ps1'),$pcSource,$utf8)

function New-FullModuleFiles {
    return @{
        'customize.sh'='# customize'
        'post-fs-data.sh'='# post-fs'
        'service.sh'='# service'
        'coldstart.sh'='# coldstart'
        'uninstall.sh'='# uninstall'
        'mixedvr.sh'='# mixedvr'
        'capability/classes.dex'='fixture-dex-v1.3.0'
        'capability/control.jar'='fixture-jar-v1.3.0'
        'bin/vdhs-mixedvrd'='fixture-mixedvrd-v1.3.0'
        'bin/tracking-control.jar'='fixture-tracking-jar-v1.3.0'
        'zygisk/arm64-v8a.so'='fixture-zygisk-v1.3.0'
        'payload/libvdhs.so'='fixture-elf-v1.3.0'
        'payload/libvdhs_shell.so'='fixture-shell-v1.3.0'
        'payload/VdHsMod.dll'='fixture-dll-v1.3.0'
        'payload/backend.txt'='auto'
        'payload/mode.txt'='2'
        'payload/ui_zh.txt'="Input`tInput-zh`n"
        'payload/hand_mesh_fb.bin'='fixture-mesh-v1.3.0'
    }
}

function New-ModuleZip([string]$Path, [string]$PropText, [hashtable]$Files) {
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    $za = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Create)
    try {
        if ($null -ne $PropText) {
            $e = $za.CreateEntry('module.prop')
            $w = New-Object IO.StreamWriter($e.Open(), $utf8)
            try { $w.Write($PropText) } finally { $w.Dispose() }
        }
        foreach ($kv in $Files.GetEnumerator()) {
            $e = $za.CreateEntry($kv.Key)
            $w = New-Object IO.StreamWriter($e.Open(), $utf8)
            try { $w.Write($kv.Value) } finally { $w.Dispose() }
        }
    } finally { $za.Dispose() }
}

$zipPath = Join-Path $bundle 'vdhs_zygisk.zip'
New-ModuleZip -Path $zipPath -PropText "id=vdhs_zygisk`nversion=1.3.0`n" -Files (New-FullModuleFiles)
Copy-Item -LiteralPath $realMesh -Destination (Join-Path $bundle 'hand_mesh_fb.bin')
foreach ($name in @('pc/NativePatch.cs','pc/vd-picoenhance.pe','pc/capsule.json','driver.dll')) {
    [IO.File]::WriteAllText((Join-Path $bundle $name),'owned fixture')
}
$driver=Join-Path $bundle 'driver.dll'

function New-InvalidHandsMesh([string]$Path) {
    $buf = New-Object byte[] 160
    $buf[0]=0x56; $buf[1]=0x44; $buf[2]=0x48; $buf[3]=0x4D
    [BitConverter]::GetBytes([uint32]1).CopyTo($buf, 4)
    [BitConverter]::GetBytes([uint32]2).CopyTo($buf, 8)
    [BitConverter]::GetBytes([uint32]160).CopyTo($buf, 12)
    [BitConverter]::GetBytes([uint32]64).CopyTo($buf, 20)
    [int64]$crc = 0xFFFFFFFFL
    for ($i = 32; $i -lt $buf.Length; $i++) {
        $crc = $crc -bxor $buf[$i]
        for ($b = 0; $b -lt 8; $b++) {
            if (($crc -band 1) -ne 0) { $crc = ($crc -shr 1) -bxor 0xEDB88320L } else { $crc = $crc -shr 1 }
        }
    }
    [BitConverter]::GetBytes([uint32]($crc -bxor 0xFFFFFFFFL)).CopyTo($buf, 16)
    [IO.File]::WriteAllBytes($Path, $buf)
}

try {
    $actions = (Get-Command $installer).Parameters['Action'].Attributes |
        Where-Object { $_ -is [Management.Automation.ValidateSetAttribute] }
    Assert (($actions.ValidValues -join ',') -ceq 'Install,Status,Uninstall') 'Unexpected installer actions.'

    # 1. Strict module ZIP validation BEFORE PC writes (non-ZIP, wrong case ID, missing injector, empty DEX).
    $badZip = Join-Path $work 'not-a-zip.zip'
    [IO.File]::WriteAllText($badZip, 'plain text')
    Clear-Calls
    Rejects { & $installer -Adb $adb -DriverPath $driver -ZipPath $badZip } 'not a readable ZIP'
    Assert ((Calls) -notmatch 'pc Install|adb ') 'Unreadable ZIP touched PC or ADB.'

    $upperZip = Join-Path $work 'upper-id.zip'
    New-ModuleZip -Path $upperZip -PropText "id=VDHS_ZYGISK`nversion=1.3.0`n" -Files (New-FullModuleFiles)
    Clear-Calls
    Rejects { & $installer -Adb $adb -DriverPath $driver -ZipPath $upperZip } "expected exact 'vdhs_zygisk'"

    $noInjectorFiles = New-FullModuleFiles; $noInjectorFiles.Remove('zygisk/arm64-v8a.so')
    $noInjectorZip = Join-Path $work 'no-injector.zip'
    New-ModuleZip -Path $noInjectorZip -PropText "id=vdhs_zygisk`nversion=1.3.0`n" -Files $noInjectorFiles
    Clear-Calls
    Rejects { & $installer -Adb $adb -DriverPath $driver -ZipPath $noInjectorZip } "missing required entry 'zygisk/arm64-v8a.so'"

    $emptyDexFiles = New-FullModuleFiles; $emptyDexFiles['capability/classes.dex'] = ''
    $emptyDexZip = Join-Path $work 'empty-dex.zip'
    New-ModuleZip -Path $emptyDexZip -PropText "id=vdhs_zygisk`nversion=1.3.0`n" -Files $emptyDexFiles
    Clear-Calls
    Rejects { & $installer -Adb $adb -DriverPath $driver -ZipPath $emptyDexZip } "empty required entry 'capability/classes.dex'"

    $noRecoveryFiles = New-FullModuleFiles; $noRecoveryFiles.Remove('bin/vdhs-mixedvrd')
    $noRecoveryZip = Join-Path $work 'no-recovery.zip'
    New-ModuleZip -Path $noRecoveryZip -PropText "id=vdhs_zygisk`nversion=1.3.0`n" -Files $noRecoveryFiles
    Clear-Calls
    Rejects { & $installer -Adb $adb -DriverPath $driver -ZipPath $noRecoveryZip } "missing required entry 'bin/vdhs-mixedvrd'"
    Assert ((Calls) -notmatch 'pc Install|adb ') 'Invalid module ZIPs touched PC or ADB.'
    Write-Host 'PASS: strict module ZIP validation fails closed before PC/ADB changes.'

    # 2. First install (active placeholder + pending payload): cleanup MUST finish BEFORE reboot (post-reboot commands fail!).
    Clear-Calls
    & $installer -Adb $adb -DriverPath $driver
    $calls=Calls
    Assert ($calls.Contains('pc Install') -and $calls.IndexOf('pc Install') -lt $calls.IndexOf('magisk --install-module')) 'PC install did not precede module changes.'
    Assert ($calls.IndexOf('rm -rf /data/local/tmp/vdhs-install-') -lt $calls.IndexOf('adb -s FIXTURE-HEADSET reboot')) 'Temp upload cleanup raced reboot.'
    Assert ([regex]::Matches($calls,'adb -s FIXTURE-HEADSET reboot').Count -eq 1) 'Expected one final reboot.'
    $stages = [IO.File]::ReadAllText((Join-Path $work 'stages.txt')).Trim().Split("`n")
    Assert ($stages.Count -eq 2 -and $stages[0].StartsWith('+') -and $stages[1] -eq ('-' + $stages[0].Substring(1))) 'Per-run stage dir was not cleaned up before reboot.'
    Assert ((Get-Content -LiteralPath (Join-Path $work 'devfs/data/adb/modules_update/vdhs_zygisk/payload/mode.txt') -Raw).Trim() -eq '2') 'Mode was not written to pending payload.'

    # Immediately uninstalling a first-install (Magisk placeholder + pending update) must NOT reboot!
    Clear-Calls
    Set-Flag 'no-receipt'
    & $installer -Action Uninstall -Adb $adb -DriverPath $driver
    Assert ((Calls) -notmatch 'reboot' -and -not (Test-Path (Join-Path $work 'devfs/data/adb/modules_update/vdhs_zygisk')) -and -not (Test-Path (Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk'))) 'Pending-only placeholder uninstall rebooted or left placeholder behind.'
    Clear-Flag 'no-receipt'
    Write-Host 'PASS: first-install placeholder, pre-reboot cleanup, full hash verification, and no-reboot pending uninstall.'

    # 3. Stale active injector/DEX/payload hash mismatch fails verification!
    Reset-DevFs
    foreach ($sub in @('zygisk','capability','payload')) { New-Item -ItemType Directory -Path (Join-Path $work "devfs/data/adb/modules/vdhs_zygisk/$sub") -Force | Out-Null }
    [IO.File]::WriteAllText((Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/module.prop'), "id=vdhs_zygisk`nversion=1.3.0`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/zygisk/arm64-v8a.so'), 'old-stale-injector', $utf8)
    [IO.File]::WriteAllText((Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/capability/classes.dex'), 'fixture-dex-v1.3.0', $utf8)
    [IO.File]::WriteAllText((Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/payload/libvdhs.so'), 'fixture-elf-v1.3.0', $utf8)
    [IO.File]::WriteAllText((Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/payload/VdHsMod.dll'), 'fixture-dll-v1.3.0', $utf8)
    Set-Flag 'stale-module-only'
    Rejects { & $installer -Adb $adb -HeadsetOnly -NoReboot } 'Module-zygisk-hash-mismatch'
    Clear-Flag 'stale-module-only'

    # 4. Non-regular mesh destination (directory at hand_mesh_fb.bin) fails instead of succeeding silently!
    Reset-DevFs
    New-Item -ItemType Directory -Path (Join-Path $work 'devfs/data/data/VirtualDesktop.Android/vdhs/hand_mesh_fb.bin') -Force | Out-Null
    Clear-Calls
    Rejects { & $installer -Adb $adb -HeadsetOnly -NoReboot } 'Unsafe-mesh-destination'

    # 5. KernelSU, APatch, wireless ADB, missing VD, ambiguous managers, fail-mesh-step, fail-reboot, fail-cleanup.
    Reset-DevFs
    Remove-Item -LiteralPath (Join-Path $work 'devfs/data/data/VirtualDesktop.Android') -Recurse -Force
    Clear-Calls
    Set-Flag 'mgr.txt' 'MGR=ksud:/data/adb/ksud'
    Set-Flag 'quiet-module'
    Set-Flag 'wireless'
    & $installer -Adb $adb -HeadsetOnly -NoReboot
    Assert ((Calls) -match 'adb -s 192\.0\.2\.50:5555 shell' -and (Calls) -match '/data/adb/ksud module install' -and (Calls) -notmatch 'pc ') 'KernelSU/wireless/missing-VD install failed.'
    Clear-Flag 'mgr.txt'; Clear-Flag 'quiet-module'; Clear-Flag 'wireless'

    Reset-DevFs
    Clear-Calls
    Set-Flag 'mgr.txt' 'MGR=apd:/data/adb/ap/bin/apd'
    & $installer -Adb $adb -HeadsetOnly -NoReboot
    Assert ((Calls) -match '/data/adb/ap/bin/apd module install') 'APatch module install failed.'
    Clear-Flag 'mgr.txt'

    Clear-Calls
    Set-Flag 'mgr.txt' "MGR=ksud:/data/adb/ksud`nMGR=magisk:magisk"
    Rejects { & $installer -Adb $adb -DriverPath $driver } 'Multiple root manager installations'
    Assert ((Calls) -notmatch 'pc Install') 'Ambiguous root managers patched PC.'
    Clear-Flag 'mgr.txt'

    Reset-DevFs; Clear-Calls; Set-Flag 'fail-mesh-step'
    Rejects { & $installer -Adb $adb -HeadsetOnly -NoReboot } 'adb failed'
    Clear-Flag 'fail-mesh-step'

    Reset-DevFs; Clear-Calls; Set-Flag 'fail-reboot'
    Rejects { & $installer -Adb $adb -HeadsetOnly } 'adb failed'
    Clear-Flag 'fail-reboot'

    Reset-DevFs; Clear-Calls; Set-Flag 'fail-cleanup'
    & $installer -Adb $adb -HeadsetOnly -NoReboot # Cleanup warning is non-fatal.
    Clear-Flag 'fail-cleanup'

    Clear-Calls
    Remove-Item -LiteralPath (Join-Path $work 'stages.txt') -Force
    Set-Flag 'fail-second-push'
    Rejects { & $installer -Adb $adb -HeadsetOnly -NoReboot } 'adb failed'
    $stages = [IO.File]::ReadAllText((Join-Path $work 'stages.txt')).Trim().Split("`n")
    Assert ($stages.Count -eq 2 -and $stages[1] -eq ('-' + $stages[0].Substring(1))) 'Failed second push leaked remote stage dir.'
    Clear-Flag 'fail-second-push'
    Write-Host 'PASS: stale-injector hash, dir-mesh rejection, KSU/APatch/wireless, failure paths, and cleanup.'

    # 6. Wrong-device guards: Pixel, Redmi phoenix phone, PICO 4 Ultra, Neo 3, mixed-phone, and su-denied.
    foreach ($flag in @('wrong-device','redmi-phoenix','pico4-ultra','neo3-device')) {
        Clear-Calls
        Set-Flag $flag
        Rejects { & $installer -Adb $adb -DriverPath $driver } 'not a supported arm64 PICO 4'
        Assert ((Calls) -notmatch 'pc Install|push |reboot') "Non-target device ($flag) modified PC or headset."
        Clear-Flag $flag
    }

    Clear-Calls
    Set-Flag 'mixed-phone'
    Rejects { & $installer -Action Uninstall -Adb $adb -DriverPath $driver } 'refusing automatic uninstall'
    Assert ((Calls) -notmatch 'pc Uninstall|reboot') 'Online phone hijacked Uninstall while PICO was unauthorized.'
    Clear-Flag 'mixed-phone'

    Clear-Calls
    Set-Flag 'su-denied-exit'
    Rejects { & $installer -Adb $adb -DriverPath $driver } 'adb failed'
    Assert ((Calls) -notmatch 'pc Install') 'Denied su still patched PC.'
    Clear-Flag 'su-denied-exit'
    Write-Host 'PASS: Pixel, Redmi phoenix, PICO 4 Ultra, Neo 3, mixed-phone, and su-denied guards.'

    # 7. Mesh validation rejects zeroed-hands blob before PC or ADB changes.
    $badHandsMesh = Join-Path $work 'zeroed_hands.bin'
    New-InvalidHandsMesh $badHandsMesh
    Clear-Calls
    Rejects { & $installer -Adb $adb -DriverPath $driver -MeshPath $badHandsMesh -NoReboot } 'invalid hand record'
    Assert ((Calls) -notmatch 'pc Install|adb ') 'Zeroed-hands mesh touched PC or ADB.'

    # 8. Driver discovery + both elevation branches.
    $customDriverDir = Join-Path $work 'custom-vd/OpenVRDriver'
    New-Item -ItemType Directory -Path (Join-Path $customDriverDir 'bin/win64') -Force | Out-Null
    $customDriver = [IO.Path]::GetFullPath((Join-Path $customDriverDir 'bin/win64/driver_VirtualDesktop.dll'))
    [IO.File]::WriteAllText($customDriver,'custom fixture')
    $vrpathDir = Join-Path $env:LOCALAPPDATA 'openvr'
    New-Item -ItemType Directory -Path $vrpathDir -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $vrpathDir 'openvrpaths.vrpath'),(@{ external_drivers=@('Q:\missing-drive\OpenVRDriver', $customDriverDir) } | ConvertTo-Json),$utf8)
    Clear-Calls
    $null = & $installer -Action Status
    Assert ((Calls).Trim() -ceq "pc Status $customDriver") "Status selected wrong driver path: $(Calls)"

    $secondDriverDir = Join-Path $work 'second-vd/OpenVRDriver'
    New-Item -ItemType Directory -Path (Join-Path $secondDriverDir 'bin/win64') -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $secondDriverDir 'bin/win64/driver_VirtualDesktop.dll'),'second fixture')
    [IO.File]::WriteAllText((Join-Path $vrpathDir 'openvrpaths.vrpath'),(@{ external_drivers=@($customDriverDir, $secondDriverDir) } | ConvertTo-Json),$utf8)
    $errStatus = $null; try { & $installer -Action Status } catch { $errStatus = $_.Exception.Message }
    Assert ($errStatus -match 'Multiple Virtual Desktop Streamer drivers' -and $errStatus -notmatch '-HeadsetOnly') "Status ambiguity error should not suggest -HeadsetOnly: $errStatus"
    Clear-Calls
    & $installer -Adb $adb -HeadsetOnly -NoReboot
    Assert ((Calls) -notmatch 'pc ') '-HeadsetOnly ran driver discovery.'
    Remove-Item -LiteralPath (Join-Path $vrpathDir 'openvrpaths.vrpath') -Force

    Reset-DevFs; Clear-Calls; $fixture.EmptyLog=$true
    & $installerNonAdmin -Adb $adb -DriverPath $driver -NoReboot
    Assert ((Calls) -match 'pc Install' -and (Calls) -match 'magisk --install-module') 'Empty UAC log masked a successful PC install.'
    $fixture.EmptyLog=$false

    Clear-Calls; $fixture.CancelUac=$true
    Rejects { & $installerNonAdmin -Adb $adb -DriverPath $driver -NoReboot } 'Administrator approval was canceled'
    $fixture.CancelUac=$false

    Clear-Calls; Set-Flag 'fail-pc'
    Rejects { & $installerNonAdmin -Adb $adb -DriverPath $driver -NoReboot } 'PC Install failed.*Elevated fixture detail'
    Clear-Calls
    Rejects { & $installerAdmin -Adb $adb -DriverPath $driver -NoReboot } 'PC fixture install failed'
    Clear-Flag 'fail-pc'
    Write-Host 'PASS: zeroed-hands mesh guard, driver discovery, and both elevation branches.'

    # 9. Damaged active install (has uninstall.sh, missing payload/) must NOT be deleted as a placeholder!
    Reset-DevFs
    $damagedAct = Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk'
    New-Item -ItemType Directory -Path $damagedAct -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $damagedAct 'uninstall.sh'), '# keep recovery', $utf8)
    Clear-Calls
    & $installer -Action Uninstall -Adb $adb -HeadsetOnly
    Assert ((Test-Path (Join-Path $damagedAct 'uninstall.sh')) -and (Test-Path (Join-Path $damagedAct 'remove')) -and ((Calls) -match 'adb -s FIXTURE-HEADSET reboot')) 'Damaged active install with uninstall.sh was deleted instead of marked for removal.'

    # 10. Active payload uninstall with bad PC backup, missing NativePatch.cs, failed KSU uninstall, garbled output, and owned PC restore.
    Reset-DevFs
    $actPayload = Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/payload'
    New-Item -ItemType Directory -Path $actPayload -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/module.prop'), "id=vdhs_zygisk`nversion=1.3.0`n", $utf8)

    Clear-Calls; Set-Flag 'owned-patch'; Set-Flag 'bad-backup'
    & $installer -Action Uninstall -Adb $adb -DriverPath $driver -NoReboot
    Assert ((Calls) -notmatch 'pc Uninstall' -and (Test-Path (Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/remove'))) 'Bad PC backup blocked headset uninstall.'
    Clear-Flag 'bad-backup'; Clear-Flag 'owned-patch'

    $savedNative = Join-Path $bundle 'pc/NativePatch.cs'
    Move-Item -LiteralPath $savedNative -Destination ($savedNative + '.bak')
    try {
        Clear-Calls
        & $installer -Action Uninstall -Adb $adb -DriverPath $driver -NoReboot
        Assert ((Calls) -notmatch 'pc Uninstall' -and (Test-Path (Join-Path $work 'devfs/data/adb/modules/vdhs_zygisk/remove'))) 'Missing NativePatch.cs blocked headset uninstall.'
    } finally {
        Move-Item -LiteralPath ($savedNative + '.bak') -Destination $savedNative
    }

    Clear-Calls; Set-Flag 'mgr.txt' 'MGR=ksud:/data/adb/ksud'; Set-Flag 'fail-mgr-uninstall'
    Rejects { & $installer -Action Uninstall -Adb $adb -HeadsetOnly } 'adb failed'
    Assert ((Calls) -notmatch 'reboot') 'Failed ksud uninstall still rebooted.'
    Clear-Flag 'mgr.txt'; Clear-Flag 'fail-mgr-uninstall'

    Clear-Calls; Set-Flag 'bad-uninstall-output'
    Rejects { & $installer -Action Uninstall -Adb $adb -HeadsetOnly } 'Unexpected headset uninstall output'
    Assert ((Calls) -notmatch 'reboot') 'Unrecognized uninstall output still rebooted.'
    Clear-Flag 'bad-uninstall-output'

    $legacy = New-Item -ItemType Directory -Path (Join-Path $env:LOCALAPPDATA 'PicoMixedVR') -Force
    $receipt = Join-Path $legacy.FullName 'installation.json'
    [IO.File]::WriteAllText($receipt,'incomplete legacy receipt')
    Clear-Calls; Set-Flag 'owned-patch'
    $result = & $installer -Action Uninstall -Adb $adb -DriverPath $driver 6>&1
    Clear-Flag 'owned-patch'
    $calls=Calls
    Assert ($calls -match 'pc Uninstall' -and $calls.IndexOf('pc Uninstall') -lt $calls.IndexOf('UNINSTALL_STATE=')) 'PC restore did not precede headset removal.'
    Assert ($calls -match 'adb -s FIXTURE-HEADSET reboot') 'Active headset removal did not reboot.'
    Assert ("$result" -match 'PicoIndexBridge' -and [IO.File]::ReadAllText($receipt) -ceq 'incomplete legacy receipt') 'Uninstall failed to report or preserve the legacy installation.'

    # 11. Execute the ACTUAL extracted production shell bodies via POSIX sh (when available on Windows/CI)
    #     against real stub manager executables and disposable directory layouts.
    $shExe = $null
    foreach ($cand in @('C:\Program Files\Git\usr\bin\sh.exe', 'C:\Program Files\Git\bin\sh.exe')) {
        if (Test-Path -LiteralPath $cand -PathType Leaf) { $shExe = $cand; break }
    }
    if (-not $shExe) {
        $shCmd = Get-Command sh.exe -ErrorAction SilentlyContinue
        if ($shCmd) { $shExe = $shCmd.Source }
    }
    if ($shExe) {
        $shWork = Join-Path $work 'sh-exec'
        $shBin = Join-Path $shWork 'bin'
        $shAdb = Join-Path $shWork 'data/adb'
        New-Item -ItemType Directory -Path $shBin, $shAdb -Force | Out-Null
        $shWorkUnix = '/' + $shWork.Replace('\', '/').Replace(':', '').TrimStart('/')
        if ($shWork -match '^([A-Za-z]):(.*)$') { $shWorkUnix = '/' + $Matches[1].ToLowerInvariant() + $Matches[2].Replace('\', '/') }
        $shBinUnix = "$shWorkUnix/bin"

        # Extract the exact $detectMgrCmd body from the production installer source.
        $detectExpr = [regex]::Match($rawInstaller, '(?ms)(\$detectMgrCmd\s*=\s*''found=0; ksu_inactive=0; ''.*?''if \[ \$found -eq 0 \]; then echo MGR=none:; fi'')').Groups[1].Value
        Assert ([bool]$detectExpr) 'Could not extract production $detectMgrCmd.'
        Invoke-Expression $detectExpr
        $detectRun = $detectMgrCmd.Replace('/data/adb', "$shWorkUnix/data/adb").Replace('/sbin/magisk', "$shWorkUnix/none/magisk").Replace('/system/bin/magisk', "$shWorkUnix/none/magisk").Replace('/debug_ramdisk/magisk', "$shWorkUnix/none/magisk")

        # Case A: inactive ksud (exits 0 with "Kernel Version: 0") + working magisk -> MUST pick ONLY magisk!
        [IO.File]::WriteAllText((Join-Path $shBin 'ksud'), "#!/bin/sh`nif [ `"`$1`" = debug ]; then echo `"Kernel Version: 0`"; exit 0; fi`necho `"ksud 1.0`"`n", $utf8)
        [IO.File]::WriteAllText((Join-Path $shBin 'magisk'), "#!/bin/sh`necho `"27000:MAGISK`"`n", $utf8)
        $outA = (& $shExe -c "PATH=`"$shBinUnix`":/usr/bin:/bin; $detectRun") -join "`n"
        Assert ($outA.Trim() -ceq 'MGR=magisk:magisk') "Inactive ksud (Kernel Version: 0) polluted Magisk detection: $outA"

        # Case B: inactive ksud ALONE (Kernel Version: 0, no Magisk) -> MUST return MGR=none:!
        Remove-Item -LiteralPath (Join-Path $shBin 'magisk') -Force
        $outZero = (& $shExe -c "PATH=`"$shBinUnix`":/usr/bin:/bin; $detectRun") -join "`n"
        Assert ($outZero.Trim() -ceq 'MGR=none:') "Inactive ksud alone was selected via -V fallback: $outZero"

        # Case C: active ksud (Kernel Version: 11928) alone -> MUST pick ksud!
        [IO.File]::WriteAllText((Join-Path $shBin 'ksud'), "#!/bin/sh`nif [ `"`$1`" = debug ]; then echo `"Kernel Version: 11928`"; exit 0; fi`necho `"ksud 1.0`"`n", $utf8)
        $outB = (& $shExe -c "PATH=`"$shBinUnix`":/usr/bin:/bin; $detectRun") -join "`n"
        Assert ($outB.Trim() -ceq 'MGR=ksud:ksud') "Active ksud detection failed: $outB"

        # Extract the exact $removeCmd body and execute on both placeholder and damaged-active layouts.
        $removeExpr = [regex]::Match($rawInstaller, '(?ms)(\$removeCmd\s*=\s*"set -e; state=absent; .*?''echo UNINSTALL_STATE=\$state'')').Groups[1].Value
        Assert ([bool]$removeExpr) 'Could not extract production $removeCmd.'
        $ModuleId = 'vdhs_zygisk'; $mgrUninstall = ''
        Invoke-Expression $removeExpr
        $removeRun = $removeCmd.Replace('/data/adb', "$shWorkUnix/data/adb")

        # Placeholder layout (active dir has update + module.prop only, plus modules_update).
        $pAct = Join-Path $shAdb 'modules/vdhs_zygisk'; $pUpd = Join-Path $shAdb 'modules_update/vdhs_zygisk'
        New-Item -ItemType Directory -Path $pAct, $pUpd -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $pAct 'update'), '', $utf8)
        [IO.File]::WriteAllText((Join-Path $pAct 'module.prop'), "id=vdhs_zygisk`n", $utf8)
        $outP = (& $shExe -c "PATH=/usr/bin:/bin; $removeRun") -join "`n"
        Assert ($outP.Trim() -ceq 'UNINSTALL_STATE=pending_cancelled' -and -not (Test-Path $pAct) -and -not (Test-Path $pUpd)) "Real sh placeholder uninstall failed: $outP"

        # Damaged active layout (has uninstall.sh, no payload/).
        New-Item -ItemType Directory -Path $pAct -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $pAct 'uninstall.sh'), "# keep`n", $utf8)
        $outD = (& $shExe -c "PATH=/usr/bin:/bin; $removeRun") -join "`n"
        Assert ($outD.Trim() -ceq 'UNINSTALL_STATE=active_removed' -and (Test-Path (Join-Path $pAct 'uninstall.sh')) -and (Test-Path (Join-Path $pAct 'remove'))) "Real sh damaged-active uninstall failed: $outD"
        Write-Host 'PASS: extracted production shell bodies executed cleanly via POSIX sh.'
    }

    # 12. Custom targetPackage metadata, invalid targetPackage rejection, and missing-pc -HeadsetOnly hint.
    Reset-DevFs; Clear-Calls
    $customPkg = 'com.example.virtualdesktop.custom'
    New-Item -ItemType Directory -Path (Join-Path $work "devfs/data/data/$customPkg") -Force | Out-Null
    $customZip = Join-Path $work 'custom-target.zip'
    New-ModuleZip -Path $customZip -PropText "id=vdhs_zygisk`nversion=1.3.0`ntargetPackage=$customPkg`n" -Files (New-FullModuleFiles)
    $customOut = & $installer -Adb $adb -ZipPath $customZip -HeadsetOnly -NoReboot 6>&1
    Assert ("$customOut" -match "Custom target package: $customPkg") "Installer did not print custom-target notice: $customOut"
    Assert (Test-Path -LiteralPath (Join-Path $work "devfs/data/data/$customPkg/vdhs/hand_mesh_fb.bin")) 'Mesh was not written to the custom target package directory.'
    Assert (-not (Test-Path -LiteralPath (Join-Path $work 'devfs/data/data/VirtualDesktop.Android/vdhs/hand_mesh_fb.bin'))) 'Custom target install unexpectedly wrote into VirtualDesktop.Android.'

    foreach ($badProp in @(
        "id=vdhs_zygisk`nversion=1.3.0`ntargetPackage=bad:pkg`n",
        "id=vdhs_zygisk`nversion=1.3.0`ntargetPackage=../evil`n",
        "id=vdhs_zygisk`nversion=1.3.0`ntargetPackage=`n",
        "id=vdhs_zygisk`nversion=1.3.0`ntargetPackage=com.example.one`ntargetPackage=com.example.two`n"
    )) {
        $badZip = Join-Path $work 'bad-target.zip'
        New-ModuleZip -Path $badZip -PropText $badProp -Files (New-FullModuleFiles)
        Clear-Calls
        Rejects { & $installer -Adb $adb -ZipPath $badZip -HeadsetOnly -NoReboot } 'invalid targetPackage|duplicate targetPackage'
        Assert ((Calls) -eq '') 'Invalid targetPackage ZIP touched ADB before failing.'
    }

    $headsetOnlyDir = Join-Path $work 'headset-only-bundle'
    New-Item -ItemType Directory -Path $headsetOnlyDir -Force | Out-Null
    Copy-Item -LiteralPath $InstallerPath -Destination (Join-Path $headsetOnlyDir 'install-vd-picoenhance.ps1') -Force
    Copy-Item -LiteralPath $customZip -Destination (Join-Path $headsetOnlyDir 'vdhs_zygisk.zip') -Force
    Copy-Item -LiteralPath $realMesh -Destination (Join-Path $headsetOnlyDir 'hand_mesh_fb.bin') -Force
    Clear-Calls
    Rejects { & (Join-Path $headsetOnlyDir 'install-vd-picoenhance.ps1') -Adb $adb -NoReboot } 'PC payload missing.*-HeadsetOnly'
    Write-Host 'PASS: custom targetPackage handling, validation, and missing-pc -HeadsetOnly hint.'

    Write-Host "All unified installer fixture checks passed on PowerShell $($PSVersionTable.PSVersion)."
} finally {
    $env:VD_UNIFIED_FIXTURE=$saved
    $env:LOCALAPPDATA=$savedLocal
    Remove-Item -LiteralPath $work -Recurse -Force
}
