#Requires -Version 5.1
<#
.SYNOPSIS
    Install or manage VD-PicoEnhance on the headset and Windows PC.

.DESCRIPTION
    Uses the module ZIP and hand mesh beside this script, pushes them to a
    connected PICO 4 / PICO 4 Pro headset over adb, installs the root module
    (Magisk, KernelSU, or APatch), places the mesh in Virtual Desktop's private
    directory when VD is installed, and reboots the headset.

    Download and extract VD-PicoEnhance-v<version>.zip from the release.
    Keep this script, vdhs_zygisk.zip and hand_mesh_fb.bin together. This script
    never downloads files; missing files cause an error before any device changes.

    Installs the local PC patch, headset module and mesh before reboot.
    The PC patch supplies PICO controller battery properties to SteamVR.

.PARAMETER Action
    Install (default), Status (local PC battery patch), or Uninstall.
    Install and Uninstall require an ADB connection to the headset.

.PARAMETER DriverPath
    Complete path to the VD Streamer driver when not auto-detected.

.PARAMETER HeadsetOnly
    Install or uninstall only the headset module without changing PC files.

.PARAMETER ZipPath
    Local Magisk/Zygisk module ZIP. Defaults to vdhs_zygisk.zip beside this script.

.PARAMETER MeshPath
    Local hand mesh blob. Defaults to hand_mesh_fb.bin beside this script.
    An existing mesh is preserved unless this parameter is explicitly supplied.

.PARAMETER Adb
    Path to adb.exe. Defaults to adb on PATH, next to this script, or Android SDK platform-tools.

.PARAMETER Serial
    Target device serial, needed only when several devices are connected.

.PARAMETER Mode
    Payload mode written to the installed module: 2 = full layer (default),
    1 = injection smoke test.

.PARAMETER NoReboot
    Do not reboot the headset when finished.

.EXAMPLE
    ./install-vd-picoenhance.ps1

.EXAMPLE
    ./install-vd-picoenhance.ps1 -HeadsetOnly

.EXAMPLE
    ./install-vd-picoenhance.ps1 -ZipPath ./vdhs_zygisk.zip -MeshPath ./hand_mesh_fb.bin -NoReboot
#>
[CmdletBinding()]
param(
    [ValidateSet('Install','Status','Uninstall')][string]$Action = 'Install',
    [string]$ZipPath,
    [string]$MeshPath,
    [string]$Adb,
    [string]$Serial,
    [string]$DriverPath = (Join-Path $env:ProgramFiles 'Virtual Desktop Streamer/OpenVRDriver/bin/win64/driver_VirtualDesktop.dll'),
    [ValidateSet(1, 2)][int]$Mode = 2,
    [switch]$NoReboot,
    [switch]$HeadsetOnly
)

$ErrorActionPreference = 'Stop'

$DefaultAppId = 'VirtualDesktop.Android'
$AppId = $DefaultAppId
$ModuleId = 'vdhs_zygisk'
$AppDir = "/data/data/$AppId"
$ReplaceMesh = if ($PSBoundParameters.ContainsKey('MeshPath')) { 1 } else { 0 }
$ExplicitSerial = $PSBoundParameters.ContainsKey('Serial')
$pcPackage = Join-Path $PSScriptRoot 'pc'
$pcInstaller = Join-Path $pcPackage 'install.ps1'
$pcNativePatch = Join-Path $pcPackage 'NativePatch.cs'
$installPC = -not $HeadsetOnly -and ($Action -ne 'Install' -or $Mode -eq 2)

function Write-Step { param([string]$Message) Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Ok { param([string]$Message) Write-Host "    $Message" -ForegroundColor Green }
function Write-Note { param([string]$Message) Write-Host "    $Message" -ForegroundColor Yellow }

function Find-VdDriverPath {
    param([string]$Fallback, [bool]$AllowHeadsetOnlyHint)

    function Collect-VdDrivers {
        param([string[]]$RawPaths)
        $found = [Collections.Generic.List[string]]::new()
        $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($rawPath in $RawPaths) {
            if (-not $rawPath) { continue }
            $clean = $rawPath.Trim().Trim('"')
            if (-not $clean) { continue }
            $probes = [Collections.Generic.List[string]]::new()
            if ($clean.EndsWith('driver_VirtualDesktop.dll', [StringComparison]::OrdinalIgnoreCase)) {
                $probes.Add($clean)
            } else {
                try { $probes.Add((Join-Path $clean 'bin/win64/driver_VirtualDesktop.dll')) } catch {}
                try { $probes.Add((Join-Path $clean 'OpenVRDriver/bin/win64/driver_VirtualDesktop.dll')) } catch {}
            }
            foreach ($probe in $probes) {
                try {
                    if (Test-Path -LiteralPath $probe -PathType Leaf) {
                        $full = [IO.Path]::GetFullPath($probe)
                        if ($seen.Add($full)) { $found.Add($full) }
                    }
                } catch {}
            }
        }
        return ,$found
    }

    $hint = if ($AllowHeadsetOnlyHint) { 'Pass -DriverPath <path> to select one, or pass -HeadsetOnly.' }
            else { 'Pass -DriverPath <path> to select one.' }

    # Prefer SteamVR's active openvrpaths.vrpath registration over install-directory fallbacks.
    if ($env:LOCALAPPDATA) {
        $vrpath = Join-Path $env:LOCALAPPDATA 'openvr/openvrpaths.vrpath'
        if (Test-Path -LiteralPath $vrpath -PathType Leaf) {
            $vrDirs = @()
            try {
                $json = Get-Content -LiteralPath $vrpath -Raw -Encoding UTF8 | ConvertFrom-Json
                $vrDirs = @($json.external_drivers)
            } catch {}
            $vrFound = Collect-VdDrivers -RawPaths $vrDirs
            if ($vrFound.Count -eq 1) { return $vrFound[0] }
            if ($vrFound.Count -gt 1) {
                $list = ($vrFound | ForEach-Object { "  - $_" }) -join [Environment]::NewLine
                throw "Multiple Virtual Desktop Streamer drivers are registered in SteamVR:`n$list`n$hint"
            }
        }
    }

    $fallbackPaths = [Collections.Generic.List[string]]::new()
    if ($Fallback) { $fallbackPaths.Add($Fallback) }
    foreach ($regPath in @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )) {
        try {
            foreach ($item in @(Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue)) {
                if ($item.DisplayName -like '*Virtual Desktop Streamer*' -and $item.InstallLocation) {
                    $fallbackPaths.Add($item.InstallLocation)
                }
            }
        } catch {}
    }

    $found = Collect-VdDrivers -RawPaths $fallbackPaths.ToArray()
    if ($found.Count -eq 1) { return $found[0] }
    if ($found.Count -gt 1) {
        $list = ($found | ForEach-Object { "  - $_" }) -join [Environment]::NewLine
        throw "Multiple Virtual Desktop Streamer drivers were found:`n$list`n$hint"
    }
    return $Fallback
}

if (($Action -eq 'Status' -or $installPC) -and -not $PSBoundParameters.ContainsKey('DriverPath')) {
    $DriverPath = Find-VdDriverPath -Fallback $DriverPath -AllowHeadsetOnlyHint ($Action -ne 'Status')
}

function Invoke-Adb {
    param([string[]]$Arguments)
    # Windows PowerShell 5.1 does not turn native exit codes into exceptions.
    $output = & $Adb @Arguments
    if ($LASTEXITCODE -ne 0) {
        throw "adb failed (exit code $LASTEXITCODE): $($Arguments -join ' ')`n$($output -join [Environment]::NewLine)"
    }
    $output
}

function Invoke-RootShell {
    param([string]$Command)
    # Windows PowerShell 5.1 strips embedded double quotes when invoking native EXEs.
    # Keeping all remote root commands free of quotes guarantees identical argv across PS 5.1 and PS 7.
    if ($Command -match '["'']') {
        throw 'Internal error: root shell command must not contain quotes.'
    }
    Invoke-Adb -Arguments @('-s', $Serial, 'shell', "su -c '$Command'")
}

function Test-MeshBlob {
    param([string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $len = [int64]$bytes.Length
    if ($len -lt 160) {
        throw "Hand mesh file '$Path' is too small ($len bytes)."
    }
    if ($bytes[0] -ne 0x56 -or $bytes[1] -ne 0x44 -or $bytes[2] -ne 0x48 -or $bytes[3] -ne 0x4D) {
        throw "Hand mesh file '$Path' is not a valid VDHM mesh blob."
    }
    $ver = [BitConverter]::ToUInt32($bytes, 4)
    $nh = [BitConverter]::ToUInt32($bytes, 8)
    $size = [BitConverter]::ToUInt32($bytes, 12)
    $crcExpected = [BitConverter]::ToUInt32($bytes, 16)
    $hsz = [BitConverter]::ToUInt32($bytes, 20)
    if ($ver -ne 1 -or $nh -ne 2 -or [int64]$size -ne $len -or $hsz -ne 64) {
        throw "Hand mesh file '$Path' has an unsupported header (ver=$ver, hands=$nh, size=$size/$len, hsz=$hsz)."
    }
    $table = New-Object int64[] 256
    for ($n = 0; $n -lt 256; $n++) {
        [int64]$c = $n
        for ($b = 0; $b -lt 8; $b++) {
            if (($c -band 1) -ne 0) { $c = ($c -shr 1) -bxor 0xEDB88320L }
            else { $c = $c -shr 1 }
        }
        $table[$n] = $c
    }
    [int64]$crc = 0xFFFFFFFFL
    for ($i = 32; $i -lt $bytes.Length; $i++) {
        $crc = ($crc -shr 8) -bxor $table[($crc -bxor $bytes[$i]) -band 0xFF]
    }
    $crcActual = [uint32]($crc -bxor 0xFFFFFFFFL)
    if ($crcActual -ne $crcExpected) {
        throw ("Hand mesh file '$Path' failed CRC32 check (expected 0x{0:x8}, got 0x{1:x8})." -f $crcExpected, $crcActual)
    }
    # Match mod/native/vdhs_hand.c blob_validate() hand-record, array-bound, and index checks.
    $elemSizes = @(28, 4, 4, 12, 12, 8, 8, 16, 2)
    for ($h = 0; $h -lt 2; $h++) {
        $off = 32 + 64 * $h
        $handId = [BitConverter]::ToUInt32($bytes, $off)
        $jointCount = [BitConverter]::ToUInt32($bytes, $off + 4)
        $vertexCount = [BitConverter]::ToUInt32($bytes, $off + 8)
        $indexCount = [BitConverter]::ToUInt32($bytes, $off + 12)
        if ($handId -ne [uint32]($h + 1) -or $jointCount -ne 26 -or $vertexCount -eq 0 -or
            $indexCount -eq 0 -or ($indexCount % 3) -ne 0) {
            throw "Hand mesh file '$Path' has an invalid hand record $h (hand=$handId, joints=$jointCount, verts=$vertexCount, indices=$indexCount)."
        }
        $arrayOffsets = New-Object int64[] 9
        for ($k = 0; $k -lt 9; $k++) {
            $aoff = [int64][BitConverter]::ToUInt32($bytes, $off + 16 + 4 * $k)
            $count = if ($k -lt 3) { [int64]$jointCount } elseif ($k -lt 8) { [int64]$vertexCount } else { [int64]$indexCount }
            if (($aoff % 16) -ne 0 -or ($aoff + $count * $elemSizes[$k]) -gt $len) {
                throw "Hand mesh file '$Path' has an out-of-bounds or unaligned array $k in hand record $h."
            }
            $arrayOffsets[$k] = $aoff
        }
        $idxBase = [int]$arrayOffsets[8]
        for ($j = 0; $j -lt [int]$indexCount; $j++) {
            $idxVal = [BitConverter]::ToInt16($bytes, $idxBase + 2 * $j)
            if ($idxVal -lt 0 -or [uint32]$idxVal -ge $vertexCount) {
                throw "Hand mesh file '$Path' has an out-of-range triangle index $idxVal in hand record $h."
            }
        }
    }
}

function Read-ModuleZipInfo {
    param([string]$Path)
    Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue
    try {
        $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    } catch {
        throw "Module ZIP '$Path' is not a readable ZIP archive: $($_.Exception.Message)"
    }
    try {
        $propEntry = $zip.GetEntry('module.prop')
        if (-not $propEntry) { throw "Module ZIP '$Path' is missing module.prop." }
        $reader = New-Object IO.StreamReader($propEntry.Open(), [Text.Encoding]::UTF8)
        try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $id = [regex]::Match($text, '(?m)^id=([^\r\n]+)').Groups[1].Value.Trim()
        $version = [regex]::Match($text, '(?m)^version=([^\r\n]+)').Groups[1].Value.Trim()
        if ($id -cne $ModuleId) {
            throw "Module ZIP '$Path' has module id '$id', expected exact '$ModuleId'."
        }
        if (-not $version -or $version -notmatch '^[A-Za-z0-9._+-]+$') {
            throw "Module ZIP '$Path' has missing or invalid version '$version' in module.prop."
        }
        $targetPackage = $DefaultAppId
        $targetMatches = [regex]::Matches($text, '(?m)^targetPackage=([^\r\n]*)')
        if ($targetMatches.Count -gt 1) {
            throw "Module ZIP '$Path' has duplicate targetPackage entries in module.prop."
        }
        if ($targetMatches.Count -eq 1) {
            $targetPackage = $targetMatches[0].Groups[1].Value.Trim()
            if (-not $targetPackage -or $targetPackage.Length -gt 128 -or
                $targetPackage -cnotmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
                throw "Module ZIP '$Path' has invalid targetPackage '$targetPackage' in module.prop."
            }
        }
        $requiredEntries = @(
            'module.prop', 'customize.sh', 'post-fs-data.sh', 'service.sh',
            'coldstart.sh', 'uninstall.sh', 'mixedvr.sh',
            'capability/classes.dex', 'capability/control.jar',
            'bin/vdhs-mixedvrd', 'bin/tracking-control.jar',
            'zygisk/arm64-v8a.so',
            'payload/libvdhs.so', 'payload/libvdhs_shell.so', 'payload/VdHsMod.dll',
            'payload/backend.txt', 'payload/mode.txt', 'payload/ui_zh.txt',
            'payload/hand_mesh_fb.bin'
        )
        $hashTargets = @('zygisk/arm64-v8a.so', 'capability/classes.dex', 'payload/libvdhs.so', 'payload/VdHsMod.dll')
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $hashes = @{}
            foreach ($req in $requiredEntries) {
                $entry = $zip.GetEntry($req)
                if (-not $entry) { throw "Module ZIP '$Path' is missing required entry '$req'." }
                if ($entry.Length -le 0) { throw "Module ZIP '$Path' has empty required entry '$req'." }
                if ($hashTargets -contains $req) {
                    $stream = $entry.Open()
                    try {
                        $digest = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant()
                    } finally { $stream.Dispose() }
                    $hashes[$req] = $digest
                }
            }
        } finally { $sha.Dispose() }
        return [pscustomobject]@{
            Id=$id
            Version=$version
            TargetPackage=$targetPackage
            ZygiskSha256=$hashes['zygisk/arm64-v8a.so']
            DexSha256=$hashes['capability/classes.dex']
            LibSha256=$hashes['payload/libvdhs.so']
            DllSha256=$hashes['payload/VdHsMod.dll']
        }
    } finally {
        $zip.Dispose()
    }
}

function Test-UacCanceled {
    param([Exception]$Exception)
    $cur = $Exception
    while ($null -ne $cur) {
        if ($cur -is [ComponentModel.Win32Exception] -and $cur.NativeErrorCode -eq 1223) { return $true }
        if ($cur.Message -match '(?i)cancel(l)?ed by the user|\u7528\u6237\u5df2\u53d6\u6d88') { return $true }
        $cur = $cur.InnerException
    }
    return $false
}

function Invoke-PC([string]$Operation) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) {
        & $pcInstaller -Action $Operation -DriverPath $DriverPath -PackagePath $pcPackage
        return
    }
    $hostPath = (Get-Command powershell.exe).Source
    $logFile = Join-Path ([IO.Path]::GetTempPath()) ('vd-picoenhance-pc-' + [Guid]::NewGuid().ToString('N') + '.log')
    $arguments = @(
        '-NoLogo','-NoProfile','-ExecutionPolicy','Bypass',
        '-File',('"'+$pcInstaller+'"'),
        '-Action',$Operation,
        '-DriverPath',('"'+$DriverPath+'"'),
        '-PackagePath',('"'+$pcPackage+'"'),
        '-LogPath',('"'+$logFile+'"')
    )
    try {
        try {
            $process = Start-Process -FilePath $hostPath -ArgumentList $arguments -Verb RunAs -Wait -PassThru
        } catch {
            if (Test-UacCanceled $_.Exception) {
                throw "Administrator approval was canceled. PC $Operation was not performed."
            }
            throw
        }
        $exitCode = $process.ExitCode
        $detail = ''
        try {
            if (Test-Path -LiteralPath $logFile -PathType Leaf) {
                $raw = Get-Content -LiteralPath $logFile -Raw -Encoding UTF8
                if ($null -ne $raw) { $detail = $raw.Trim() }
            }
        } catch {}
        if ($exitCode -ne 0) {
            if ($detail) { throw "PC $Operation failed (exit code $exitCode): $detail" }
            throw "PC $Operation failed (exit code $exitCode)."
        }
        if ($detail) { Write-Ok $detail }
    } finally {
        try {
            if (Test-Path -LiteralPath $logFile -PathType Leaf) { Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue }
        } catch {}
    }
}

if ($Action -in 'Status','Uninstall' -and (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'PicoMixedVR/installation.json') -PathType Leaf)) {
    Write-Host 'PicoHand<->Knuckles moved to PicoIndexBridge: https://github.com/WolalaQAQ/PicoIndexBridge'
}
if ($Action -eq 'Status') {
    if (Test-Path -LiteralPath $DriverPath -PathType Leaf) { & $pcInstaller -Action Status -DriverPath $DriverPath }
    else { Write-Host "VD Streamer driver not found at $DriverPath. Use -DriverPath for a different location." }
    return
}

# --- PC preflight -----------------------------------------------------------
$pcActionNeeded = $false
if ($installPC) {
    if ($Action -eq 'Install') {
        foreach ($file in @($pcInstaller, $pcNativePatch, (Join-Path $pcPackage 'vd-picoenhance.pe'), (Join-Path $pcPackage 'capsule.json'))) {
            if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw 'PC payload missing. Extract the complete release bundle before installing, or pass -HeadsetOnly to install only the headset module.' }
        }
        if (-not (Test-Path -LiteralPath $DriverPath -PathType Leaf)) {
            throw "VD Streamer driver not found at '$DriverPath'. Pass -DriverPath <path> if Virtual Desktop Streamer is installed elsewhere, or pass -HeadsetOnly to install all headset features without PC controller battery support."
        }
        if (Get-Process -Name vrserver -ErrorAction SilentlyContinue) { throw 'Exit SteamVR before installing or uninstalling. No files were changed.' }
        $status = & $pcInstaller -Action Status -DriverPath $DriverPath
        if ($status.receipt_invalid -and -not $status.official) {
            throw "VD-PicoEnhance install receipt beside '$DriverPath' is damaged. Reinstall or repair Virtual Desktop Streamer, or pass -HeadsetOnly. No files were changed."
        }
        if (-not $status.official -and -not $status.owned_patch) {
            $ver = try { (Get-Item -LiteralPath $DriverPath).VersionInfo.ProductVersion } catch { '' }
            $verNote = if ($ver) { " (version $ver)" } else { '' }
            throw "Unsupported VD Streamer driver at '$DriverPath'$verNote. Only Virtual Desktop Streamer 1.34.22.0 and 1.34.25.0 are supported for the PC battery patch. Pass -HeadsetOnly to install all headset features without PC controller battery support. No files were changed."
        }
        $pcActionNeeded = $true
    } elseif ($Action -eq 'Uninstall') {
        if (-not (Test-Path -LiteralPath $pcInstaller -PathType Leaf) -or -not (Test-Path -LiteralPath $pcNativePatch -PathType Leaf)) {
            Write-Note 'PC installer files are incomplete beside this script; skipping PC restore and continuing headset uninstall.'
        } elseif (-not (Test-Path -LiteralPath $DriverPath -PathType Leaf)) {
            Write-Note "VD Streamer driver not found at '$DriverPath'; skipping PC restore."
        } else {
            $status = & $pcInstaller -Action Status -DriverPath $DriverPath
            $hasReceipt = if ($status.PSObject.Properties['receipt_present']) { [bool]$status.receipt_present } else { $true }
            $badReceipt = if ($status.PSObject.Properties['receipt_invalid']) { [bool]$status.receipt_invalid } else { $false }
            $backupOk = if ($status.PSObject.Properties['backup_valid']) { [bool]$status.backup_valid } else { $true }
            if ($badReceipt -and -not $status.official) {
                Write-Note "PC VD install receipt beside '$DriverPath' is damaged; leaving the PC driver untouched (repair Virtual Desktop Streamer if needed) and continuing headset uninstall."
            } elseif ($status.owned_patch -and -not $backupOk) {
                Write-Note "Original PC VD driver backup beside '$DriverPath' is missing or damaged; leaving the PC driver untouched (repair Virtual Desktop Streamer to restore it) and continuing headset uninstall."
            } elseif ($status.official -and -not $hasReceipt) {
                Write-Note "PC VD driver at '$DriverPath' is already an untouched official driver; skipping PC restore."
            } elseif ($status.owned_patch -or ($status.official -and $hasReceipt)) {
                if (Get-Process -Name vrserver -ErrorAction SilentlyContinue) { throw 'Exit SteamVR before installing or uninstalling. No files were changed.' }
                $pcActionNeeded = $true
            } else {
                Write-Note "PC VD driver at '$DriverPath' is another version (for example after a Streamer update); leaving it untouched and continuing headset uninstall."
            }
        }
    }
}

# --- locate and strictly validate the local module and mesh -----------------
$moduleInfo = $null
if ($Action -eq 'Install') {
    Write-Step 'Looking for the local module and hand mesh'
    if (-not $ZipPath) { $ZipPath = Join-Path $PSScriptRoot 'vdhs_zygisk.zip' }
    if (-not $MeshPath) { $MeshPath = Join-Path $PSScriptRoot 'hand_mesh_fb.bin' }
    if (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
        throw "Module ZIP not found: $ZipPath. Keep vdhs_zygisk.zip from the same release beside this script, or pass -ZipPath. No files will be downloaded."
    }
    if (-not (Test-Path -LiteralPath $MeshPath -PathType Leaf)) {
        throw "Hand mesh not found: $MeshPath. Keep hand_mesh_fb.bin from the same release beside this script, or pass -MeshPath. No files will be downloaded."
    }
    $ZipPath = (Resolve-Path -LiteralPath $ZipPath).ProviderPath
    $MeshPath = (Resolve-Path -LiteralPath $MeshPath).ProviderPath
    $moduleInfo = Read-ModuleZipInfo -Path $ZipPath
    $AppId = $moduleInfo.TargetPackage
    $AppDir = "/data/data/$AppId"
    Test-MeshBlob -Path $MeshPath
    Write-Ok "module: $ZipPath ($($moduleInfo.Id) v$($moduleInfo.Version))"
    if ($AppId -cne $DefaultAppId) {
        Write-Note "Custom target package: $AppId (official support is limited to unmodified $DefaultAppId; compatibility is not guaranteed)."
    }
    Write-Ok "mesh: $MeshPath"
}

# --- locate adb -------------------------------------------------------------
if (-not $Adb) {
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { $Adb = $cmd.Source }
    else {
        $adbCandidates = @(
            (Join-Path $PSScriptRoot 'adb.exe'),
            (Join-Path $PSScriptRoot 'platform-tools\adb.exe')
        )
        foreach ($sdk in @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT, $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'Android\Sdk' }))) {
            if ($sdk) { $adbCandidates += (Join-Path $sdk 'platform-tools\adb.exe') }
        }
        foreach ($candidate in $adbCandidates) {
            if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) { $Adb = $candidate; break }
        }
    }
}
if (-not $Adb -or -not (Test-Path -LiteralPath $Adb)) {
    throw 'adb not found. Install Android platform-tools, put adb on PATH, or pass -Adb <path>.'
}
$Adb = (Resolve-Path -LiteralPath $Adb).ProviderPath
Write-Ok "adb: $Adb"

# --- find and verify the headset (for BOTH Install and Uninstall) -----------
Write-Step 'Looking for a headset'
$deviceList = Invoke-Adb -Arguments @('devices')
$entries = @($deviceList | Select-Object -Skip 1 | ForEach-Object {
    $parts = ($_ -split '\s+') | Where-Object { $_ }
    if ($parts.Count -ge 2) { [pscustomobject]@{ Serial=$parts[0]; State=$parts[1] } }
})
$devices = @($entries | Where-Object { $_.State -eq 'device' } | ForEach-Object { $_.Serial })
if ($Serial) {
    if ($devices -notcontains $Serial) {
        $match = $entries | Where-Object { $_.Serial -eq $Serial } | Select-Object -First 1
        if ($match -and $match.State -eq 'unauthorized') {
            throw "Device $Serial is 'unauthorized'. Put on the headset and approve the USB debugging prompt."
        }
        if ($match) {
            throw "Device $Serial is in '$($match.State)' state instead of 'device'."
        }
        throw "Device $Serial is not connected in 'device' state."
    }
} else {
    if ($devices.Count -eq 0) {
        $unauthorized = @($entries | Where-Object { $_.State -eq 'unauthorized' } | ForEach-Object { $_.Serial })
        if ($unauthorized.Count -gt 0) {
            throw "Headset detected in 'unauthorized' state ($($unauthorized -join ', ')). Put on the headset and approve the USB debugging prompt."
        }
        $offline = @($entries | Where-Object { $_.State -eq 'offline' } | ForEach-Object { $_.Serial })
        if ($offline.Count -gt 0) {
            throw "Headset detected in 'offline' state ($($offline -join ', ')). Reconnect USB or re-establish wireless ADB."
        }
        throw 'No headset in "device" state. Connect it over USB, enable USB debugging and authorize this PC.'
    }
    if ($devices.Count -gt 1) { throw "Several devices are connected ($($devices -join ', ')). Re-run with -Serial <serial>." }
    $Serial = $devices[0]
}

$propRaw = (Invoke-Adb -Arguments @('-s', $Serial, 'shell', 'getprop ro.product.manufacturer; echo __SEP__; getprop ro.product.brand; echo __SEP__; getprop ro.product.model; echo __SEP__; getprop ro.product.device; echo __SEP__; getprop ro.product.cpu.abi; echo __SEP__; getprop ro.build.fingerprint')) -join "`n"
$propParts = $propRaw -split '__SEP__'
$devManufacturer = if ($propParts.Length -ge 1) { $propParts[0].Trim() } else { '' }
$devBrand = if ($propParts.Length -ge 2) { $propParts[1].Trim() } else { '' }
$devModel = if ($propParts.Length -ge 3) { $propParts[2].Trim() } else { '' }
$devDevice = if ($propParts.Length -ge 4) { $propParts[3].Trim() } else { '' }
$devAbi = if ($propParts.Length -ge 5) { $propParts[4].Trim() } else { '' }
$devFingerprint = if ($propParts.Length -ge 6) { $propParts[5].Trim() } else { '' }
$deviceLabel = if ($devModel) { "$devModel ($devAbi) via $Serial" } else { $Serial }
Write-Ok "device: $deviceLabel"

$isPicoVendor = ($devManufacturer -match '(?i)pico') -or ($devBrand -match '(?i)pico') -or ($devFingerprint -match '(?i)^pico/')
$isSupportedPico4 = ($devAbi -eq 'arm64-v8a') -and $isPicoVendor -and ($devModel -notmatch '(?i)ultra') -and (
    ($devDevice -match '(?i)^(PICOA8110|A8110|Phoenix|Phoenix_G|PICO4)$') -or
    ($devModel -match '(?i)^PICO\s*4(\s*(Pro|Enterprise))?$') -or
    ($devFingerprint -match '(?i)^pico/(phoenix|phoenix_|pico4)/|/picoa8110:|/a8110:')
)
if ($Action -eq 'Install' -and -not $isSupportedPico4) {
    throw "Connected device $deviceLabel is not a supported arm64 PICO 4 / PICO 4 Pro headset (device='$devDevice', manufacturer='$devManufacturer'). Connect your PICO 4 / 4 Pro or pass -Serial <headset>."
}
if ($Action -eq 'Uninstall' -and -not $isSupportedPico4 -and -not $ExplicitSerial) {
    throw "Connected device $deviceLabel is not a PICO 4 / PICO 4 Pro headset; refusing automatic uninstall so another Android device is not touched. Connect your PICO headset, or pass -Serial $Serial explicitly if recovering a module on this device."
}

# --- root and active root-manager discovery (before PC writes) --------------
Write-Step 'Checking root'
$id = (Invoke-RootShell -Command 'id') | Out-String
if ($id -notmatch 'uid=0') {
    throw "Root is required and 'su' did not return uid=0. Enable Magisk/KernelSU/APatch and grant shell root."
}
Write-Ok 'root ok'

if ($Action -eq 'Uninstall' -and -not $isSupportedPico4) {
    $ownedModCmd = "found=0; for p in /data/adb/modules/$ModuleId/module.prop /data/adb/modules_update/$ModuleId/module.prop; do " +
                   "if [ -f `$p ] && [ ! -L `$p ]; then mid=`$(sed -n s/^id=//p `$p | tr -cd 0-9A-Za-z._+-); if [ x`$mid = x$ModuleId ]; then found=1; fi; fi; done; echo OWNED_MOD=`$found"
    $ownedOut = (Invoke-RootShell -Command $ownedModCmd) | Out-String
    if ($ownedOut -notmatch 'OWNED_MOD=1') {
        throw "Device $deviceLabel does not have $ModuleId installed; refusing to modify PC or device."
    }
}

# Probe active root managers using live daemon/kernel checks where available.
# Upstream ksud debug version exits 0 even with "Kernel Version: 0", so require a positive integer.
# Keep command quote-free for Windows PowerShell 5.1 native argv safety.
$detectMgrCmd = 'found=0; ksu_inactive=0; ' +
                'for b in /data/adb/ksud /data/adb/ksu/bin/ksud ksud; do ' +
                '  kv=$($b debug version 2>/dev/null | tr -cd 0-9); ' +
                '  case x$kv in x) ;; x0|x00*) ksu_inactive=1 ;; *) echo MGR=ksud:$b; found=1; break ;; esac; ' +
                'done; ' +
                'if [ -d /data/adb/ap ]; then ' +
                '  for b in /data/adb/ap/bin/apd /data/adb/apd apd; do ' +
                '    if $b -V >/dev/null 2>&1; then echo MGR=apd:$b; found=1; break; fi; ' +
                '  done; ' +
                'fi; ' +
                'for b in magisk /sbin/magisk /system/bin/magisk /debug_ramdisk/magisk; do ' +
                '  if $b -v >/dev/null 2>&1; then echo MGR=magisk:$b; found=1; break; fi; ' +
                'done; ' +
                'if [ $found -eq 0 ] && [ $ksu_inactive -eq 0 ]; then ' +
                '  for b in /data/adb/ksud /data/adb/ksu/bin/ksud ksud; do ' +
                '    if $b -V >/dev/null 2>&1; then echo MGR=ksud:$b; found=1; break; fi; ' +
                '  done; ' +
                'fi; ' +
                'if [ $found -eq 0 ]; then ' +
                '  for b in /data/adb/ap/bin/apd /data/adb/apd apd; do ' +
                '    if $b -V >/dev/null 2>&1; then echo MGR=apd:$b; found=1; break; fi; ' +
                '  done; ' +
                'fi; ' +
                'if [ $found -eq 0 ]; then echo MGR=none:; fi'
$mgrRaw = ((Invoke-RootShell -Command $detectMgrCmd) | Out-String).Trim()
$mgrMatches = @($mgrRaw -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ -match '^MGR=(magisk|ksud|apd):(.+)$' })
$mgrKind = 'none'
$mgrBin = ''
if ($mgrMatches.Count -gt 1) {
    $detectedList = ($mgrMatches | ForEach-Object { $_.Substring(4) }) -join ', '
    throw "Multiple root manager installations were detected on $deviceLabel ($detectedList). Flash vdhs_zygisk.zip manually in your active root manager app, or remove the inactive manager first."
}
if ($mgrMatches.Count -eq 1) {
    $parts = $mgrMatches[0].Substring(4).Split(':', 2)
    $mgrKind = $parts[0]
    $mgrBin = $parts[1]
}

if ($Action -eq 'Install') {
    if ($mgrKind -eq 'none' -or -not $mgrBin) {
        throw 'No active root module manager (magisk, ksud, or apd) found on the headset. No files were changed.'
    }
    Write-Ok "root manager: $mgrKind ($mgrBin)"
    if ($ReplaceMesh -eq 1) {
        $appCheck = ((Invoke-RootShell -Command "if [ -d $AppDir ] && [ ! -L $AppDir ]; then echo present; else echo missing; fi") | Out-String).Trim()
        if ($appCheck -notmatch '(?m)^present$') {
            throw "$AppId is not installed yet on $deviceLabel, so -MeshPath cannot replace its mesh. Install and launch Virtual Desktop once, or omit -MeshPath to use the bundled mesh. No files were changed."
        }
    }
}

# --- uninstall --------------------------------------------------------------
if ($Action -eq 'Uninstall') {
    if ($pcActionNeeded) {
        Invoke-PC 'Uninstall'
        Write-Ok 'Original PC driver restored.'
    }
    $mgrUninstall = if ($mgrKind -eq 'ksud' -or $mgrKind -eq 'apd') { "$mgrBin module uninstall $ModuleId; " } else { '' }
    # Only delete an active directory as a disposable first-install placeholder when a pending
    # update exists AND the active directory has an 'update' marker with no payload/ or uninstall.sh.
    # Any other active directory (including a damaged install with recovery scripts) is marked for
    # removal so uninstall.sh runs on reboot.
    $removeCmd = "set -e; state=absent; act=/data/adb/modules/$ModuleId; upd=/data/adb/modules_update/$ModuleId; " +
                 'if [ -d $upd ] && ( [ ! -d $act ] || ( [ -f $act/update ] && [ ! -d $act/payload ] && [ ! -f $act/uninstall.sh ] ) ); then ' +
                 '  rm -rf $upd; ' +
                 '  if [ -d $act ] && [ ! -L $act ] && [ -f $act/update ] && [ ! -d $act/payload ] && [ ! -f $act/uninstall.sh ]; then rm -rf $act; fi; ' +
                 '  state=pending_cancelled; ' +
                 'elif [ -d $act ]; then ' +
                 "  ${mgrUninstall}if [ -d `$act ]; then touch `$act/remove; fi; " +
                 '  if [ -d $upd ]; then rm -rf $upd; fi; ' +
                 '  state=active_removed; ' +
                 'fi; ' +
                 'echo UNINSTALL_STATE=$state'
    $removeOut = (Invoke-RootShell -Command $removeCmd) | Out-String
    if ($removeOut -notmatch 'UNINSTALL_STATE=(active_removed|pending_cancelled|absent)') {
        throw "Unexpected headset uninstall output; reboot was skipped. Output:`n$($removeOut.Trim())"
    }
    $uninstallState = $Matches[1]
    if ($uninstallState -eq 'active_removed') {
        if (-not $NoReboot) { Invoke-Adb -Arguments @('-s', $Serial, 'reboot') | Out-Null }
        Write-Ok 'Headset module marked for removal on reboot.'
    } elseif ($uninstallState -eq 'pending_cancelled') {
        Write-Ok 'Pending headset module update canceled; no reboot required.'
    } else {
        Write-Note 'Headset module was not installed; no reboot required.'
    }
    return
}

# --- apply PC patch then headset install ------------------------------------
$runId = [Guid]::NewGuid().ToString('N').Substring(0, 12)
$stageDir = "/data/local/tmp/vdhs-install-$runId"
$pcModified = $false
$stageCreated = $false
$managerAccepted = $false
$moduleVerified = $false
$meshState = 'none'
$rebootSent = $false
try {
    if ($pcActionNeeded) {
        Write-Step 'Installing the VD PC patch (approve the Windows permission prompt if shown)'
        Invoke-PC 'Install'
        $pcModified = $true
    }

    Write-Step 'Pushing files to the headset'
    Invoke-Adb -Arguments @('-s', $Serial, 'shell', "mkdir -p $stageDir") | Out-Null
    $stageCreated = $true
    Invoke-Adb -Arguments @('-s', $Serial, 'push', $ZipPath, "$stageDir/vdhs_zygisk.zip") | Out-Null
    Invoke-Adb -Arguments @('-s', $Serial, 'push', $MeshPath, "$stageDir/hand_mesh_fb.bin") | Out-Null
    Write-Ok "pushed to $stageDir"

    Write-Step 'Installing the headset module'
    $installCmd = if ($mgrKind -eq 'magisk') { "$mgrBin --install-module $stageDir/vdhs_zygisk.zip" }
                  else { "$mgrBin module install $stageDir/vdhs_zygisk.zip" }
    $install = (Invoke-RootShell -Command $installCmd) | Out-String
    if ($install.Trim()) { Write-Host ($install.Trim()) }
    $managerAccepted = $true

    Write-Step "Setting payload mode to $Mode and verifying staged payload"
    # Select pending update payload when present (first install or upgrade), otherwise active payload.
    # Verify exact module ID, version, injector, capability DEX, and payload SHA-256 against the input ZIP.
    $modeCmd = "set -e; target=; " +
               "if [ -d /data/adb/modules_update/$ModuleId/payload ]; then target=/data/adb/modules_update/$ModuleId; " +
               "elif [ -d /data/adb/modules/$ModuleId/payload ]; then target=/data/adb/modules/$ModuleId; " +
               'else echo Module-payload-directory-not-found >&2; exit 1; fi; ' +
               "mid=`$(sed -n s/^id=//p `$target/module.prop | tr -cd 0-9A-Za-z._+-); [ x`$mid = x$ModuleId ] || { echo Module-id-mismatch >&2; exit 1; }; " +
               "mver=`$(sed -n s/^version=//p `$target/module.prop | tr -cd 0-9A-Za-z._+-); [ x`$mver = x$($moduleInfo.Version) ] || { echo Module-version-mismatch >&2; exit 1; }; " +
               "tpkg=`$(sed -n s/^targetPackage=//p `$target/module.prop | tr -cd 0-9A-Za-z._); [ x`$tpkg = x ] && tpkg=$DefaultAppId; [ x`$tpkg = x$AppId ] || { echo Module-target-mismatch >&2; exit 1; }; " +
               'set -- $(sha256sum $target/zygisk/arm64-v8a.so); zygh=$1; ' +
               "[ x`$zygh = x$($moduleInfo.ZygiskSha256) ] || { echo Module-zygisk-hash-mismatch >&2; exit 1; }; " +
               'set -- $(sha256sum $target/capability/classes.dex); dexh=$1; ' +
               "[ x`$dexh = x$($moduleInfo.DexSha256) ] || { echo Module-dex-hash-mismatch >&2; exit 1; }; " +
               'set -- $(sha256sum $target/payload/libvdhs.so); libh=$1; ' +
               "[ x`$libh = x$($moduleInfo.LibSha256) ] || { echo Module-libvdhs-hash-mismatch >&2; exit 1; }; " +
               'set -- $(sha256sum $target/payload/VdHsMod.dll); dllh=$1; ' +
               "[ x`$dllh = x$($moduleInfo.DllSha256) ] || { echo Module-dll-hash-mismatch >&2; exit 1; }; " +
               "echo $Mode > `$target/payload/mode.txt; " +
               'actual=$(tr -cd 0-9 < $target/payload/mode.txt); ' +
               "[ x`$actual = x$Mode ] || { echo Mode-write-verification-failed >&2; exit 1; }; " +
               'echo TARGET=$target'
    Invoke-RootShell -Command $modeCmd | Out-Null
    $moduleVerified = $true
    Write-Ok "verified v$($moduleInfo.Version) and set mode = $Mode"

    Write-Step 'Placing the hand mesh'
    # -D includes app data when restoring Android's SELinux labels.
    # Require any existing destination to be a regular non-symlink file, and publish via a per-run unique temp file.
    $meshCmd = "set -e; d=$AppDir; " +
               'if [ ! -d $d ]; then ' +
               "  if [ $ReplaceMesh -eq 1 ]; then echo VirtualDesktop-not-installed >&2; exit 1; fi; " +
               '  echo MESH_DEFERRED=1; exit 0; fi; ' +
               '[ ! -L $d ] || { echo Unsafe-app-directory >&2; exit 1; }; ' +
               'owner=$(stat -c %u:%g $d); ' +
               'if [ -e $d/vdhs ] && ( [ -L $d/vdhs ] || [ ! -d $d/vdhs ] ); then echo Unsafe-vdhs-directory >&2; exit 1; fi; ' +
               'mkdir -p $d/vdhs; chown $owner $d/vdhs; chmod 0700 $d/vdhs; ' +
               'dest=$d/vdhs/hand_mesh_fb.bin; ' +
               'if [ -e $dest ] && ( [ -L $dest ] || [ ! -f $dest ] ); then echo Unsafe-mesh-destination >&2; exit 1; fi; ' +
               "if [ ! -e `$dest ] || [ $ReplaceMesh -eq 1 ]; then " +
               "  tmp=`$d/vdhs/hand_mesh_fb.bin.tmp.$runId; " +
               '  [ ! -e $tmp ] && [ ! -L $tmp ] || { echo Temp-mesh-path-exists >&2; exit 1; }; ' +
               "  ( set -C; cat $stageDir/hand_mesh_fb.bin > `$tmp ) || { rm -f `$tmp; exit 1; }; " +
               '  chown $owner $tmp && chmod 0644 $tmp && mv -f $tmp $dest || { rm -f $tmp; exit 1; }; ' +
               'fi; ' +
               'restorecon -RFD $d/vdhs; ls -l $dest'
    $meshOut = (Invoke-RootShell -Command $meshCmd) | Out-String
    if ($meshOut -match 'MESH_DEFERRED=1') {
        $meshState = 'deferred'
        Write-Note "$AppId is not installed yet; bundled hand mesh will stage automatically on first launch."
    } else {
        $meshState = 'published'
        if ($meshOut.Trim()) { Write-Host ($meshOut.Trim()) }
    }

    # Clean up temporary uploads BEFORE rebooting so ADB disconnect never leaves files behind.
    try {
        Invoke-Adb -Arguments @('-s', $Serial, 'shell', "rm -rf $stageDir") | Out-Null
        $stageCreated = $false
    } catch {
        Write-Note "Could not remove temporary headset staging directory '$stageDir'; clean it up manually with: adb -s $Serial shell rm -rf $stageDir"
        $stageCreated = $false
    }

    if ($NoReboot) {
        Write-Step 'Skipping the reboot (-NoReboot). The module applies on the next boot.'
    } else {
        Write-Step 'Rebooting the headset'
        Invoke-Adb -Arguments @('-s', $Serial, 'reboot') | Out-Null
        $rebootSent = $true
        Write-Ok 'reboot sent; the module applies during boot'
    }
} catch {
    $committed = [Collections.Generic.List[string]]::new()
    if ($pcModified) { $committed.Add('PC VD driver patch applied') }
    if ($moduleVerified) { $committed.Add("headset module v$($moduleInfo.Version) staged and verified (will activate on next boot)") }
    elseif ($managerAccepted) { $committed.Add('root manager accepted module ZIP (verification/mode incomplete; may activate on next boot)') }
    if ($meshState -eq 'published') { $committed.Add('hand mesh written to VD app data (note: -Action Uninstall does not restore a replaced custom mesh)') }
    if ($rebootSent) { $committed.Add('headset reboot sent') }
    if ($committed.Count -gt 0) {
        Write-Note ("Changes already applied before this error: $($committed -join '; '). Re-run after fixing the issue, or run with -Action Uninstall to remove the module and PC patch.")
    }
    throw
} finally {
    if ($stageCreated) {
        try {
            Invoke-Adb -Arguments @('-s', $Serial, 'shell', "rm -rf $stageDir") | Out-Null
        } catch {
            Write-Note "Could not remove temporary headset staging directory '$stageDir'; clean it up manually with: adb -s $Serial shell rm -rf $stageDir"
        }
    }
}

Write-Host ''
Write-Host 'Done.' -ForegroundColor Green
if ($Mode -eq 2) {
    Write-Host 'After boot: full mode (2) is active. Hand-mode startup is enabled by default on verified PICO OS 5.13.7; on other PICO 4 / 4 Pro Android 10 builds (or after an uninstall), run coldstart.sh enable as root to opt in.' -ForegroundColor Gray
} else {
    Write-Host 'After boot: injection smoke-test mode (1) is active; full features and hand-mode startup are disabled.' -ForegroundColor Gray
}
if ($pcActionNeeded) {
    Write-Host 'PICO controller battery support is installed.' -ForegroundColor Gray
} else {
    Write-Host 'Headset-only installation complete.' -ForegroundColor Gray
}
