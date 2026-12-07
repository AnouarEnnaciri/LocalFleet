# Unit tests (Pester 3.4). VBoxManage is MOCKED here: these tests check the
# tool's decisions (validation, ownership, idempotence, rollback), not real
# provisioning. Real runs are covered by tests\Invoke-Lifecycle.ps1.
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
Import-Module (Join-Path $here '..\src\LocalFleet.psm1') -Force

InModuleScope LocalFleet {

    $fakeHost = [pscustomobject]@{
        Cpus = 8; TotalMemoryMB = 7932; FreeMemoryMB = 4000; MachineFolder = 'C:\VMs'; FreeDiskGB = 28
    }

    Describe 'Assert-VmSpec' {
        $iso = Join-Path $TestDrive 'ubuntu.iso'
        Set-Content -Path $iso -Value 'fake'
        $txt = Join-Path $TestDrive 'notes.txt'
        Set-Content -Path $txt -Value 'fake'
        $valid = @{ Name = 'lf-web-01'; Cpus = 2; MemoryMB = 2048; DiskGB = 20; IsoPath = $iso; HostInfo = $fakeHost }

        It 'accepts a valid specification' {
            { Assert-VmSpec @valid } | Should Not Throw
        }

        $cases = @(
            @{ Key = 'Name';     Value = 'Web01';       Message = 'Invalid name' },
            @{ Key = 'Name';     Value = 'ab';          Message = 'Invalid name' },
            @{ Key = 'Name';     Value = '1web';        Message = 'Invalid name' },
            @{ Key = 'Name';     Value = 'web 01';      Message = 'Invalid name' },
            @{ Key = 'Cpus';     Value = 0;             Message = 'Invalid CPU count' },
            @{ Key = 'Cpus';     Value = 5;             Message = 'Invalid CPU count' },
            @{ Key = 'MemoryMB'; Value = 512;           Message = 'Invalid memory' },
            @{ Key = 'MemoryMB'; Value = 4096;          Message = 'Invalid memory' },
            @{ Key = 'DiskGB';   Value = 5;             Message = 'Invalid disk size' },
            @{ Key = 'DiskGB';   Value = 50;            Message = 'exceeds' },
            @{ Key = 'IsoPath';  Value = 'C:\nope.iso'; Message = 'ISO file not found' },
            @{ Key = 'IsoPath';  Value = $txt;          Message = 'Not an .iso file' }
        )
        foreach ($case in $cases) {
            It "rejects $($case.Key) = '$($case.Value)'" {
                $spec = $valid.Clone()
                $spec[$case.Key] = $case.Value
                { Assert-VmSpec @spec } | Should Throw $case.Message
            }
        }
    }

    Describe 'New-FleetVm' {
        $iso = Join-Path $TestDrive 'ubuntu.iso'
        Set-Content -Path $iso -Value 'fake'
        $spec = @{ Name = 'lf-web-01'; Cpus = 2; MemoryMB = 2048; DiskGB = 20; IsoPath = $iso }

        Mock Write-FleetLog {}
        Mock Get-HostResources { $fakeHost }
        Mock Get-NetTCPConnection {}
        Mock Install-FleetOs {}
        Mock Get-VmInfo { @{ cpus = '2'; memory = '2048'; CfgFile = 'C:\VMs\LocalFleet\lf-web-01\lf-web-01.vbox' } }

        It 'refuses to touch an existing VM that LocalFleet does not own' {
            Mock Get-VmNames { 'lf-web-01' }
            Mock Get-VmExtraData { $null }
            Mock Invoke-VBox {}
            { New-FleetVm @spec } | Should Throw 'not managed by LocalFleet'
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It
        }

        It 'does nothing when an owned, ready VM already exists (idempotent)' {
            Mock Get-VmNames { 'lf-web-01' }
            Mock Get-VmExtraData { 'true' } -ParameterFilter { $Key -eq 'LocalFleet/Managed' }
            Mock Get-VmExtraData { 'ready' } -ParameterFilter { $Key -eq 'LocalFleet/State' }
            Mock Invoke-VBox {}
            { New-FleetVm @spec } | Should Not Throw
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It
        }

        It 'refuses to continue an incomplete owned VM' {
            Mock Get-VmNames { 'lf-web-01' }
            Mock Get-VmExtraData { 'true' } -ParameterFilter { $Key -eq 'LocalFleet/Managed' }
            Mock Get-VmExtraData { 'installing' } -ParameterFilter { $Key -eq 'LocalFleet/State' }
            Mock Invoke-VBox {}
            { New-FleetVm @spec } | Should Throw 'incomplete'
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It
        }

        It 'creates, marks and configures a new VM, then installs Ubuntu' {
            Mock Get-VmNames { 'some-other-vm' }
            Mock Get-VmExtraData { $null }
            Mock Invoke-VBox {}
            { New-FleetVm @spec } | Should Not Throw
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq 'createvm' }
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter {
                $Arguments[0] -eq 'setextradata' -and $Arguments[2] -eq 'LocalFleet/Managed' -and $Arguments[3] -eq 'true' }
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter {
                $Arguments[0] -eq 'modifyvm' -and ($Arguments -contains 'ssh,tcp,127.0.0.1,2222,,22') }
            Assert-MockCalled Install-FleetOs -Times 1 -Exactly -Scope It
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter {
                $Arguments[0] -eq 'setextradata' -and $Arguments[2] -eq 'LocalFleet/State' -and $Arguments[3] -eq 'ready' }
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq 'unregistervm' }
        }

        It 'skips the installation with -NoInstall' {
            Mock Get-VmNames { @() }
            Mock Get-VmExtraData { $null }
            Mock Invoke-VBox {}
            { New-FleetVm @spec -NoInstall } | Should Not Throw
            Assert-MockCalled Install-FleetOs -Times 0 -Exactly -Scope It
        }

        It 'rolls back a VM whose provisioning fails midway' {
            Mock Get-VmNames { @() }
            Mock Get-VmExtraData { $null }
            Mock Invoke-VBox { throw 'simulated failure' } -ParameterFilter { $Arguments[0] -eq 'storageattach' }
            Mock Invoke-VBox {}
            { New-FleetVm @spec } | Should Throw 'simulated failure'
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq 'unregistervm' }
            Assert-MockCalled Install-FleetOs -Times 0 -Exactly -Scope It
        }

        It 'does not roll back when createvm itself fails (nothing of ours to remove)' {
            Mock Get-VmNames { @() }
            Mock Invoke-VBox { throw 'settings file exists' } -ParameterFilter { $Arguments[0] -eq 'createvm' }
            Mock Invoke-VBox {}
            { New-FleetVm @spec } | Should Throw 'settings file exists'
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq 'unregistervm' }
        }
    }

    Describe 'Ownership guard on lifecycle actions' {
        Mock Write-FleetLog {}
        Mock Get-VmNames { 'foreign-vm' }
        Mock Get-VmExtraData { $null }
        Mock Invoke-VBox {}

        It 'start refuses a VM not managed by LocalFleet' {
            { Start-FleetVm -Name 'foreign-vm' } | Should Throw 'not managed by LocalFleet'
        }
        It 'stop refuses a VM not managed by LocalFleet' {
            { Stop-FleetVm -Name 'foreign-vm' } | Should Throw 'not managed by LocalFleet'
        }
        It 'destroy refuses a VM not managed by LocalFleet' {
            { Remove-FleetVm -Name 'foreign-vm' -Force } | Should Throw 'not managed by LocalFleet'
        }
        It 'status refuses a VM not managed by LocalFleet' {
            { Get-FleetVmStatus -Name 'foreign-vm' } | Should Throw 'not managed by LocalFleet'
        }
        It 'every action reports a missing VM' {
            { Start-FleetVm -Name 'ghost-vm' } | Should Throw 'does not exist'
        }
        It 'no VBoxManage command was sent for any refused action' {
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope Describe
        }
    }

    Describe 'Start-FleetVm' {
        Mock Write-FleetLog {}
        Mock Get-VmNames { 'lf-web-01' }
        Mock Get-VmExtraData { 'true' } -ParameterFilter { $Key -eq 'LocalFleet/Managed' }

        It 'refuses an incomplete VM' {
            Mock Get-VmExtraData { 'installing' } -ParameterFilter { $Key -eq 'LocalFleet/State' }
            Mock Invoke-VBox {}
            { Start-FleetVm -Name 'lf-web-01' } | Should Throw 'incomplete'
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq 'startvm' }
        }

        It 'refuses to boot when the host lacks free RAM' {
            Mock Get-VmExtraData { 'ready' } -ParameterFilter { $Key -eq 'LocalFleet/State' }
            Mock Get-VmInfo { @{ VMState = 'poweroff'; memory = '2048' } }
            Mock Get-HostResources { [pscustomobject]@{ FreeMemoryMB = 900 } }
            Mock Invoke-VBox {}
            { Start-FleetVm -Name 'lf-web-01' } | Should Throw 'Not enough free RAM'
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq 'startvm' }
        }

        It 'boots headless when everything is in order' {
            Mock Get-VmExtraData { 'ready' } -ParameterFilter { $Key -eq 'LocalFleet/State' }
            Mock Get-VmInfo { @{ VMState = 'poweroff'; memory = '2048' } }
            Mock Get-HostResources { [pscustomobject]@{ FreeMemoryMB = 4000 } }
            Mock Invoke-VBox {}
            { Start-FleetVm -Name 'lf-web-01' } | Should Not Throw
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter {
                $Arguments[0] -eq 'startvm' -and $Arguments -contains 'headless' }
        }

        It 'does nothing when the VM is already running' {
            Mock Get-VmExtraData { 'ready' } -ParameterFilter { $Key -eq 'LocalFleet/State' }
            Mock Get-VmInfo { @{ VMState = 'running'; memory = '2048' } }
            Mock Invoke-VBox {}
            { Start-FleetVm -Name 'lf-web-01' } | Should Not Throw
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It
        }
    }

    Describe 'Stop-FleetVm' {
        Mock Write-FleetLog {}
        Mock Get-VmNames { 'lf-web-01' }
        Mock Get-VmExtraData { 'true' } -ParameterFilter { $Key -eq 'LocalFleet/Managed' }

        It 'does nothing when the VM is already powered off' {
            Mock Get-VmInfo { @{ VMState = 'poweroff' } }
            Mock Invoke-VBox {}
            { Stop-FleetVm -Name 'lf-web-01' } | Should Not Throw
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It
        }

        It 'powers off immediately with -Force' {
            Mock Get-VmInfo { @{ VMState = 'running' } }
            Mock Invoke-VBox {}
            Stop-FleetVm -Name 'lf-web-01' -Force
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter { $Arguments[2] -eq 'poweroff' }
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It -ParameterFilter { $Arguments[2] -eq 'acpipowerbutton' }
        }
    }

    Describe 'Remove-FleetVm' {
        Mock Write-FleetLog {}
        Mock Get-VmNames { 'lf-web-01' }
        Mock Get-VmExtraData { 'true' } -ParameterFilter { $Key -eq 'LocalFleet/Managed' }
        Mock Get-VmExtraData { $null } -ParameterFilter { $Key -eq 'LocalFleet/SshPort' }
        Mock Get-VmInfo { @{ VMState = 'poweroff'; CfgFile = 'C:\VMs\LocalFleet\lf-web-01\lf-web-01.vbox' } }
        Mock Get-HostResources { $fakeHost }

        It 'cancels when the typed confirmation does not match' {
            Mock Read-Host { 'yes' }
            Mock Invoke-VBox {}
            Remove-FleetVm -Name 'lf-web-01'
            Assert-MockCalled Invoke-VBox -Times 0 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq 'unregistervm' }
        }

        It 'deletes when the exact VM name is typed' {
            Mock Read-Host { 'lf-web-01' }
            Mock Invoke-VBox {}
            Remove-FleetVm -Name 'lf-web-01'
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter {
                $Arguments[0] -eq 'unregistervm' -and $Arguments -contains '--delete' }
        }

        It 'deletes without prompting with -Force' {
            Mock Read-Host { throw 'should not prompt' }
            Mock Invoke-VBox {}
            { Remove-FleetVm -Name 'lf-web-01' -Force } | Should Not Throw
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter { $Arguments[0] -eq 'unregistervm' }
        }
    }

    Describe 'Helpers' {
        Mock Write-FleetLog {}

        It 'picks the first SSH port not used by a LocalFleet VM nor by the host' {
            Mock Get-FleetVmNames { 'lf-a' }
            Mock Get-VmExtraData { '2222' }
            Mock Get-NetTCPConnection { [pscustomobject]@{ LocalPort = 2223 } }
            Get-FreeSshPort | Should Be 2224
        }

        It 'ejects only optical media, never the hard disk' {
            Mock Get-VmInfo { @{
                'SATA-0-0' = 'C:\VMs\x\x.vdi'; 'SATA-1-0' = 'C:\ISO\ubuntu.iso'
                'SATA-ImageUUID-1-0' = '1234'; 'SATA-IsEjected-1-0' = 'off' } }
            Mock Invoke-VBox {}
            Dismount-VmIso -Name 'x'
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It
            Assert-MockCalled Invoke-VBox -Times 1 -Exactly -Scope It -ParameterFilter {
                ($Arguments -join ' ') -eq 'storageattach x --storagectl SATA --port 1 --device 0 --medium emptydrive' }
        }

        It 'builds an autoinstall file that powers off and installs SSH with the given key' {
            $file = Join-Path $TestDrive 'user-data'
            New-AutoinstallTemplate -Path $file -PublicKey 'ssh-ed25519 AAAATEST localfleet'
            $text = Get-Content -Raw $file
            $text | Should Match 'shutdown: poweroff'
            $text | Should Not Match 'shutdown: reboot'
            $text | Should Match 'install-server: true'
            $text | Should Match 'allow-pw: false'
            $text | Should Match 'ssh-ed25519 AAAATEST localfleet'
        }
    }
}
