# Owned bundle, ADB and elevation fixtures only; never touches a real installation.
param([Parameter(Mandatory=$true)][string]$InstallerPath)
$ErrorActionPreference='Stop'
function Assert([bool]$Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
function Rejects([scriptblock]$Operation,[string]$Pattern) {
    $errorRecord=$null
    try { & $Operation } catch { $errorRecord=$_ }
    Assert ($null -ne $errorRecord -and $errorRecord.Exception.Message -match $Pattern) "Unexpected failure: $errorRecord"
}
$work=Join-Path ([IO.Path]::GetTempPath()) ('opencode/vd-unified-'+[Guid]::NewGuid().ToString('N'))
$bundle=Join-Path $work 'bundle with spaces'
New-Item -ItemType Directory -Path (Join-Path $bundle 'pc') | Out-Null
$installer=Join-Path $bundle 'install-vd-picoenhance.ps1'
Copy-Item -LiteralPath $InstallerPath -Destination $installer
$saved=$env:VD_UNIFIED_FIXTURE
$savedLocal=$env:LOCALAPPDATA
$env:LOCALAPPDATA=Join-Path $work 'profile'
$env:VD_UNIFIED_FIXTURE=$work
$utf8=[Text.UTF8Encoding]::new($false)
$log=Join-Path $work 'calls.txt'
function Calls { if (Test-Path -LiteralPath $log) { return [IO.File]::ReadAllText($log) }; return '' }
function Clear-Calls { [IO.File]::WriteAllText($log,'') }
$fixture=@{Running=$false}
function Get-Process { param([string]$Name,[string]$ErrorAction) if ($fixture.Running) { [pscustomobject]@{ProcessName='vrserver'} } }
function Start-Process {
    param([string]$FilePath,[string[]]$ArgumentList,[string]$Verb,[switch]$Wait,[switch]$PassThru)
    Assert ($Verb -eq 'RunAs' -and $Wait -and $PassThru) 'PC elevation did not wait for completion.'
    Assert ($FilePath -match 'powershell\.exe$') 'Unexpected elevated executable.'
    $index=[Array]::IndexOf($ArgumentList,'-Action')
    $operation=$ArgumentList[$index+1]
    [IO.File]::AppendAllText($log,"pc $operation`n")
    [pscustomobject]@{ExitCode= $(if (Test-Path -LiteralPath (Join-Path $work 'fail-pc')) { 1 } else { 0 })}
}
$adb=Join-Path $work 'adb.ps1'
$adbSource=@'
[IO.File]::AppendAllText((Join-Path $env:VD_UNIFIED_FIXTURE 'calls.txt'),('adb '+($args -join ' ')+"`n"))
$global:LASTEXITCODE=0
if ($args[0] -eq 'devices') { 'List of devices attached'; 'FIXTURE-HEADSET device'; return }
if ($args[-1] -eq 'su -c id') { 'uid=0(root)'; return }
if ($args[-1] -match 'magisk --install-module') { 'Done'; return }
'fixture ok'
'@
[IO.File]::WriteAllText($adb,$adbSource,$utf8)
$pcSource=@'
param([string]$Action,[string]$DriverPath,[string]$PackagePath)
[IO.File]::AppendAllText((Join-Path $env:VD_UNIFIED_FIXTURE 'calls.txt'),"pc $Action`n")
if ($Action -eq 'Status') { [pscustomobject]@{official= -not (Test-Path (Join-Path $env:VD_UNIFIED_FIXTURE 'unsupported'));owned_patch=$false}; return }
if (Test-Path (Join-Path $env:VD_UNIFIED_FIXTURE 'fail-pc')) { throw 'PC fixture install failed' }
'@
[IO.File]::WriteAllText((Join-Path $bundle 'pc/install.ps1'),$pcSource,$utf8)
foreach ($name in @('vdhs_zygisk.zip','hand_mesh_fb.bin','pc/vd-picoenhance.pe','pc/capsule.json','driver.dll')) {
    [IO.File]::WriteAllText((Join-Path $bundle $name),'owned fixture')
}
$driver=Join-Path $bundle 'driver.dll'
try {
    $actions = (Get-Command $installer).Parameters['Action'].Attributes |
        Where-Object { $_ -is [Management.Automation.ValidateSetAttribute] }
    Assert (($actions.ValidValues -join ',') -ceq 'Install,Status,Uninstall') 'Unexpected installer actions.'
    & $installer -Adb $adb -DriverPath $driver
    $calls=Calls
    Assert ($calls.Contains('pc Install') -and $calls.IndexOf('pc Install') -lt $calls.IndexOf('magisk --install-module')) 'PC install did not precede module changes.'
    Assert ($calls -match 'push .*vdhs_zygisk.zip' -and $calls -match 'push .*hand_mesh_fb.bin') 'Module or mesh was not pushed.'
    Assert ($calls -match 'echo 2 > \$d/payload/mode.txt' -and $calls -match '\[ 0 -eq 1 \]') 'Default mode or mesh preservation changed.'
    Assert ([regex]::Matches($calls,'adb -s FIXTURE-HEADSET reboot').Count -eq 1) 'Expected one final reboot.'
    Write-Host 'PASS: base installs battery/module/mesh without optional input control.'
    Clear-Calls
    $status = & $installer -Action Status -DriverPath $driver 6>&1
    Assert ((Calls).Trim() -eq 'pc Status' -and "$status" -notmatch 'PicoIndexBridge') 'Fresh status was not PC-only.'

    $legacy = New-Item -ItemType Directory -Path (Join-Path $env:LOCALAPPDATA 'PicoMixedVR') -Force
    $receipt = Join-Path $legacy.FullName 'installation.json'
    [IO.File]::WriteAllText($receipt,'incomplete legacy receipt')
    Clear-Calls
    $status = & $installer -Action Status -DriverPath $driver 6>&1
    Assert ((Calls).Trim() -eq 'pc Status' -and "$status" -match 'PicoIndexBridge') 'Status missed the legacy migration note.'

    Clear-Calls
    & $installer -Adb $adb -DriverPath $driver -MeshPath (Join-Path $bundle 'hand_mesh_fb.bin') -NoReboot
    Assert ((Calls) -match '\[ 1 -eq 1 \]' -and (Calls) -notmatch 'reboot') 'Explicit mesh replacement or -NoReboot failed.'

    Clear-Calls
    $fixture.Running=$true
    Rejects { & $installer -Adb $adb -DriverPath $driver } 'Exit SteamVR'
    Assert ((Calls) -eq '') 'Running-runtime refusal touched ADB or installed files.'
    $fixture.Running=$false
    [IO.File]::WriteAllText((Join-Path $work 'unsupported'),'')
    Rejects { & $installer -Adb $adb -DriverPath $driver } 'Unsupported VD'
    Assert ((Calls) -notmatch 'adb |pc Install') 'Unsupported driver led to device changes.'
    Remove-Item -LiteralPath (Join-Path $work 'unsupported')

    Clear-Calls
    [IO.File]::WriteAllText((Join-Path $work 'fail-pc'),'')
    Rejects { & $installer -Adb $adb -DriverPath $driver } 'PC .*failed'
    Assert ((Calls) -notmatch 'magisk --install-module|adb -s FIXTURE-HEADSET push|reboot') 'Failed PC install changed the headset.'
    Remove-Item -LiteralPath (Join-Path $work 'fail-pc')
    Write-Host 'PASS: PC preflight and install failures stop the flow.'

    Clear-Calls
    & $installer -Adb $adb -Mode 1 -NoReboot
    Assert ((Calls) -match 'echo 1 > \$d/payload/mode.txt' -and (Calls) -notmatch 'pc |reboot') 'Injection-only mode changed PC or rebooted.'
    Clear-Calls
    & $installer -Adb $adb -HeadsetOnly -NoReboot
    Assert ((Calls) -match 'magisk --install-module' -and (Calls) -notmatch 'pc |reboot') 'Headset-only installation touched the PC or rebooted.'
    Clear-Calls
    $result = & $installer -Action Uninstall -Adb $adb -DriverPath $driver 6>&1
    $calls=Calls
    Assert ($calls -match 'pc Uninstall' -and $calls.IndexOf('pc Uninstall') -lt $calls.IndexOf('/vdhs_zygisk/remove')) 'PC restore did not precede headset removal.'
    Assert ($calls -match '/vdhs_zygisk/remove' -and $calls -match 'adb -s FIXTURE-HEADSET reboot') 'Headset uninstall/reboot was not requested.'
    Assert ("$result" -match 'PicoIndexBridge' -and [IO.File]::ReadAllText($receipt) -ceq 'incomplete legacy receipt') 'Uninstall failed to report or preserve the legacy installation.'
    Write-Host "All unified installer fixture checks passed on PowerShell $($PSVersionTable.PSVersion)."
} finally {
    $env:VD_UNIFIED_FIXTURE=$saved
    $env:LOCALAPPDATA=$savedLocal
    Remove-Item -LiteralPath $work -Recurse -Force
}
