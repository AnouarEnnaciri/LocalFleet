<#
.SYNOPSIS
    REAL guest check: boots an installed LocalFleet VM and inspects Ubuntu over SSH.
.DESCRIPTION
    Starts the VM (waiting for SSH), runs read-only commands inside the guest,
    then shuts it down cleanly. Prints PASS/FAIL per check, exits 1 on failure.
#>
param([string]$Name = 'lf-web-01')

$ErrorActionPreference = 'Stop'
$cli = Join-Path $PSScriptRoot '..\localfleet.ps1'
$results = New-Object System.Collections.ArrayList

function Invoke-Cli {
    param([string[]]$CliArgs)
    Write-Host "`n>>> localfleet.ps1 $($CliArgs -join ' ')" -ForegroundColor Cyan
    $out = @(& powershell.exe -NoProfile -NonInteractive -File $cli @CliArgs 2>&1 | ForEach-Object { "$_" })
    $out | Out-Host
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
}
function Check {
    param([string]$Label, [bool]$Condition)
    $status = if ($Condition) { 'PASS' } else { 'FAIL' }
    [void]$results.Add([pscustomobject]@{ Result = $status; Check = $Label })
    Write-Host "[$status] $Label" -ForegroundColor $(if ($Condition) { 'Green' } else { 'Red' })
}
function Guest { param([string]$Command) Invoke-Cli @('ssh', '-Name', $Name, '-Run', $Command) }

Check 'start -Wait succeeds (boot + SSH)' ((Invoke-Cli @('start', '-Name', $Name, '-Wait')).Code -eq 0)

$r = Guest 'cat /etc/os-release'
Check 'guest runs Ubuntu 24.04 LTS'    ($r.Code -eq 0 -and $r.Text -match 'VERSION_ID="24.04"')
$r = Guest 'hostname'
Check "hostname is $Name"              ($r.Text -match "(?m)^$Name\s*$")
$r = Guest 'nproc'
Check 'guest sees the configured CPUs' ($r.Code -eq 0 -and $r.Text -match '(?m)^\d+\s*$')
$r = Guest 'free -m'
Check 'guest memory reported'          ($r.Text -match 'Mem:')
$r = Guest 'lsblk -d -o NAME,SIZE,TYPE'
Check 'system disk present'            ($r.Text -match 'sda')
$r = Guest 'ip -4 route show default'
Check 'NAT default route (10.0.2.2)'   ($r.Text -match 'via 10\.0\.2\.2')
$r = Guest 'curl -sS -o /dev/null -w "%{http_code}" http://archive.ubuntu.com/ubuntu/'
Check 'outbound internet through NAT'  ($r.Text -match '200')
$r = Guest 'systemctl is-system-running || true'
Check 'systemd reports running'        ($r.Text -match 'running|degraded')
$r = Guest 'sudo -n true 2>/dev/null && echo nopass || echo sudo-needs-password'
Check 'user is not passwordless root'  ($r.Text -match 'sudo-needs-password')
$r = Guest 'sudo -n sshd -T 2>/dev/null | grep -i passwordauthentication || grep -ri "^PasswordAuthentication" /etc/ssh/sshd_config /etc/ssh/sshd_config.d/ 2>/dev/null'
Check 'SSH password login disabled'    ($r.Text -match 'PasswordAuthentication no')

Check 'stop succeeds (ACPI shutdown)'  ((Invoke-Cli @('stop', '-Name', $Name)).Code -eq 0)
$r = Invoke-Cli @('status', '-Name', $Name)
Check 'status shows poweroff'          ($r.Text -match 'poweroff')

$failed = @($results | Where-Object Result -eq 'FAIL').Count
Write-Host "`n=== Summary: $($results.Count - $failed) passed, $failed failed ===" -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
$results | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
exit $(if ($failed) { 1 } else { 0 })
