# LocalFleet - VirtualBox VM provisioning and lifecycle built on VBoxManage.
# Compatible with Windows PowerShell 5.1.
Set-StrictMode -Version Latest

# Every VM created by LocalFleet carries these markers (VirtualBox "extradata").
# They are how the tool proves ownership before it modifies or deletes anything.
$script:Group     = '/LocalFleet'
$script:OwnerKey  = 'LocalFleet/Managed'    # 'true'
$script:StateKey  = 'LocalFleet/State'      # provisioning -> installing -> ready
$script:PortKey   = 'LocalFleet/SshPort'    # host port forwarded to guest port 22
$script:OsKey     = 'LocalFleet/Installed'  # 'true' once Ubuntu was installed automatically

$script:OsType          = 'Ubuntu24_LTS_64'
$script:GuestUser       = 'fleet'
$script:FirstSshPort    = 2222
$script:InstallTimeout  = 120   # minutes
$script:StopTimeout     = 90    # seconds

$script:Root      = Split-Path $PSScriptRoot -Parent
$script:LogDir    = Join-Path $script:Root 'logs'
$script:SecretDir = Join-Path $script:Root '.secrets'   # git-ignored: SSH key, generated passwords

# ================================================================ logging ===

function Write-FleetLog {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [switch]$FileOnly
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if (-not (Test-Path $script:LogDir)) { New-Item -ItemType Directory -Path $script:LogDir | Out-Null }
    $logFile = Join-Path $script:LogDir ('localfleet-{0}.log' -f (Get-Date -Format 'yyyyMMdd'))
    Add-Content -Path $logFile -Value $line -Encoding UTF8
    if (-not $FileOnly) {
        $color = @{ INFO = 'Gray'; WARN = 'Yellow'; ERROR = 'Red' }[$Level]
        Write-Host $line -ForegroundColor $color
    }
}

# ====================================================== VBoxManage access ===

function Get-VBoxManagePath {
    $cmd = Get-Command VBoxManage -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @()
    if ($env:VBOX_MSI_INSTALL_PATH) { $candidates += Join-Path $env:VBOX_MSI_INSTALL_PATH 'VBoxManage.exe' }
    $candidates += Join-Path $env:ProgramFiles 'Oracle\VirtualBox\VBoxManage.exe'
    foreach ($path in $candidates) { if (Test-Path $path) { return $path } }
    throw 'VBoxManage.exe not found. Install VirtualBox 7.x.'
}

# Runs one VBoxManage command, logs it, and throws if it fails.
function Invoke-VBox {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $exe = Get-VBoxManagePath
    # Read-only queries go to the log file only, to keep the console readable.
    $isQuery = $Arguments[0] -in @('list', 'getextradata', 'showvminfo', 'showmediuminfo')
    Write-FleetLog ('VBoxManage {0}' -f ($Arguments -join ' ')) -FileOnly:$isQuery
    # In PowerShell 5.1, redirected native stderr becomes an error record; with
    # 'Stop' it would abort even on success. The exit code is checked instead.
    $ErrorActionPreference = 'Continue'
    $output = @(& $exe @Arguments 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE -ne 0) {
        throw ('VBoxManage {0} failed (exit {1}): {2}' -f $Arguments[0], $LASTEXITCODE, ($output -join ' '))
    }
    return $output
}

function Get-VmNames {
    foreach ($line in (Invoke-VBox -Arguments @('list', 'vms'))) {
        if ($line -match '^"(.+)" \{[0-9a-fA-F-]+\}$') { $Matches[1] }
    }
}

function Get-VmExtraData {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Key)
    $text = (Invoke-VBox -Arguments @('getextradata', $Name, $Key)) -join "`n"
    if ($text -match 'Value: (.*)') { return $Matches[1].Trim() }
    return $null
}

function Set-VmExtraData {
    param([string]$Name, [string]$Key, [string]$Value)
    Invoke-VBox -Arguments @('setextradata', $Name, $Key, $Value) | Out-Null
}

# Returns 'showvminfo --machinereadable' as a hashtable.
function Get-VmInfo {
    param([Parameter(Mandatory)][string]$Name)
    $info = @{}
    foreach ($line in (Invoke-VBox -Arguments @('showvminfo', $Name, '--machinereadable'))) {
        if ($line -match '^"?([^"=]+)"?="?(.*?)"?$') {
            $info[$Matches[1]] = $Matches[2] -replace '\\\\', '\'
        }
    }
    return $info
}

function Get-VmPowerState {
    param([Parameter(Mandatory)][string]$Name)
    return (Get-VmInfo -Name $Name)['VMState']
}

# Removes every ISO from the VM's optical drives (the ISO files themselves are kept).
function Dismount-VmIso {
    param([Parameter(Mandatory)][string]$Name)
    $info = Get-VmInfo -Name $Name
    foreach ($key in @($info.Keys)) {
        # .viso = installer media that 'unattended install' generates
        # (value tested first: the key match must be the last -match, it fills $Matches)
        if ($info[$key] -match '\.v?iso$' -and $key -match '^(.+)-(\d+)-(\d+)$') {
            Invoke-VBox -Arguments @('storageattach', $Name, '--storagectl', $Matches[1], '--port', $Matches[2],
                '--device', $Matches[3], '--medium', 'emptydrive') | Out-Null
        }
    }
}

# ============================================================== ownership ===

# Names of all registered VMs that carry the LocalFleet ownership marker.
function Get-FleetVmNames {
    foreach ($name in @(Get-VmNames)) {
        if ((Get-VmExtraData -Name $name -Key $script:OwnerKey) -eq 'true') { $name }
    }
}

# Throws unless the VM exists AND was created by LocalFleet.
function Assert-Owned {
    param([Parameter(Mandatory)][string]$Name)
    if (-not (@(Get-VmNames) -ccontains $Name)) { throw "VM '$Name' does not exist." }
    if ((Get-VmExtraData -Name $Name -Key $script:OwnerKey) -ne 'true') {
        throw "VM '$Name' is not managed by LocalFleet. Refusing to modify it."
    }
}

function Assert-Ready {
    param([Parameter(Mandatory)][string]$Name)
    $state = Get-VmExtraData -Name $Name -Key $script:StateKey
    if ($state -ne 'ready') {
        throw "VM '$Name' is incomplete (state '$state'). Destroy it and create it again."
    }
}

# ============================================================= validation ===

function Get-HostResources {
    $os = Get-CimInstance Win32_OperatingSystem
    $perf = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory
    $folder = $null
    foreach ($line in (Invoke-VBox -Arguments @('list', 'systemproperties'))) {
        if ($line -match '^Default machine folder:\s+(.+)$') { $folder = $Matches[1].Trim() }
    }
    if (-not $folder) { throw 'Could not read the VirtualBox default machine folder.' }
    $drive = Get-PSDrive -Name ($folder.Substring(0, 1))
    [pscustomobject]@{
        Cpus          = [Environment]::ProcessorCount
        TotalMemoryMB = [int]($os.TotalVisibleMemorySize / 1KB)
        FreeMemoryMB  = [int]$perf.AvailableMBytes
        MachineFolder = $folder
        FreeDiskGB    = [int]($drive.Free / 1GB)
    }
}

# Throws a descriptive error for the first invalid value.
function Assert-VmSpec {
    param([string]$Name, [int]$Cpus, [int]$MemoryMB, [int]$DiskGB, [string]$IsoPath, $HostInfo)

    if ($Name -cnotmatch '^[a-z][a-z0-9-]{2,30}$') {
        throw "Invalid name '$Name': 3-31 characters, lowercase letters, digits and '-', starting with a letter."
    }
    $maxCpus = [Math]::Max(1, [int][Math]::Floor($HostInfo.Cpus / 2))
    if ($Cpus -lt 1 -or $Cpus -gt $maxCpus) {
        throw ('Invalid CPU count {0}: allowed 1-{1} (half of the {2} host threads).' -f $Cpus, $maxCpus, $HostInfo.Cpus)
    }
    $maxMemory = [int][Math]::Floor($HostInfo.TotalMemoryMB / 2)
    if ($MemoryMB -lt 1024 -or $MemoryMB -gt $maxMemory) {
        throw ('Invalid memory {0} MB: allowed 1024-{1} MB (half of host RAM).' -f $MemoryMB, $maxMemory)
    }
    if ($DiskGB -lt 10 -or $DiskGB -gt 100) {
        throw ('Invalid disk size {0} GB: allowed 10-100 GB.' -f $DiskGB)
    }
    if ($DiskGB -gt $HostInfo.FreeDiskGB) {
        throw ('Disk size {0} GB exceeds the {1} GB free on the host drive.' -f $DiskGB, $HostInfo.FreeDiskGB)
    }
    if ([string]::IsNullOrWhiteSpace($IsoPath) -or -not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) {
        throw "ISO file not found: '$IsoPath'."
    }
    if ([IO.Path]::GetExtension($IsoPath) -ne '.iso') {
        throw "Not an .iso file: '$IsoPath'."
    }
}

# Refuses to boot a VM when the host does not have its memory available.
function Assert-FreeMemory {
    param([Parameter(Mandatory)][int]$MemoryMB)
    $free = (Get-HostResources).FreeMemoryMB
    Write-FleetLog ('Host RAM available: {0} MB, VM needs {1} MB.' -f $free, $MemoryMB)
    if ($free -lt $MemoryMB) {
        throw ('Not enough free RAM to boot: {0} MB available, {1} MB needed. Close some applications and retry.' -f $free, $MemoryMB)
    }
}

# ========================================================== SSH and secrets ===

# Creates (once) the project SSH key pair used to log in to every LocalFleet VM.
function Get-SshKey {
    if (-not (Test-Path $script:SecretDir)) { New-Item -ItemType Directory -Path $script:SecretDir | Out-Null }
    $key = Join-Path $script:SecretDir 'id_ed25519'
    if (-not (Test-Path $key)) {
        Write-FleetLog 'Generating the LocalFleet SSH key pair.'
        $ErrorActionPreference = 'Continue'
        & ssh-keygen.exe -q -t ed25519 -N '""' -C 'localfleet' -f $key | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'ssh-keygen failed.' }
    }
    return [pscustomobject]@{ Private = $key; Public = (Get-Content -Raw "$key.pub").Trim() }
}

function New-RandomPassword {
    $bytes = New-Object byte[] 24
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    return ([Convert]::ToBase64String($bytes) -replace '[^A-Za-z0-9]', '').Substring(0, 20)
}

# First port >= 2222 that no LocalFleet VM uses and nothing on the host listens on.
function Get-FreeSshPort {
    $used = @(foreach ($name in @(Get-FleetVmNames)) { Get-VmExtraData -Name $name -Key $script:PortKey })
    $listening = @(Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.LocalPort })
    for ($port = $script:FirstSshPort; $port -lt $script:FirstSshPort + 100; $port++) {
        if (-not ($used -contains [string]$port) -and -not ($listening -contains [string]$port)) { return $port }
    }
    throw 'No free SSH port found.'
}

# Builds the Ubuntu autoinstall user-data from the template shipped with VirtualBox,
# changing two things: power off when done (so the tool knows the install finished)
# and install OpenSSH with key-only login.
function New-AutoinstallTemplate {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$PublicKey)
    $source = Join-Path (Split-Path (Get-VBoxManagePath) -Parent) 'UnattendedTemplates\ubuntu_autoinstall_user_data'
    $text = Get-Content -Raw -LiteralPath $source
    $pattern = '(?m)^  shutdown: reboot\r?$'
    if ($text -notmatch $pattern) { throw "Unexpected layout in VirtualBox template '$source'." }
    $ssh = "  shutdown: poweroff`n  ssh:`n    install-server: true`n    allow-pw: false`n    authorized-keys:`n      - '$PublicKey'"
    $text = $text -replace $pattern, $ssh
    [IO.File]::WriteAllText($Path, $text)   # UTF-8 without BOM
}

# ============================================================== provision ===

# Best-effort cleanup of a VM that this run created but did not finish.
function Remove-PartialVm {
    param([string]$Name, [string]$DiskPath)
    Write-FleetLog "Rolling back incomplete VM '$Name'." 'WARN'
    try { Dismount-VmIso -Name $Name } catch { }
    try { Invoke-VBox -Arguments @('unregistervm', $Name, '--delete') | Out-Null }
    catch { Write-FleetLog "Rollback: could not unregister '$Name': $($_.Exception.Message)" 'WARN' }
    if ($DiskPath -and (Test-Path -LiteralPath $DiskPath)) {
        try { Invoke-VBox -Arguments @('closemedium', 'disk', $DiskPath, '--delete') | Out-Null }
        catch { Write-FleetLog "Rollback: could not delete disk '$DiskPath': $($_.Exception.Message)" 'WARN' }
    }
}

# Creates the VM hardware: CPU, RAM, NAT + SSH forward, SATA disk, ISO.
function New-VmHardware {
    param([string]$Name, [int]$Cpus, [int]$MemoryMB, [int]$DiskGB, [string]$IsoPath)
    $created = $false
    $completed = $false
    $diskPath = $null
    try {
        Invoke-VBox -Arguments @('createvm', '--name', $Name, '--ostype', $script:OsType, '--groups', $script:Group, '--register') | Out-Null
        $created = $true
        # Mark ownership first, so even a half-built VM is recognisable as ours.
        Set-VmExtraData -Name $Name -Key $script:OwnerKey -Value 'true'
        Set-VmExtraData -Name $Name -Key $script:StateKey -Value 'provisioning'

        $port = Get-FreeSshPort
        Invoke-VBox -Arguments @('modifyvm', $Name,
            '--cpus', $Cpus, '--memory', $MemoryMB, '--vram', '16',
            '--graphicscontroller', 'vmsvga', '--ioapic', 'on', '--rtc-use-utc', 'on',
            '--audio-enabled', 'off', '--nic1', 'nat', '--nat-pf1', "ssh,tcp,127.0.0.1,$port,,22",
            '--boot1', 'dvd', '--boot2', 'disk', '--boot3', 'none', '--boot4', 'none') | Out-Null
        Set-VmExtraData -Name $Name -Key $script:PortKey -Value $port

        Invoke-VBox -Arguments @('storagectl', $Name, '--name', 'SATA', '--add', 'sata',
            '--controller', 'IntelAhci', '--portcount', '2', '--bootable', 'on') | Out-Null

        $vmDir = Split-Path (Get-VmInfo -Name $Name)['CfgFile'] -Parent
        $diskPath = Join-Path $vmDir "$Name.vdi"
        Invoke-VBox -Arguments @('createmedium', 'disk', '--filename', $diskPath,
            '--size', ($DiskGB * 1024), '--format', 'VDI') | Out-Null
        Invoke-VBox -Arguments @('storageattach', $Name, '--storagectl', 'SATA', '--port', '0',
            '--device', '0', '--type', 'hdd', '--medium', $diskPath) | Out-Null
        Invoke-VBox -Arguments @('storageattach', $Name, '--storagectl', 'SATA', '--port', '1',
            '--device', '0', '--type', 'dvddrive', '--medium', $IsoPath) | Out-Null
        $completed = $true
    }
    finally {
        # Runs on errors and on Ctrl+C: never leave a half-built VM behind.
        if ($created -and -not $completed) { Remove-PartialVm -Name $Name -DiskPath $diskPath }
    }
}

# Unattended Ubuntu installation. Boots the VM headless and waits until the
# installer powers it off, then ejects the ISO and boots from disk from now on.
function Install-FleetOs {
    param([string]$Name, [string]$IsoPath, [int]$MemoryMB)
    $key = Get-SshKey
    $vmDir = Split-Path (Get-VmInfo -Name $Name)['CfgFile'] -Parent
    $template = Join-Path $vmDir 'autoinstall-user-data'
    New-AutoinstallTemplate -Path $template -PublicKey $key.Public

    # Console password (SSH accepts the key only). Kept in the git-ignored .secrets folder.
    $passwordFile = Join-Path $script:SecretDir "$Name.password"
    [IO.File]::WriteAllText($passwordFile, (New-RandomPassword))

    Invoke-VBox -Arguments @('unattended', 'install', $Name, "--iso=$IsoPath",
        "--user=$($script:GuestUser)", "--user-password-file=$passwordFile", '--full-user-name=LocalFleet',
        "--hostname=$Name.localfleet.lan", '--locale=en_US', '--time-zone=UTC',
        "--script-template=$template", '--no-install-additions', '--start-vm=none') | Out-Null

    Assert-FreeMemory -MemoryMB $MemoryMB
    Invoke-VBox -Arguments @('startvm', $Name, '--type', 'headless') | Out-Null
    Write-FleetLog "Ubuntu installation running (timeout $($script:InstallTimeout) min). This takes a while."

    $start = Get-Date
    $lastReport = 0
    while ($true) {
        Start-Sleep -Seconds 30
        $state = Get-VmPowerState -Name $Name
        $elapsed = [int][Math]::Floor(((Get-Date) - $start).TotalMinutes)
        if ($state -eq 'poweroff') { break }
        if ($state -ne 'running') { throw "Installation stopped unexpectedly: VM state '$state'." }
        if ($elapsed -ge $script:InstallTimeout) {
            $shot = Join-Path $script:LogDir "$Name-install-timeout.png"
            try { Invoke-VBox -Arguments @('controlvm', $Name, 'screenshotpng', $shot) | Out-Null } catch { }
            throw "Installation did not finish within $($script:InstallTimeout) minutes. Console screenshot: $shot"
        }
        if ($elapsed - $lastReport -ge 5) {
            Write-FleetLog "Still installing ($elapsed min elapsed)."
            $lastReport = $elapsed
        }
    }
    Write-FleetLog ('Installation finished in {0:N0} minutes.' -f ((Get-Date) - $start).TotalMinutes)
    Dismount-VmIso -Name $Name
    Invoke-VBox -Arguments @('modifyvm', $Name, '--boot1', 'disk', '--boot2', 'none') | Out-Null
}

function New-FleetVm {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][int]$Cpus,
        [Parameter(Mandatory)][int]$MemoryMB,
        [Parameter(Mandatory)][int]$DiskGB,
        [Parameter(Mandatory)][string]$IsoPath,
        [switch]$NoInstall
    )
    $hostInfo = Get-HostResources
    Assert-VmSpec -Name $Name -Cpus $Cpus -MemoryMB $MemoryMB -DiskGB $DiskGB -IsoPath $IsoPath -HostInfo $hostInfo

    # Duplicate detection: repeated runs are predictable and never overwrite.
    $existing = @(Get-VmNames) | Where-Object { $_ -eq $Name } | Select-Object -First 1
    if ($existing) {
        if ((Get-VmExtraData -Name $existing -Key $script:OwnerKey) -ne 'true') {
            throw "A VM named '$existing' already exists and is not managed by LocalFleet. It was not modified."
        }
        Assert-Ready -Name $existing
        $info = Get-VmInfo -Name $existing
        if ([int]$info['cpus'] -ne $Cpus -or [int]$info['memory'] -ne $MemoryMB) {
            Write-FleetLog ("VM '{0}' exists with cpus={1}, memory={2} MB, which differ from the request. It was not modified." -f $existing, $info['cpus'], $info['memory']) 'WARN'
        }
        Write-FleetLog "VM '$existing' already exists and is ready. Nothing to do."
        return
    }

    Write-FleetLog ("Creating VM '{0}': {1} CPU, {2} MB RAM, {3} GB disk, ISO '{4}'." -f $Name, $Cpus, $MemoryMB, $DiskGB, $IsoPath)
    New-VmHardware -Name $Name -Cpus $Cpus -MemoryMB $MemoryMB -DiskGB $DiskGB -IsoPath $IsoPath

    if ($NoInstall) {
        Set-VmExtraData -Name $Name -Key $script:OsKey -Value 'false'
        Set-VmExtraData -Name $Name -Key $script:StateKey -Value 'ready'
        Write-FleetLog "VM '$Name' created. The ISO is attached for a manual installation."
        return
    }
    # If the installation fails, the VM stays in state 'installing' (reported as
    # incomplete) so it can be inspected, then removed with 'destroy'.
    Set-VmExtraData -Name $Name -Key $script:StateKey -Value 'installing'
    Install-FleetOs -Name $Name -IsoPath $IsoPath -MemoryMB $MemoryMB
    Set-VmExtraData -Name $Name -Key $script:OsKey -Value 'true'
    Set-VmExtraData -Name $Name -Key $script:StateKey -Value 'ready'
    Write-FleetLog "VM '$Name' created and Ubuntu installed. Run: .\localfleet.ps1 start -Name $Name"
}

# ============================================================== lifecycle ===

function Start-FleetVm {
    param([Parameter(Mandatory)][string]$Name, [switch]$Wait)
    Assert-Owned -Name $Name
    Assert-Ready -Name $Name
    $state = Get-VmPowerState -Name $Name
    if ($state -eq 'running') {
        Write-FleetLog "VM '$Name' is already running."
    }
    else {
        Assert-FreeMemory -MemoryMB ([int](Get-VmInfo -Name $Name)['memory'])
        Invoke-VBox -Arguments @('startvm', $Name, '--type', 'headless') | Out-Null
        Write-FleetLog "VM '$Name' started (headless)."
    }
    if ($Wait) { Wait-FleetSsh -Name $Name }
}

function Stop-FleetVm {
    param([Parameter(Mandatory)][string]$Name, [switch]$Force)
    Assert-Owned -Name $Name
    $state = Get-VmPowerState -Name $Name
    if ($state -notin @('running', 'paused', 'stuck')) {
        Write-FleetLog "VM '$Name' is not running (state '$state'). Nothing to do."
        return
    }
    if (-not $Force -and $state -eq 'running') {
        Invoke-VBox -Arguments @('controlvm', $Name, 'acpipowerbutton') | Out-Null
        Write-FleetLog "Shutdown signal sent to '$Name', waiting up to $($script:StopTimeout) s."
        $deadline = (Get-Date).AddSeconds($script:StopTimeout)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 3
            if ((Get-VmPowerState -Name $Name) -eq 'poweroff') {
                Write-FleetLog "VM '$Name' shut down cleanly."
                return
            }
        }
        Write-FleetLog "VM '$Name' did not shut down in time; forcing power off." 'WARN'
    }
    Invoke-VBox -Arguments @('controlvm', $Name, 'poweroff') | Out-Null
    Write-FleetLog "VM '$Name' powered off."
}

function Get-FleetVmStatus {
    param([string]$Name)
    if ($Name) { Assert-Owned -Name $Name; $names = @($Name) } else { $names = @(Get-FleetVmNames) }
    foreach ($vm in $names) {
        $info = Get-VmInfo -Name $vm
        $state = Get-VmExtraData -Name $vm -Key $script:StateKey
        $diskGB = $null
        if ($info['SATA-0-0'] -and $info['SATA-0-0'] -ne 'none') {
            $medium = (Invoke-VBox -Arguments @('showmediuminfo', 'disk', $info['SATA-0-0'])) -join "`n"
            if ($medium -match 'Capacity:\s+(\d+) MBytes') { $diskGB = [int]$Matches[1] / 1024 }
        }
        [pscustomobject]@{
            Name      = $vm
            Power     = $info['VMState']
            State     = $(if ($state -eq 'ready') { 'ready' } else { "INCOMPLETE ($state)" })
            Ubuntu    = $(if ((Get-VmExtraData -Name $vm -Key $script:OsKey) -eq 'true') { 'installed' } else { 'not installed' })
            Cpus      = [int]$info['cpus']
            MemoryMB  = [int]$info['memory']
            DiskGB    = $diskGB
            Network   = $info['nic1']
            SshPort   = Get-VmExtraData -Name $vm -Key $script:PortKey
        }
    }
}

function Remove-FleetVm {
    param([Parameter(Mandatory)][string]$Name, [switch]$Force)
    Assert-Owned -Name $Name
    if (-not $Force) {
        $answer = Read-Host "Type the VM name '$Name' to permanently delete it and its virtual disk"
        if ($answer -cne $Name) {
            Write-FleetLog "Destruction of '$Name' cancelled (confirmation did not match)." 'WARN'
            return
        }
    }
    $info = Get-VmInfo -Name $Name
    $vmDir = Split-Path $info['CfgFile'] -Parent
    $port = Get-VmExtraData -Name $Name -Key $script:PortKey
    if ($info['VMState'] -in @('running', 'paused', 'stuck')) {
        Invoke-VBox -Arguments @('controlvm', $Name, 'poweroff') | Out-Null
        Start-Sleep -Seconds 3
    }
    Dismount-VmIso -Name $Name   # ISO files are never deleted
    Invoke-VBox -Arguments @('unregistervm', $Name, '--delete') | Out-Null

    # Leftover files (installer media generated by VirtualBox) are removed only
    # inside this VM's own folder under the LocalFleet group folder.
    $groupDir = Join-Path (Get-HostResources).MachineFolder 'LocalFleet'
    if ((Test-Path -LiteralPath $vmDir) -and ((Split-Path $vmDir -Parent) -eq $groupDir) -and ((Split-Path $vmDir -Leaf) -eq $Name)) {
        Remove-Item -LiteralPath $vmDir -Recurse -Force
    }
    Remove-Item -LiteralPath (Join-Path $script:SecretDir "$Name.password") -ErrorAction SilentlyContinue
    $knownHosts = Join-Path $script:SecretDir 'known_hosts'
    if ($port -and (Test-Path $knownHosts)) {
        $ErrorActionPreference = 'Continue'
        & ssh-keygen.exe -R "[127.0.0.1]:$port" -f $knownHosts 2>&1 | Out-Null
    }
    Write-FleetLog "VM '$Name' destroyed."
}

# ==================================================================== SSH ===

function Get-SshArguments {
    param([string]$Name)
    $port = Get-VmExtraData -Name $Name -Key $script:PortKey
    $key = Get-SshKey
    return @('-i', $key.Private, '-p', $port,
        '-o', "UserKnownHostsFile=$(Join-Path $script:SecretDir 'known_hosts')",
        '-o', 'StrictHostKeyChecking=accept-new', '-o', 'ConnectTimeout=10',
        "$($script:GuestUser)@127.0.0.1")
}

function Invoke-FleetSsh {
    param([Parameter(Mandatory)][string]$Name, [string]$Run)
    Assert-Owned -Name $Name
    if ((Get-VmPowerState -Name $Name) -ne 'running') { throw "VM '$Name' is not running. Start it first." }
    $sshArgs = Get-SshArguments -Name $Name
    if ($Run) { $sshArgs += $Run }
    Write-FleetLog "ssh to '$Name'$(if ($Run) { ": $Run" })" -FileOnly
    & ssh.exe @sshArgs
    if ($LASTEXITCODE -ne 0) { throw "ssh exited with code $LASTEXITCODE." }
}

# Waits until the guest accepts SSH logins (boot finished).
function Wait-FleetSsh {
    param([Parameter(Mandatory)][string]$Name, [int]$TimeoutSec = 600)
    $sshArgs = (Get-SshArguments -Name $Name) + @('-o', 'BatchMode=yes', 'true')
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    Write-FleetLog "Waiting for SSH on '$Name' (timeout $TimeoutSec s)."
    $ErrorActionPreference = 'Continue'
    while ((Get-Date) -lt $deadline) {
        & ssh.exe @sshArgs 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-FleetLog "VM '$Name' is reachable over SSH."; return }
        Start-Sleep -Seconds 10
    }
    throw "VM '$Name' did not accept SSH within $TimeoutSec s."
}

Export-ModuleMember -Function New-FleetVm, Start-FleetVm, Stop-FleetVm, Get-FleetVmStatus, Remove-FleetVm, Invoke-FleetSsh, Write-FleetLog
