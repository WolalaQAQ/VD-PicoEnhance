param([Parameter(Mandatory=$true)][string]$BundlePath)
$ErrorActionPreference='Stop'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
function Assert([bool]$Condition,[string]$Text) { if (-not $Condition) { throw $Text } }
function Read-Entry($Entry) {
    $memory=New-Object IO.MemoryStream
    $stream=$Entry.Open()
    try { $stream.CopyTo($memory); return ,$memory.ToArray() } finally { $stream.Dispose(); $memory.Dispose() }
}
$archive=[IO.Compression.ZipFile]::OpenRead([IO.Path]::GetFullPath($BundlePath))
try {
    $entries=@{}
    foreach ($entry in $archive.Entries) {
        $name=$entry.FullName
        Assert ($name -notmatch '\\|^/|\.\./|^[A-Za-z]:') "Invalid ZIP path: $name"
        Assert ($name -notmatch '(?i)driver_VirtualDesktop\.dll|(^|/)(work|case|evidence|\.local|reference|\.git|build)/|(^|/)(headset\.token|pairing\.json|phase\.txt|connection\.txt)$') "Non-distributable file: $name"
        Assert ($name -notmatch '(?i)(^|/)(knuckles|driver_picomixedvr|pico_mixedvr_standalone)(/|\.|$)|PicoHand-Knuckles\.zip') "Retired component in release: $name"
        if ($name.EndsWith('/')) { continue }
        Assert (-not $entries.ContainsKey($name)) "Duplicate ZIP entry: $name"
        $entries[$name]=$entry
    }
    foreach ($name in @('vdhs_zygisk.zip','install-vd-picoenhance.ps1','hand_mesh_fb.bin','LICENSE','THIRD_PARTY_NOTICES.md',
                        'README.md','README_zh.md','CHANGELOG.md','CHANGELOG_zh.md','RELEASE_NOTES.md','SHA256SUMS.txt',
                        'config/hand_gesture.example.txt','assets/mesh/README.md','assets/mesh/README_zh.md','docs/ARCHITECTURE.md','docs/ARCHITECTURE_zh.md',
                        'docs/PC-SETUP.md','docs/PC-SETUP_zh.md',
                        'pc/vd-picoenhance.pe','pc/capsule.json','pc/NativePatch.cs','pc/install.ps1','pc/OPENVR-LICENSE.txt')) {
        Assert ($entries.ContainsKey($name)) "Missing release entry: $name"
    }
    Assert (-not $entries.ContainsKey('pc/mixedvr.ps1')) 'Archived VD-stream manager was included as a release entrypoint.'
    $checksums=[Text.Encoding]::UTF8.GetString((Read-Entry $entries['SHA256SUMS.txt']))
    Assert (-not $checksums.Contains("`r")) 'Checksums must use LF.'
    $checked=@{}
    foreach ($line in $checksums.Trim().Split("`n")) {
        Assert ($line -match '^([a-f0-9]{64})  (.+)$') 'Invalid checksum line.'
        $digest=$Matches[1]; $name=$Matches[2]
        Assert ($entries.ContainsKey($name)) "Checksum has no ZIP entry: $name"
        $sha=[Security.Cryptography.SHA256]::Create()
        try { $actual=[BitConverter]::ToString($sha.ComputeHash((Read-Entry $entries[$name]))).Replace('-','').ToLowerInvariant() } finally { $sha.Dispose() }
        Assert ($actual -eq $digest) "Content hash mismatch: $name"
        Assert (-not $checked.ContainsKey($name) -and $name -ne 'SHA256SUMS.txt') "Unexpected duplicate or self checksum: $name"
        $checked[$name]=$true
    }
    Assert ($checked.Count -eq $entries.Count-1) 'Checksum coverage is incomplete.'
    $metadata=[Text.Encoding]::UTF8.GetString((Read-Entry $entries['pc/capsule.json'])) | ConvertFrom-Json
    Assert ($metadata.format -eq 'vd-picoenhance-native-v1') 'Wrong capsule format.'
    Assert ($metadata.kind -eq 'battery-only-v1') 'Base capsule is not battery-only.'
    foreach ($encoding in @([Text.Encoding]::ASCII,[Text.Encoding]::Unicode)) {
        $text=$encoding.GetString((Read-Entry $entries['pc/vd-picoenhance.pe']))
        Assert ($text -notmatch '(?i)[A-Z]:\\Users\\|mixedvr-vd-driver-20261020') 'Local path leaked into PC capsule.'
    }
    $moduleBytes=Read-Entry $entries['vdhs_zygisk.zip']
    $memory=New-Object IO.MemoryStream -ArgumentList (,$moduleBytes)
    $module=New-Object IO.Compression.ZipArchive -ArgumentList $memory,([IO.Compression.ZipArchiveMode]::Read)
    try {
        foreach ($name in @('module.prop','customize.sh','post-fs-data.sh','service.sh','coldstart.sh','uninstall.sh','mixedvr.sh',
                            'capability/classes.dex','capability/control.jar','bin/vdhs-mixedvrd','bin/tracking-control.jar','zygisk/arm64-v8a.so',
                            'payload/libvdhs.so','payload/libvdhs_shell.so','payload/VdHsMod.dll','payload/backend.txt','payload/mode.txt',
                            'payload/ui_zh.txt','payload/hand_mesh_fb.bin')) {
            Assert ($null -ne $module.GetEntry($name)) "Missing headset entry: $name"
        }
        $baseProps=[Text.Encoding]::UTF8.GetString((Read-Entry $module.GetEntry('module.prop')))
        Assert ($baseProps -cmatch '(?m)^id=vdhs_zygisk\r?$') 'Wrong headset module.'
        $version=[regex]::Match($baseProps,'(?m)^version=([^\r\n]+)').Groups[1].Value
        Assert ([IO.Path]::GetFileName($BundlePath) -ceq "VD-PicoEnhance-v$version.zip") 'Module version differs from bundle name.'
        foreach ($entry in $module.Entries) { Assert ($entry.FullName -notmatch '(^|/)(token|enabled|requested|baseline|pid|ready|inflight)$') 'Runtime companion state was packaged.' }
        $helperText=[Text.Encoding]::ASCII.GetString((Read-Entry $module.GetEntry('bin/vdhs-mixedvrd')))
        Assert ($helperText -notmatch '(?i)[A-Z]:[/\\]+Users[/\\]+|mixedvr-vd-driver-20261020|headset-reuse/source') 'Build-machine path leaked into headset helper.'
    } finally { $module.Dispose(); $memory.Dispose() }
    Write-Host "PASS: base release layout, $($checked.Count) content hashes, battery capsule and headset module."
} finally { $archive.Dispose() }
