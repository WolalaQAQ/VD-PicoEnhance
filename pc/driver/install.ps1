#Requires -Version 5.1
param(
    [ValidateSet('Install','Uninstall','Status')][string]$Action = 'Status',
    [string]$DriverPath = (Join-Path $env:ProgramFiles 'Virtual Desktop Streamer/OpenVRDriver/bin/win64/driver_VirtualDesktop.dll'),
    [string]$PackagePath = $PSScriptRoot,
    [string]$LogPath
)
$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
function Write-Log([string]$Message) {
    Write-Host $Message
    if ($LogPath) {
        try { [IO.File]::AppendAllText($LogPath, $Message + "`n", $utf8) } catch {}
    }
}
try {
    if (-not ('VdPicoEnhance.NativePatch' -as [type])) { Add-Type -Path (Join-Path $PackagePath 'NativePatch.cs') }
    $DriverPath = [IO.Path]::GetFullPath($DriverPath)
    if (-not (Test-Path -LiteralPath $DriverPath -PathType Leaf)) {
        throw "VD Streamer driver not found at '$DriverPath'. Pass -DriverPath <path> if Virtual Desktop Streamer is installed elsewhere."
    }
    $receiptPath = $DriverPath + '.vd-picoenhance.json'
    $current = [IO.File]::ReadAllBytes($DriverPath)
    $currentHash = [VdPicoEnhance.NativePatch]::Hash($current)
    $receiptPresent = Test-Path -LiteralPath $receiptPath -PathType Leaf
    $receipt = $null
    $receiptInvalid = $false
    if ($receiptPresent) {
        try {
            $receipt = Get-Content -LiteralPath $receiptPath -Raw | ConvertFrom-Json
            if (-not $receipt -or -not $receipt.original_sha256 -or -not $receipt.patched_sha256 -or -not $receipt.previous_sha256) {
                $receiptInvalid = $true
                $receipt = $null
            }
        } catch {
            $receiptInvalid = $true
            $receipt = $null
        }
    }
    $owned = $receipt -and ($currentHash -eq $receipt.patched_sha256 -or $currentHash -eq $receipt.previous_sha256)
    $official = [VdPicoEnhance.NativePatch]::IsSupportedOriginal($currentHash)
    $originalHash = if ($official) { $currentHash } elseif ($owned) { $receipt.original_sha256 } else { $null }
    # Keep the old backup intact when Streamer replaces its driver during an update.
    $backupPath = $DriverPath + '.vd-picoenhance-original'
    if ($originalHash -eq [VdPicoEnhance.NativePatch]::CurrentOriginalSha256) { $backupPath += '-' + $originalHash }
    $backupPresent = Test-Path -LiteralPath $backupPath -PathType Leaf
    $backupValid = $false
    if ($backupPresent -and $originalHash -and [VdPicoEnhance.NativePatch]::IsSupportedOriginal($originalHash)) {
        try {
            $backupValid = ([VdPicoEnhance.NativePatch]::Hash([IO.File]::ReadAllBytes($backupPath)) -eq $originalHash)
        } catch { $backupValid = $false }
    }
    if ($Action -eq 'Status') {
        [pscustomobject]@{
            driver=$DriverPath
            official=$official
            owned_patch=[bool]$owned
            receipt_present=$receiptPresent
            receipt_invalid=$receiptInvalid
            sha256=$currentHash
            backup_present=$backupPresent
            backup_valid=$backupValid
        }
        return
    }
    if (Get-Process -Name vrserver -ErrorAction SilentlyContinue) { throw 'Exit SteamVR before changing its loaded VD driver. No files were changed.' }
    if ($receiptInvalid -and -not $official) { throw 'VD-PicoEnhance install receipt is damaged and the current driver is not an official VD driver. Reinstall or repair Virtual Desktop Streamer, then retry. No files were changed.' }
    if (-not $official -and -not $owned) { throw 'Unsupported or unrecognized modified VD driver. No files were changed.' }
    if (-not $official -and -not $backupPresent) { throw 'Original VD driver backup is missing. Reinstall or repair Virtual Desktop Streamer to restore it. No files were changed.' }
    $original = if ($official) { $current } else { [IO.File]::ReadAllBytes($backupPath) }
    if (-not [VdPicoEnhance.NativePatch]::IsSupportedOriginal($originalHash) -or [VdPicoEnhance.NativePatch]::Hash($original) -ne $originalHash) { throw 'Official backup does not match the supported VD driver. No files were changed.' }
    function Write-Atomic([string]$Path, [byte[]]$Bytes) {
        $temp = $Path + '.tmp-' + [Guid]::NewGuid().ToString('N')
        try {
            [IO.File]::WriteAllBytes($temp, $Bytes)
            if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
            else { [IO.File]::Move($temp, $Path) }
        } finally { if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force } }
    }
    if ($Action -eq 'Uninstall') {
        if (-not $official) { Write-Atomic $DriverPath $original }
        if (Test-Path -LiteralPath $receiptPath) { Remove-Item -LiteralPath $receiptPath -Force }
        $msg = if ($backupPresent) {
            'Restored official VD driver. Original backup retained.'
        } else {
            'Official VD driver verified; install receipt removed.'
        }
        Write-Log $msg
        return
    }
    $metadata = Get-Content -LiteralPath (Join-Path $PackagePath 'capsule.json') -Raw | ConvertFrom-Json
    $capsule = [IO.File]::ReadAllBytes((Join-Path $PackagePath 'vd-picoenhance.pe'))
    if ([VdPicoEnhance.NativePatch]::Hash($capsule) -ne $metadata.capsule_sha256 -or $metadata.original_sha256 -ne [VdPicoEnhance.NativePatch]::OriginalSha256 -or $metadata.current_original_sha256 -ne [VdPicoEnhance.NativePatch]::CurrentOriginalSha256) { throw 'PC capsule does not match its package metadata. No files were changed.' }
    if ($metadata.kind -ne 'battery-only-v1') { throw 'Expected the battery-only PC package.' }
    $patched = [VdPicoEnhance.NativePatch]::Apply($original, $capsule)
    $patchedHash = [VdPicoEnhance.NativePatch]::Hash($patched)
    if ($patchedHash -eq $currentHash) { Write-Log 'This PC patch is already installed.'; return }
    if ($backupPresent) {
        if ([VdPicoEnhance.NativePatch]::Hash([IO.File]::ReadAllBytes($backupPath)) -ne $originalHash) { throw 'Existing backup is different; it was not overwritten.' }
    } else { Write-Atomic $backupPath $original }
    # Save both transaction endpoints before replacing the DLL, so interruption
    # before or after the replace can be recovered by the same installer.
    $record = [ordered]@{ format='vd-picoenhance-driver-v1'; original_sha256=$originalHash; previous_sha256=$currentHash; patched_sha256=$patchedHash; capsule_sha256=$metadata.capsule_sha256 }
    Write-Atomic $receiptPath ($utf8.GetBytes(($record | ConvertTo-Json)))
    Write-Atomic $DriverPath $patched
    if ([VdPicoEnhance.NativePatch]::Hash([IO.File]::ReadAllBytes($DriverPath)) -ne $patchedHash) { throw 'Installed driver verification failed. Restore with -Action Uninstall.' }
    Write-Log 'Installed PICO controller battery patch.'
} catch {
    if ($LogPath) {
        try { [IO.File]::AppendAllText($LogPath, $_.Exception.Message + "`n", $utf8) } catch {}
    }
    throw
}
