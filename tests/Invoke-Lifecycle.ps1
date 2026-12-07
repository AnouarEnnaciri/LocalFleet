<#
.SYNOPSIS
    REAL integration test: drives localfleet.ps1 against VirtualBox (no mocks).
.DESCRIPTION
    Uses only disposable VMs created by this script (lf-test-01, foreign-test-01)
    and removes them at the end. The test VM is created with -NoInstall, so the run
    takes a few minutes; the Ubuntu installation is checked by Invoke-GuestCheck.ps1.
    Prints PASS/FAIL per check and exits 1 if any check failed.
#>
param([string]$IsoPath = 'C:\ISO\ubuntu-24.04.5-live-server-amd64.iso')

$ErrorActionPreference = 'Stop'
$cli = Join-Path $PSScriptRoot '..\localfleet.ps1'
$vbox = Join-Path $env:VBOX_MSI_INSTALL_PATH 'VBoxManage.exe'
$vm = 'lf-test-01'
$foreign = 'foreign-test-01'
$results = New-Object System.Collections.ArrayList

function Invoke-Cli {
    param([string[]]$CliArgs)
    Write-Host "`n>>> localfleet.ps1 $($CliArgs -join ' ')" -ForegroundColor Cyan
    # -NonInteractive: a confirmation prompt cannot be answered, so it must fail safely.
    & powershell.exe -NoProfile -NonInteractive -File $cli @CliArgs | Out-Host
    return $LASTEXITCODE
}
function VBox { param([string[]]$A) $ErrorActionPreference = 'Continue'; @(& $vbox @A 2>&1 | ForEach-Object { "$_" }) }
function Test-Registered { param([string]$Name) [bool]((VBox @('list', 'vms')) -match "^`"$Name`" ") }
function Get-Info { param([string]$Name)
    $h = @{}; foreach ($l in (VBox @('showvminfo', $Name, '--machinereadable'))) { if ($l -match '^"?([^"=]+)"?="?(.*?)"?$') { $h[$Matches[1]] = $Matches[2] } }; $h }
function Check {
    param([string]$Label, [bool]$Condition)
    $status = if ($Condition) { 'PASS' } else { 'FAIL' }
    [void]$results.Add([pscustomobject]@{ Result = $status; Check = $Label })
    Write-Host "[$status] $Label" -ForegroundColor $(if ($Condition) { 'Green' } else { 'Red' })
}

# Start from a clean state (only our own disposable names).
foreach ($n in $vm, $foreign) {
    if (Test-Registered $n) { throw "Disposable VM '$n' already exists. Remove it before running the test." }
}

Write-Host '=== 1. Input validation ===' -ForegroundColor Yellow
Check 'invalid name rejected'      ((Invoke-Cli @('create', '-Name', 'Bad_Name', '-NoInstall')) -eq 1)
Check 'too many CPUs rejected'     ((Invoke-Cli @('create', '-Name', $vm, '-Cpus', '16', '-NoInstall')) -eq 1)
Check 'too much RAM rejected'      ((Invoke-Cli @('create', '-Name', $vm, '-MemoryMB', '65536', '-NoInstall')) -eq 1)
Check 'oversized disk rejected'    ((Invoke-Cli @('create', '-Name', $vm, '-DiskGB', '500', '-NoInstall')) -eq 1)
Check 'missing ISO rejected'       ((Invoke-Cli @('create', '-Name', $vm, '-IsoPath', 'C:\ISO\missing.iso', '-NoInstall')) -eq 1)
Check 'no VM left behind by rejected inputs' (-not (Test-Registered $vm))

Write-Host '=== 2. Failure during provisioning is rolled back ===' -ForegroundColor Yellow
$fakeIso = Join-Path $env:TEMP 'localfleet-not-an-image.iso'
Set-Content -Path $fakeIso -Value 'this is not an ISO image'
Check 'create with a corrupt ISO fails' ((Invoke-Cli @('create', '-Name', $vm, '-Cpus', '1', '-MemoryMB', '1024', '-DiskGB', '10', '-IsoPath', $fakeIso, '-NoInstall')) -eq 1)
Check 'half-built VM was rolled back (not registered)' (-not (Test-Registered $vm))
Remove-Item $fakeIso

Write-Host '=== 3. Provisioning ===' -ForegroundColor Yellow
Check 'create succeeds' ((Invoke-Cli @('create', '-Name', $vm, '-Cpus', '1', '-MemoryMB', '1024', '-DiskGB', '10', '-IsoPath', $IsoPath, '-NoInstall')) -eq 0)
$info = Get-Info $vm
Check 'CPU = 1'                 ($info['cpus'] -eq '1')
Check 'RAM = 1024 MB'           ($info['memory'] -eq '1024')
Check 'NIC1 = NAT'              ($info['nic1'] -eq 'nat')
Check 'SSH forward on 127.0.0.1' ([bool]($info['Forwarding(0)'] -match '^ssh,tcp,127\.0\.0\.1,\d+,,22$'))
Check 'disk attached (SATA 0)'  ($info['SATA-0-0'] -like '*\lf-test-01.vdi')
Check 'ISO attached (SATA 1)'   ($info['SATA-1-0'] -like ('*\' + (Split-Path $IsoPath -Leaf)))
Check 'boot order dvd, disk'    ($info['boot1'] -eq 'dvd' -and $info['boot2'] -eq 'disk')
Check 'in group /LocalFleet'    ($info['groups'] -eq '/LocalFleet')
Check 'ownership marker set'    ((VBox @('getextradata', $vm, 'LocalFleet/Managed')) -join '' -match 'Value: true')
Check 'state marker = ready'    ((VBox @('getextradata', $vm, 'LocalFleet/State')) -join '' -match 'Value: ready')

Write-Host '=== 4. Duplicate detection / repeated execution ===' -ForegroundColor Yellow
$uuid = $info['UUID']
Check 'repeated create succeeds (no-op)' ((Invoke-Cli @('create', '-Name', $vm, '-Cpus', '1', '-MemoryMB', '1024', '-DiskGB', '10', '-IsoPath', $IsoPath, '-NoInstall')) -eq 0)
Check 'repeated create with other values is a no-op' ((Invoke-Cli @('create', '-Name', $vm, '-Cpus', '2', '-MemoryMB', '2048', '-DiskGB', '10', '-IsoPath', $IsoPath, '-NoInstall')) -eq 0)
$info = Get-Info $vm
Check 'same VM (UUID unchanged), settings unchanged' ($info['UUID'] -eq $uuid -and $info['cpus'] -eq '1' -and $info['memory'] -eq '1024')
Check 'status succeeds' ((Invoke-Cli @('status')) -eq 0)

Write-Host '=== 5. Foreign VM protection ===' -ForegroundColor Yellow
VBox @('createvm', '--name', $foreign, '--register') | Out-Null
Check 'foreign VM registered (test fixture)' (Test-Registered $foreign)
Check 'destroy refuses foreign VM' ((Invoke-Cli @('destroy', '-Name', $foreign, '-Force')) -eq 1)
Check 'start refuses foreign VM'   ((Invoke-Cli @('start', '-Name', $foreign)) -eq 1)
Check 'stop refuses foreign VM'    ((Invoke-Cli @('stop', '-Name', $foreign)) -eq 1)
Check 'create refuses foreign name' ((Invoke-Cli @('create', '-Name', $foreign, '-Cpus', '1', '-MemoryMB', '1024', '-DiskGB', '10', '-IsoPath', $IsoPath, '-NoInstall')) -eq 1)
Check 'foreign VM still exists'    (Test-Registered $foreign)
VBox @('unregistervm', $foreign, '--delete') | Out-Null
Check 'destroy of a missing VM fails' ((Invoke-Cli @('destroy', '-Name', 'ghost-vm-01', '-Force')) -eq 1)

Write-Host '=== 6. Incomplete VM handling ===' -ForegroundColor Yellow
VBox @('setextradata', $vm, 'LocalFleet/State', 'installing') | Out-Null   # as if the install was interrupted
Check 'start refuses incomplete VM'  ((Invoke-Cli @('start', '-Name', $vm)) -eq 1)
Check 'create refuses incomplete VM' ((Invoke-Cli @('create', '-Name', $vm, '-Cpus', '1', '-MemoryMB', '1024', '-DiskGB', '10', '-IsoPath', $IsoPath, '-NoInstall')) -eq 1)
Check 'status reports it'            ((Invoke-Cli @('status', '-Name', $vm)) -eq 0)
VBox @('setextradata', $vm, 'LocalFleet/State', 'ready') | Out-Null

Write-Host '=== 7. Start / stop ===' -ForegroundColor Yellow
$freeMB = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory).AvailableMBytes
if ($freeMB -ge 1024) {
    Check 'start succeeds'          ((Invoke-Cli @('start', '-Name', $vm)) -eq 0)
    Check 'VM is running'           ((Get-Info $vm)['VMState'] -eq 'running')
    Check 'second start is a no-op' ((Invoke-Cli @('start', '-Name', $vm)) -eq 0)
    Check 'destroy refuses without confirmation (non-interactive input)' ((Invoke-Cli @('destroy', '-Name', $vm)) -ne 0 -and (Test-Registered $vm))
    Check 'stop -Force succeeds'    ((Invoke-Cli @('stop', '-Name', $vm, '-Force')) -eq 0)
    Start-Sleep -Seconds 3
    Check 'VM is powered off'       ((Get-Info $vm)['VMState'] -eq 'poweroff')
}
else {
    Write-Host "Host has only $freeMB MB available: verifying the boot is refused." -ForegroundColor Yellow
    Check 'start refused for lack of RAM' ((Invoke-Cli @('start', '-Name', $vm)) -eq 1)
}
Check 'stop of a stopped VM is a no-op' ((Invoke-Cli @('stop', '-Name', $vm)) -eq 0)

Write-Host '=== 8. Destroy and recreate ===' -ForegroundColor Yellow
$vmDir = Split-Path (Get-Info $vm)['CfgFile'].Replace('\\', '\') -Parent
Check 'destroy -Force succeeds' ((Invoke-Cli @('destroy', '-Name', $vm, '-Force')) -eq 0)
Check 'VM unregistered'         (-not (Test-Registered $vm))
Check 'VM folder and disk removed' (-not (Test-Path $vmDir))
Check 'ISO file kept'           (Test-Path $IsoPath)
Check 'recreate succeeds'       ((Invoke-Cli @('create', '-Name', $vm, '-Cpus', '1', '-MemoryMB', '1024', '-DiskGB', '10', '-IsoPath', $IsoPath, '-NoInstall')) -eq 0)
Check 'recreated VM registered' (Test-Registered $vm)
Check 'cleanup destroy succeeds' ((Invoke-Cli @('destroy', '-Name', $vm, '-Force')) -eq 0)

$failed = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host "`n=== Summary: $($results.Count - $failed) passed, $failed failed ===" -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
$results | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
exit $(if ($failed) { 1 } else { 0 })
