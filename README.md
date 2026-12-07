# LocalFleet

Automated creation and lifecycle management of local VirtualBox virtual machines, written in PowerShell.
One command creates a VM with validated CPU, RAM, disk and NAT networking, installs Ubuntu Server 24.04 LTS
unattended, and makes the VM reachable over SSH. The other commands start, stop, inspect and destroy the VM,
and they refuse to touch any VM that LocalFleet did not create.

Academic mini-project, *Virtualisation & Cloud* module, subject 23: *Automatisation de création de VM*.

![Architecture](docs/architecture.svg)

## Features

| Requirement | How LocalFleet handles it |
|---|---|
| Parameterised creation | `-Name -Cpus -MemoryMB -DiskGB -IsoPath`, defaults in `config/default.psd1` |
| Hardware, storage, network | `VBoxManage createvm/modifyvm/storagectl/createmedium/storageattach`; SATA disk + DVD, NAT NIC with SSH forward bound to `127.0.0.1` |
| Ubuntu installation | `VBoxManage unattended install` (Ubuntu autoinstall), headless, powers off when done; ISO then ejected and boot switched to disk |
| Lifecycle | `create`, `start`, `stop`, `status`, `destroy`, `ssh` |
| Duplicate detection | Re-running `create` for an existing, complete VM changes nothing and exits 0 |
| Input validation | Name pattern, CPU ≤ half the host threads, RAM 1024 MB to half the host RAM, disk 10–100 GB and ≤ free space, ISO must exist |
| Ownership | Every LocalFleet VM carries the VirtualBox extradata `LocalFleet/Managed=true` and sits in group `/LocalFleet`. Other VMs are never modified |
| Destructive actions | `destroy` asks you to type the VM name (`-Force` skips the prompt for scripts) |
| Incomplete provisioning | Hardware failures are rolled back automatically. An interrupted install leaves the VM marked `INCOMPLETE`; `start` and `create` refuse it, `destroy` removes it |
| Host safety | `start` refuses to boot when the host has less free RAM than the VM needs |
| Logs | Every VBoxManage call and result goes to `logs/localfleet-YYYYMMDD.log` |

## Requirements

* Windows 10/11 with Windows PowerShell 5.1
* VirtualBox 7.x (tested with 7.2.22); `VBoxManage` does not need to be on `PATH`
* Windows OpenSSH client (`ssh`, `ssh-keygen`; built into Windows 10)
* Ubuntu Server 24.04 LTS ISO, e.g. `ubuntu-24.04.5-live-server-amd64.iso`
* Pester 3.4 for the unit tests (ships with Windows 10)

Download and verify the ISO:

```powershell
New-Item -ItemType Directory -Force C:\ISO
curl.exe -L -o C:\ISO\ubuntu-24.04.5-live-server-amd64.iso https://releases.ubuntu.com/24.04/ubuntu-24.04.5-live-server-amd64.iso
curl.exe -s https://releases.ubuntu.com/24.04/SHA256SUMS | Select-String 'live-server-amd64'
(Get-FileHash C:\ISO\ubuntu-24.04.5-live-server-amd64.iso -Algorithm SHA256).Hash
```

If script execution is disabled on your account, allow local scripts once:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

## Usage

```powershell
.\localfleet.ps1 create                                  # VM from config/default.psd1, Ubuntu installed unattended
.\localfleet.ps1 create -Name lf-db-01 -Cpus 1 -MemoryMB 1536 -DiskGB 15
.\localfleet.ps1 create -Name lf-lab-01 -NoInstall       # hardware only, ISO attached for a manual install
.\localfleet.ps1 start  -Name lf-web-01 -Wait            # boot headless, wait until SSH answers
.\localfleet.ps1 ssh    -Name lf-web-01 -Run 'hostnamectl'
.\localfleet.ps1 ssh    -Name lf-web-01                  # interactive shell
.\localfleet.ps1 status                                  # all LocalFleet VMs
.\localfleet.ps1 stop   -Name lf-web-01                  # ACPI shutdown, forced after 90 s (-Force: immediate)
.\localfleet.ps1 destroy -Name lf-web-01                 # asks you to type the name
```

Exit code is `0` on success and `1` on any refused or failed operation.

Guest access: user `fleet`, SSH key only (password login over SSH is disabled). The key pair is generated once in
`.secrets/` (git-ignored). A random console password for each VM is stored in `.secrets/<vm>.password`.

## Project layout

```
localfleet.ps1              CLI entry point
src/LocalFleet.psm1         validation, VBoxManage wrapper, ownership, provisioning, lifecycle
config/default.psd1         default VM specification
tests/LocalFleet.Tests.ps1  Pester unit tests (VBoxManage mocked)
tests/Invoke-Lifecycle.ps1  real integration test on disposable VMs
tests/Invoke-GuestCheck.ps1 real check of an installed guest over SSH
docs/                       architecture diagram and genuine execution evidence
```

## Tests

```powershell
Invoke-Pester .\tests\LocalFleet.Tests.ps1      # unit tests, mocked, a few seconds
.\tests\Invoke-Lifecycle.ps1                    # real VirtualBox, disposable VM lf-test-01, a few minutes
.\tests\Invoke-GuestCheck.ps1 -Name lf-web-01   # real guest checks over SSH (VM must be installed)
```

The unit tests check decisions with VBoxManage mocked; they are not evidence of real provisioning.
The two other scripts drive real VirtualBox and print PASS/FAIL per check.
