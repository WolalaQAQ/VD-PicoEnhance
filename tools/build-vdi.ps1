#Requires -Version 7.3
<#
.SYNOPSIS
Build a separate headset package for one known Virtual Desktop client ID.
.DESCRIPTION
Uses the normal build in an isolated, tracked-source copy. No device access,
runtime package discovery, APK changes or changes to the default release.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('VDI', 'VDITracking')]
    [string]$Profile
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$clients = @{
    VDI = 'VirtualDesktop11345.Android'
    VDITracking = 'VirtualDesktop11345.PicoFix'
}
$client = $clients[$Profile]
$official = 'VirtualDesktop.Android'
$out = Join-Path $repo "zygisk/dist/$client"

# Keep the existing exact matches. Only the package identity changes, including
# the paths used by the gesture mirror and the matching headset installer.
$targets = @{
    'zygisk/jni/module.cpp' = 'kTargetProcess = "VirtualDesktop.Android"'
    'mod/native/vdhs_shell.c' = 'kVd = "VirtualDesktop.Android"'
    'coldstart/java/org/vdpico/capability/CapabilityProtocol.java' = 'TARGET = "VirtualDesktop.Android"'
    'mixedvr/headset/local_files.h' = '#define LOCAL_APP "VirtualDesktop.Android"'
    'zygisk/service.sh' = '/data/data/VirtualDesktop.Android/vdhs/system_gestures.txt'
    'zygisk/customize.sh' = 'target process: VirtualDesktop.Android (untouched official APK)'
    'tools/install-vd-picoenhance.ps1' = '$AppId = ''VirtualDesktop.Android'''
}
$files = @(git -C $repo -c core.quotePath=false ls-files --recurse-submodules -- assets/mesh coldstart mixedvr/headset mod tools zygisk)
if ($LASTEXITCODE -ne 0 -or $files -cnotcontains 'mod/native/third_party/shadowhook/CMakeLists.txt') {
    throw 'Build from a Git checkout with the ShadowHook submodule initialized.'
}
$scratch = [IO.Directory]::CreateTempSubdirectory('vd-client-').FullName
try {
    foreach ($relative in $files) {
        $source = Join-Path $repo $relative
        $copy = Join-Path $scratch $relative
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($copy)) | Out-Null
        [IO.File]::Copy($source, $copy)
    }
    foreach ($local in 'sdk-path.txt', 'jdk-path.txt') {
        $file = Join-Path $PSScriptRoot $local
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            Copy-Item -LiteralPath $file -Destination (Join-Path $scratch 'tools')
        }
    }
    foreach ($relative in $targets.Keys) {
        $file = Join-Path $scratch $relative
        $text = [IO.File]::ReadAllText($file)
        if (!$text.Contains($targets[$relative])) { throw "Check the VD package binding in $relative" }
        $text = $text.Replace($official, $client).Replace('(untouched official APK)', '(opt-in client build)')
        [IO.File]::WriteAllText($file, $text)
    }
    $prop = Join-Path $scratch 'zygisk/module.prop'
    $metadata = [IO.File]::ReadAllText($prop)
    $metadata = $metadata.Replace('name=VD-PicoEnhance', "name=VD-PicoEnhance ($client)")
    $metadata = $metadata.Replace('the unmodified official Virtual Desktop', $client)
    [IO.File]::WriteAllText($prop, $metadata)

    # CMake's assembler detection also uses the caller's working directory.
    Push-Location -LiteralPath $scratch
    try { & (Join-Path $scratch 'zygisk/build.ps1') -Pack }
    finally { Pop-Location }
    $archive = Join-Path $scratch 'zygisk/dist/vdhs_zygisk.zip'
    [IO.Directory]::CreateDirectory($out) | Out-Null
    Copy-Item -LiteralPath $archive, (Join-Path $scratch 'tools/install-vd-picoenhance.ps1'),
        (Join-Path $scratch 'assets/mesh/hand_mesh_fb.bin') -Destination $out -Force
    Write-Host "Headset only ($client) -> $out"
} finally {
    $tmp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ([IO.Path]::GetDirectoryName($scratch) -eq [IO.Path]::TrimEndingDirectorySeparator($tmp) -and
        [IO.Path]::GetFileName($scratch).StartsWith('vd-client-')) {
        Remove-Item -LiteralPath $scratch -Recurse -Force
    }
}
