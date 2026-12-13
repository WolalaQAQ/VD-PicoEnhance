# Build VD-PicoEnhance and stage the Magisk/Zygisk module tree.
#
#   pwsh -File zygisk/build.ps1                 # offline-safe default build
#   pwsh -File zygisk/build.ps1 -Harmony        # also build the Harmony backend, stage 0Harmony.dll
#   pwsh -File zygisk/build.ps1 -Redirect <dll> # also stage Xenko.OpenXR.patched.dll
#   pwsh -File zygisk/build.ps1 -Pack           # build, then pack dist/vdhs_zygisk.zip
#   pwsh -File zygisk/build.ps1 -Pack -TargetPackage <pkg>
#                                               # isolated custom-target build in dist/custom/<pkg>/
#
# Outputs (the module directory is zygisk/ itself; the zygisk/ subdirectory is the
# Magisk ABI directory):
#   zygisk/zygisk/arm64-v8a.so          Zygisk injector
#   zygisk/payload/libvdhs.so           shared native payload
#   zygisk/payload/VdHsMod.dll          managed mod
#   zygisk/payload/backend.txt          backend selection
#   zygisk/payload/hand_mesh_fb.bin     bundled mesh, installed on first app launch
#   zygisk/payload/0Harmony.dll         (optional)
#   zygisk/payload/Xenko.OpenXR.patched.dll (optional, redirect backend)
#
# This script only writes files inside the repository (or an isolated temp build
# directory for custom targets) and never touches a device.
param(
    [switch]$Harmony,
    [string]$RedirectArtifact = "",
    [switch]$Pack,
    [switch]$Clean,
    [string]$TargetPackage = "VirtualDesktop.Android"
)

$ErrorActionPreference = 'Stop'

$DefaultTargetPackage = 'VirtualDesktop.Android'
if (-not $TargetPackage -or $TargetPackage.Length -gt 128 -or
    $TargetPackage -cnotmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
    throw "Invalid -TargetPackage '$TargetPackage'. Expected an Android package name such as '$DefaultTargetPackage'."
}
$IsCustomTarget = ($TargetPackage -cne $DefaultTargetPackage)

$ModuleRoot = Split-Path -Parent $MyInvocation.MyCommand.Path   # .../VD-PicoEnhance/zygisk
$RepoRoot   = Split-Path -Parent $ModuleRoot                    # .../VD-PicoEnhance

# Toolchain paths are resolved at build time so nothing machine-specific is
# committed. Order: ANDROID_SDK_ROOT / ANDROID_HOME, then the untracked local
# file tools/sdk-path.txt. The NDK/CMake versions are the ones this project was
# built and tested with.
$SdkRoot = $env:ANDROID_SDK_ROOT
if (-not $SdkRoot) { $SdkRoot = $env:ANDROID_HOME }
if (-not $SdkRoot) {
    $sdkFile = Join-Path $RepoRoot 'tools\sdk-path.txt'
    if (Test-Path $sdkFile) { $SdkRoot = (Get-Content $sdkFile -Raw).Trim() }
}
if (-not $SdkRoot) { throw 'set ANDROID_SDK_ROOT (or ANDROID_HOME), or write the SDK path to tools/sdk-path.txt' }

$Ndk     = Join-Path $SdkRoot 'ndk\26.1.10909125'
$Cmake   = Join-Path $SdkRoot 'cmake\3.22.1\bin\cmake.exe'
$Ninja   = Join-Path $SdkRoot 'cmake\3.22.1\bin\ninja.exe'
$Dotnet  = if ($env:DOTNET_ROOT) { Join-Path $env:DOTNET_ROOT 'dotnet.exe' } elseif ($cmd = Get-Command dotnet -ErrorAction SilentlyContinue) { $cmd.Source } else { 'dotnet' }
$Toolchain = Join-Path $Ndk 'build\cmake\android.toolchain.cmake'

foreach ($p in @($Ndk, $Cmake, $Ninja, $Dotnet, $Toolchain)) {
    if (-not (Test-Path $p)) { throw "missing tool: $p" }
}

$ReleaseDir    = Join-Path $RepoRoot 'mod\src\VdHsMod\bin\Release'
$VdhsProj      = Join-Path $RepoRoot 'mod\src\VdHsMod\VdHsMod.csproj'
$NativeSrc     = Join-Path $RepoRoot 'mod\native'
$ModSrc        = Join-Path $ModuleRoot 'jni'
$CapabilitySrc = Join-Path $RepoRoot 'coldstart'
$MixedVRSource = Join-Path $RepoRoot 'mixedvr/headset'
$HandMesh      = Join-Path $RepoRoot 'assets\mesh\hand_mesh_fb.bin'
if (-not (Test-Path -LiteralPath $HandMesh -PathType Leaf)) { throw "missing hand mesh: $HandMesh" }

$Utf8NoBom = [Text.UTF8Encoding]::new($false)
$WorkRoot = $null

function Test-AsciiPath([string]$Path) {
    return $Path -notmatch '[^\x00-\x7F]'
}

function Update-ExactSingleLine([string]$Path, [string]$OldLine, [string]$NewLine) {
    $raw = [IO.File]::ReadAllText($Path).Replace("`r`n", "`n")
    $pattern = '(?m)^' + [regex]::Escape($OldLine) + '$'
    $foundMatches = [regex]::Matches($raw, $pattern)
    if ($foundMatches.Count -ne 1) {
        throw "Expected exactly one line matching '$OldLine' in $Path (found $($foundMatches.Count))."
    }
    $updated = [regex]::Replace($raw, $pattern, [Text.RegularExpressions.MatchEvaluator]{ param($m) $NewLine })
    [IO.File]::WriteAllText($Path, $updated, $Utf8NoBom)
}

function Update-CustomModuleMetadata([string]$StageDir, [string]$PackageName) {
    Update-ExactSingleLine (Join-Path $StageDir 'service.sh') `
        "TARGET_PACKAGE=$DefaultTargetPackage" `
        "TARGET_PACKAGE=$PackageName"

    $customizePath = Join-Path $StageDir 'customize.sh'
    Update-ExactSingleLine $customizePath `
        "TARGET_PACKAGE=$DefaultTargetPackage" `
        "TARGET_PACKAGE=$PackageName"
    Update-ExactSingleLine $customizePath `
        'TARGET_LABEL="untouched official APK"' `
        'TARGET_LABEL="custom target build; compatibility not guaranteed"'

    $propPath = Join-Path $StageDir 'module.prop'
    $prop = [IO.File]::ReadAllText($propPath).Replace("`r`n", "`n")
    if ([regex]::Matches($prop, '(?m)^name=VD-PicoEnhance$').Count -ne 1) {
        throw "Expected exact 'name=VD-PicoEnhance' line in $propPath."
    }
    if ([regex]::Matches($prop, '(?m)^description=.+$').Count -ne 1) {
        throw "Expected single 'description=...' line in $propPath."
    }
    $prop = [regex]::Replace($prop, '(?m)^name=VD-PicoEnhance$', "name=VD-PicoEnhance ($PackageName)")
    $customDesc = "description=Custom target build of VD-PicoEnhance for $PackageName on PICO 4 and PICO 4 Pro. Unverified third-party package target; compatibility is not guaranteed. Experimental; needs root + Zygisk. Does not modify the APK."
    $prop = [regex]::Replace($prop, '(?m)^description=.+$', [Text.RegularExpressions.MatchEvaluator]{ param($m) $customDesc })
    if ([regex]::IsMatch($prop, '(?m)^targetPackage=')) {
        throw "Unexpected existing targetPackage field in $propPath."
    }
    if (-not $prop.EndsWith("`n")) { $prop += "`n" }
    $prop += "targetPackage=$PackageName`n"
    [IO.File]::WriteAllText($propPath, $prop, $Utf8NoBom)
}

function Build-CMake([string]$src, [string]$build, [switch]$NoStl) {
    if ($Clean -and (Test-Path $build)) { Remove-Item -Recurse -Force $build }
    $cmakeArgs = @(
        '-S', $src, '-B', $build, '-G', 'Ninja',
        "-DCMAKE_MAKE_PROGRAM=$Ninja",
        "-DCMAKE_TOOLCHAIN_FILE=$Toolchain",
        '-DANDROID_ABI=arm64-v8a',
        '-DCMAKE_C_FLAGS_RELEASE=-O3 -DNDEBUG -g0',
        '-DCMAKE_CXX_FLAGS_RELEASE=-O3 -DNDEBUG -g0',
        '-DCMAKE_SHARED_LINKER_FLAGS_RELEASE=-Wl,--strip-all',
        '-DANDROID_PLATFORM=android-29',
        '-DCMAKE_BUILD_TYPE=Release',
        "-DVDHS_TARGET_PACKAGE=$TargetPackage"
    )
    if ($NoStl) { $cmakeArgs += '-DANDROID_STL=none' }
    $cmakeCwd = $null
    if (-not (Test-AsciiPath (Get-Location).Path)) {
        $buildParent = Split-Path -Parent $build
        if ($buildParent -and (Test-AsciiPath $buildParent)) {
            New-Item -ItemType Directory -Force -Path $buildParent | Out-Null
            $cmakeCwd = $buildParent
        }
    }
    if ($cmakeCwd) { Push-Location -LiteralPath $cmakeCwd }
    try {
        & $Cmake @cmakeArgs | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "cmake configure failed for $src" }
        & $Cmake --build $build
        if ($LASTEXITCODE -ne 0) { throw "cmake build failed for $src" }
    } finally {
        if ($cmakeCwd) { Pop-Location }
    }
}

try {
    if ($IsCustomTarget) {
        $workBase = if (Test-AsciiPath $ModuleRoot) { Join-Path $ModuleRoot 'dist' } else { [IO.Path]::GetTempPath() }
        $WorkRoot = Join-Path $workBase ('.work-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Force -Path $WorkRoot | Out-Null

        $NativeBuild      = Join-Path $WorkRoot 'native-arm64'
        $ModBuild         = Join-Path $WorkRoot 'jni-arm64'
        $CapabilityBuild  = Join-Path $WorkRoot 'coldstart-arm64'
        $MixedNativeBuild = Join-Path $WorkRoot 'mixedvr-native-arm64'
        $MixedJavaBuild   = Join-Path $WorkRoot 'mixedvr-java-arm64'

        $CustomOutDir  = Join-Path $ModuleRoot "dist/custom/$TargetPackage"
        $StageRoot     = if ($Pack) { Join-Path $WorkRoot 'stage' } else { Join-Path $CustomOutDir 'module' }
        if (Test-Path -LiteralPath $StageRoot) { Remove-Item -LiteralPath $StageRoot -Recurse -Force }
        $OutCapability = Join-Path $StageRoot 'capability'
        $OutBin        = Join-Path $StageRoot 'bin'
        $OutZygisk     = Join-Path $StageRoot 'zygisk'
        $OutPayload    = Join-Path $StageRoot 'payload'
    } else {
        $NativeBuild      = Join-Path $NativeSrc 'build-arm64'
        $ModBuild         = Join-Path $ModSrc 'build-arm64'
        $CapabilityBuild  = Join-Path $CapabilitySrc 'build-arm64'
        $MixedNativeBuild = Join-Path $MixedVRSource 'build-arm64'
        $MixedJavaBuild   = Join-Path $MixedVRSource 'build-arm64'

        $StageRoot     = $ModuleRoot
        $OutCapability = Join-Path $ModuleRoot 'capability'
        $OutBin        = Join-Path $ModuleRoot 'bin'
        $OutZygisk     = Join-Path $ModuleRoot 'zygisk'
        $OutPayload    = Join-Path $ModuleRoot 'payload'
    }

    if ($IsCustomTarget) {
        Write-Host "== Custom target package: $TargetPackage (unverified; official support is limited to $DefaultTargetPackage) ==" -ForegroundColor Yellow
    }

    Write-Host '== 1/4 VdHsMod.dll =='
    $harmonyArg = if ($Harmony) { '-p:VdHsHarmony=true' } else { '-p:VdHsHarmony=false' }
    & $Dotnet build $VdhsProj -c Release $harmonyArg -v q
    if ($LASTEXITCODE -ne 0) { throw 'VdHsMod build failed' }
    if ($Harmony) { & $Dotnet build $VdhsProj -c Release $harmonyArg -v q --no-incremental | Out-Null }

    Write-Host '== 2/4 libvdhs.so (native payload) =='
    Build-CMake $NativeSrc $NativeBuild

    Write-Host '== 3/4 arm64-v8a.so (Zygisk module) =='
    Build-CMake $ModSrc $ModBuild -NoStl
    & (Join-Path $CapabilitySrc 'build.ps1') -SdkRoot $SdkRoot -TargetPackage $TargetPackage -OutputPath $CapabilityBuild
    Build-CMake $MixedVRSource $MixedNativeBuild
    & (Join-Path $MixedVRSource 'build-java.ps1') -SdkRoot $SdkRoot -OutputPath $MixedJavaBuild

    Write-Host '== 4/4 stage module tree =='
    New-Item -ItemType Directory -Force -Path $OutZygisk, $OutPayload, $OutCapability, $OutBin | Out-Null

    if ($IsCustomTarget) {
        foreach ($cfg in 'backend.txt', 'mode.txt', 'ui_zh.txt') {
            $srcCfg = Join-Path $ModuleRoot "payload/$cfg"
            if (Test-Path -LiteralPath $srcCfg -PathType Leaf) {
                Copy-Item -LiteralPath $srcCfg -Destination (Join-Path $OutPayload $cfg) -Force
            }
        }
    }

    Copy-Item (Join-Path $ModBuild 'arm64-v8a.so')                  (Join-Path $OutZygisk 'arm64-v8a.so') -Force
    Copy-Item (Join-Path $CapabilityBuild 'dex/classes.dex')       (Join-Path $OutCapability 'classes.dex') -Force
    Copy-Item (Join-Path $CapabilityBuild 'control.jar')           (Join-Path $OutCapability 'control.jar') -Force
    Copy-Item (Join-Path $NativeBuild 'libvdhs.so')                (Join-Path $OutPayload 'libvdhs.so') -Force
    Copy-Item (Join-Path $NativeBuild 'libvdhs_shell.so')          (Join-Path $OutPayload 'libvdhs_shell.so') -Force
    Copy-Item (Join-Path $ReleaseDir 'VdHsMod.dll')                (Join-Path $OutPayload 'VdHsMod.dll') -Force
    Copy-Item -LiteralPath $HandMesh -Destination (Join-Path $OutPayload 'hand_mesh_fb.bin') -Force
    Copy-Item -LiteralPath (Join-Path $MixedNativeBuild 'vdhs-mixedvrd')       -Destination $OutBin -Force
    Copy-Item -LiteralPath (Join-Path $MixedJavaBuild 'tracking-control.jar')  -Destination $OutBin -Force

    if ($Harmony) {
        $net35 = Join-Path $env:USERPROFILE '.nuget\packages\lib.harmony\2.3.5\lib\net35\0Harmony.dll'
        if (-not (Test-Path $net35)) { throw "Harmony package not restored: $net35 (run the -Harmony build once online)" }
        Copy-Item $net35 (Join-Path $OutPayload '0Harmony.dll') -Force
        Write-Host "  staged 0Harmony.dll (net35)"
    } else {
        Remove-Item (Join-Path $OutPayload '0Harmony.dll') -ErrorAction SilentlyContinue
    }

    if ($RedirectArtifact) {
        if (-not (Test-Path $RedirectArtifact)) { throw "redirect artifact not found: $RedirectArtifact" }
        Copy-Item $RedirectArtifact (Join-Path $OutPayload 'Xenko.OpenXR.patched.dll') -Force
        Write-Host "  staged Xenko.OpenXR.patched.dll"
    } else {
        $redirect = Join-Path $OutPayload 'Xenko.OpenXR.patched.dll'
        if (Test-Path -LiteralPath $redirect) { Remove-Item -LiteralPath $redirect -Force }
    }

    # Enforce runtime memory-staging payload limits before reporting success or packing.
    $MaxPayloadFileBytes  = 16 * 1024 * 1024
    $MaxTotalPayloadBytes = 32 * 1024 * 1024
    $NonEmptyPayloads = @('libvdhs.so', 'libvdhs_shell.so', 'VdHsMod.dll', 'hand_mesh_fb.bin')
    foreach ($req in $NonEmptyPayloads) {
        $p = Join-Path $OutPayload $req
        if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "missing required payload: $req" }
        $len = (Get-Item -LiteralPath $p).Length
        if ($len -le 0) { throw "payload/$req is empty ($len bytes)" }
    }
    $vdPayloads = @('libvdhs.so', 'VdHsMod.dll', 'ui_zh.txt', 'Xenko.OpenXR.patched.dll', '0Harmony.dll', 'backend.txt', 'mode.txt', 'hand_mesh_fb.bin')
    $vdTotalBytes = [int64]0
    foreach ($file in (Get-ChildItem -LiteralPath $OutPayload -File)) {
        if ($file.Length -gt $MaxPayloadFileBytes) {
            throw "payload/$($file.Name) exceeds per-file loader limit ($($file.Length) > $MaxPayloadFileBytes bytes)"
        }
        if ($vdPayloads -contains $file.Name) {
            $vdTotalBytes += $file.Length
        }
    }
    if ($vdTotalBytes -gt $MaxTotalPayloadBytes) {
        throw "VD payloads exceed per-launch loader budget ($vdTotalBytes > $MaxTotalPayloadBytes bytes)"
    }

    if ($IsCustomTarget) {
        foreach ($f in 'module.prop', 'customize.sh', 'post-fs-data.sh', 'service.sh', 'coldstart.sh', 'mixedvr.sh', 'uninstall.sh') {
            Copy-Item (Join-Path $ModuleRoot $f) $StageRoot -Force
        }
        Update-CustomModuleMetadata -StageDir $StageRoot -PackageName $TargetPackage
    }

    Write-Host 'staged:'
    Get-ChildItem -Recurse $OutZygisk, $OutPayload -File |
        ForEach-Object { '{0,10}  {1}' -f $_.Length, ($_.FullName.Substring($StageRoot.Length + 1)) }

    if ($Pack) {
        if ($IsCustomTarget) {
            New-Item -ItemType Directory -Force -Path $CustomOutDir | Out-Null
            $zip = Join-Path $CustomOutDir 'vdhs_zygisk.zip'
            Remove-Item -LiteralPath $zip -ErrorAction SilentlyContinue
            & (Join-Path $RepoRoot 'tools/pack-module.ps1') -StagePath $StageRoot -ZipPath $zip
            Copy-Item -LiteralPath (Join-Path $RepoRoot 'tools/install-vd-picoenhance.ps1') -Destination (Join-Path $CustomOutDir 'install-vd-picoenhance.ps1') -Force
            Copy-Item -LiteralPath $HandMesh -Destination (Join-Path $CustomOutDir 'hand_mesh_fb.bin') -Force
            Write-Host "packed (custom target $TargetPackage): $zip"
            Write-Host "Install headset-only with: pwsh -File `"$(Join-Path $CustomOutDir 'install-vd-picoenhance.ps1')`" -HeadsetOnly"
        } else {
            $dist = Join-Path $ModuleRoot 'dist'
            New-Item -ItemType Directory -Force -Path $dist | Out-Null
            $zip = Join-Path $dist 'vdhs_zygisk.zip'
            Remove-Item $zip -ErrorAction SilentlyContinue
            # The Magisk zip root holds module.prop, the scripts, zygisk/ and payload/.
            $stage = Join-Path $dist 'stage'
            if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
            New-Item -ItemType Directory -Force -Path $stage | Out-Null
            foreach ($f in 'module.prop', 'customize.sh', 'post-fs-data.sh', 'service.sh', 'coldstart.sh', 'mixedvr.sh', 'uninstall.sh') {
                Copy-Item (Join-Path $ModuleRoot $f) $stage -Force
            }
            Copy-Item $OutZygisk (Join-Path $stage 'zygisk') -Recurse -Force
            Copy-Item $OutPayload (Join-Path $stage 'payload') -Recurse -Force
            Copy-Item $OutCapability (Join-Path $stage 'capability') -Recurse -Force
            Copy-Item $OutBin (Join-Path $stage 'bin') -Recurse -Force
            & (Join-Path $RepoRoot 'tools/pack-module.ps1') -StagePath $stage -ZipPath $zip
            Remove-Item -Recurse -Force $stage
            Write-Host "packed: $zip"
        }
    } elseif ($IsCustomTarget) {
        Write-Host "staged custom module tree: $StageRoot (pass -Pack to build vdhs_zygisk.zip)"
    }
} finally {
    if ($WorkRoot -and (Test-Path -LiteralPath $WorkRoot)) {
        Remove-Item -LiteralPath $WorkRoot -Recurse -Force
    }
}
