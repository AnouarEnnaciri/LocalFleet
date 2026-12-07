<#
.SYNOPSIS
    LocalFleet - automated VirtualBox VM provisioning and lifecycle management.
.DESCRIPTION
    Actions:
      create   Create a VM and install Ubuntu Server unattended (-NoInstall: hardware only)
      start    Boot a VM headless (-Wait: until SSH answers)
      stop     Shut a VM down via ACPI (-Force: immediate power off)
      status   Show LocalFleet VMs (all, or -Name)
      destroy  Delete a LocalFleet VM and its disk, after typed confirmation (-Force: no prompt)
      ssh      Open a shell in a running VM (-Run: run one command)
    Values not given on the command line come from config\default.psd1.
.EXAMPLE
    .\localfleet.ps1 create
    .\localfleet.ps1 create -Name lf-db-01 -Cpus 1 -MemoryMB 2048 -DiskGB 15
    .\localfleet.ps1 start -Name lf-db-01 -Wait
    .\localfleet.ps1 ssh -Name lf-db-01 -Run 'uname -a'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('create', 'start', 'stop', 'status', 'destroy', 'ssh')]
    [string]$Action,

    [string]$Name,
    [int]$Cpus,
    [int]$MemoryMB,
    [int]$DiskGB,
    [string]$IsoPath,
    [string]$ConfigPath,
    [switch]$NoInstall,
    [switch]$Wait,
    [switch]$Force,
    [string]$Run
)

$ErrorActionPreference = 'Stop'
# $PSScriptRoot is not available in parameter defaults on PowerShell 5.1.
if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'config\default.psd1' }
Import-Module (Join-Path $PSScriptRoot 'src\LocalFleet.psm1') -Force

try {
    # Values from the config file, overridden by any value given on the command line.
    $spec = Import-PowerShellDataFile -Path $ConfigPath
    foreach ($key in 'Name', 'Cpus', 'MemoryMB', 'DiskGB', 'IsoPath') {
        if ($PSBoundParameters.ContainsKey($key)) { $spec[$key] = $PSBoundParameters[$key] }
    }
    $vm = $spec['Name']

    switch ($Action) {
        'create'  { New-FleetVm @spec -NoInstall:$NoInstall }
        'start'   { Start-FleetVm -Name $vm -Wait:$Wait }
        'stop'    { Stop-FleetVm -Name $vm -Force:$Force }
        'status'  {
            $target = if ($PSBoundParameters.ContainsKey('Name')) { $Name } else { $null }
            $rows = @(Get-FleetVmStatus -Name $target)
            if ($rows.Count -eq 0) { Write-Host 'No LocalFleet VMs.' }
            else { $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host }
        }
        'destroy' { Remove-FleetVm -Name $vm -Force:$Force }
        'ssh'     { Invoke-FleetSsh -Name $vm -Run $Run }
    }
    exit 0
}
catch {
    Write-FleetLog "$Action failed: $($_.Exception.Message)" 'ERROR'
    exit 1
}
