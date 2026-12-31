# Server Patching SOP & Validation Toolkit

[![Script Linting & Validation](https://github.com/stathislag/patching-validation-toolkit/actions/workflows/lint.yml/badge.svg)](https://github.com/stathislag/patching-validation-toolkit/actions/workflows/lint.yml)
[![Script Tests](https://github.com/stathislag/patching-validation-toolkit/actions/workflows/test.yml/badge.svg)](https://github.com/stathislag/patching-validation-toolkit/actions/workflows/test.yml)
![Platform](https://img.shields.io/badge/Platform-Windows%20Server%20%7C%20Linux-0078D6?style=flat-square)
![License](https://img.shields.io/badge/License-MIT-lightgrey?style=flat-square)

A step-by-step procedure for patching **Windows Server** and **Linux** (SLES, RHEL, Oracle Linux, AlmaLinux, Ubuntu, Debian). It is made for emergency patches, standalone servers, and servers where the central tool (Tanium, WSUS, SUSE Manager, Satellite) failed.

Every check can be done in two ways:

- 🖐️ **Manual:** run the commands yourself and compare with the expected result.
- ⚡ **Script:** run one script that does most of the checks for you. The second script also shows **what changed** since the first one.

```text
1. Pre-check  →  2. Protect  →  3. Patch  →  4. Reboot & verify  →  5. Close or roll back
```

> [!WARNING]
> **Use at your own risk.** The author is not responsible for any damage, downtime or data loss caused by the scripts, the playbooks or the commands in this guide. Everything is provided "as is", without warranty of any kind. See [LICENSE](LICENSE).
>
> Test on a non-production server first, have a working backup, and follow your company's change process. Some commands here, such as the rollback steps, change the server.

## Contents

- [Quick start](#quick-start)
- [Step 1: Pre-check](#step-1-pre-check)
- [Step 2: Protect](#step-2-protect)
- [Step 3: Patch](#step-3-patch)
- [Step 4: Reboot and verify](#step-4-reboot-and-verify)
- [Step 5: Close or roll back](#step-5-close-or-roll-back)
- [Many servers at once (Ansible)](#many-servers-at-once-ansible)
- [Script reference](#script-reference)
- [Troubleshooting](#troubleshooting)
- [Planning notes](#planning-notes)
- [What comes next](#what-comes-next)

---

## Quick start

```bash
git clone https://github.com/stathislag/patching-validation-toolkit.git
cd patching-validation-toolkit
```

| | Before patching | After the reboot |
| :--- | :--- | :--- |
| **Windows** (PowerShell as Administrator) | `.\scripts\Invoke-PrePatchCheck.ps1` | `.\scripts\Invoke-PostPatchCheck.ps1 -ExportReport` |
| **Linux** | `sudo ./scripts/pre-patch-check.sh` | `sudo ./scripts/post-patch-check.sh --report` |

The scripts only check the server. They do not install patches, restart services or reboot. The only thing they write is the saved state (the baseline) and the report. Try them on a test server first.

---

## Step 1: Pre-check

**Goal:** make sure the server is healthy before you change anything. Write down what is already broken, so you do not blame the patch for it later.

### 🖐️ Manual: Windows

| Check | Command | Expected | If not |
| :--- | :--- | :--- | :--- |
| Build and last boot | `Get-CimInstance Win32_OperatingSystem \| Select-Object Caption, BuildNumber, LastBootUpTime` | Up for less than 60 days | Plan a reboot before patching |
| Disk space | `Get-Volume -DriveLetter C` | 15 GB free or more | Below 5 GB: stop and clean up |
| Pending reboot (CBS) | `Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'` | `False` | Reboot first |
| Pending reboot (Windows Update) | `Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'` | `False` | Reboot first |
| Running installers | `Get-Process TiWorker, wusa, dism -ErrorAction SilentlyContinue` | No output | Wait until they finish |
| Update services | `Get-Service wuauserv, bits, cryptsvc, TrustedInstaller \| Select-Object Name, Status, StartType` | None is `Disabled` (stopped is fine) | Enable the service |
| Stopped services | `Get-CimInstance Win32_Service -Filter "StartMode='Auto' AND State<>'Running'"` | Nothing important | Write them down for step 4 |
| Time sync | `w32tm /query /source` | A domain controller or NTP server | Fix time sync |
| Cluster | `Get-Service ClusSvc -ErrorAction SilentlyContinue` | No output, or not running | Drain it: `Suspend-ClusterNode -Drain` |
| Last updates | `Get-HotFix \| Sort-Object InstalledOn -Descending \| Select-Object -First 5` | Updated in the last 45 days | Check why it missed a cycle |

### 🖐️ Manual: Linux

| Check | Command | Expected | If not |
| :--- | :--- | :--- | :--- |
| Kernel and uptime | `uname -r; uptime` | Write them down for step 4 | |
| Disk space | `df -h / /boot /var` | `/` 5 GB, `/boot` 300 MB, `/var` 3 GB free or more | Below 2 GB, 150 MB or 1 GB: stop and clean up |
| Memory | `free -h` | 10% available or more | Find what uses it |
| Package manager in use | `ps -C zypper,dnf,yum,apt,dpkg` | No processes listed | Wait until it finishes |
| Pending reboot (SUSE) | `sudo zypper needs-rebooting` | No reboot needed | Reboot first |
| Pending reboot (RHEL family) | `sudo needs-restarting -r` | No reboot needed | Reboot first |
| Pending reboot (Debian/Ubuntu) | `ls /run/reboot-required` | File not found | Reboot first |
| Failed services | `systemctl --failed` | 0 units | Write them down for step 4 |
| Time sync | `timedatectl` | `System clock synchronized: yes` | Fix time sync |
| Repositories (not in the script) | `sudo zypper refresh`, `sudo dnf makecache` or `sudo apt update` | No errors | Fix the repository or proxy |

### ⚡ With the script

**Windows**

```powershell
.\scripts\Invoke-PrePatchCheck.ps1
```

<img src="docs/images/windows-pre-check.svg" width="720" alt="Sample output of the Windows pre-patch check, with one warning for a service that is already stopped">

**Linux**

```bash
sudo ./scripts/pre-patch-check.sh
```

<img src="docs/images/linux-pre-check.svg" width="720" alt="Sample output of the Linux pre-patch check, with one warning for a service that has already failed">

*The images in this guide show sample data.*

The script also saves a **baseline**: the running services, the kernel or build, and the free space. The post-patch script in step 4 compares with it.

> **The first baseline is safe.** If someone runs the script again within 24 hours, it keeps the first baseline and shows a `WARN`. To replace it on purpose, use `-NewBaseline` or `--new-baseline`. The old one stays next to it as `baseline.previous`.

> **Go or no-go:** any `FAIL` means stop and fix it first. Read every `WARN` and decide. If all is `PASS`, continue.

---

## Step 2: Protect

**Goal:** have a way back before you touch the server. The scripts do not check this step.

- [ ] The last backup finished without errors, and you know how to restore it.
- [ ] Databases (SQL Server, SAP HANA, Oracle) have their own database backup. A VM snapshot does not replace it.
- [ ] A VM snapshot is taken, if this server type allows it.
- [ ] On SLES with Btrfs, `sudo snapper list` shows recent snapshots.
- [ ] The change is approved, and the application owner knows the time window.
- [ ] You have console access, in case the server does not come back on the network.

---

## Step 3: Patch

**Goal:** install the updates and keep control of the reboot. Go in rings: **Test → Staging → Production**.

### Windows

```powershell
# One time only: install the module from the PowerShell Gallery
Install-Module PSWindowsUpdate -Scope AllUsers

Get-WindowsUpdate                                    # See what will be installed
Install-WindowsUpdate -AcceptAll -IgnoreReboot       # Install now, reboot in step 4
```

For a single update downloaded from the Microsoft Update Catalog:

```powershell
wusa.exe C:\Temp\<update>.msu /quiet /norestart
```

### Linux

| | See what is available | Install |
| :--- | :--- | :--- |
| **SLES** | `sudo zypper list-patches` | `sudo zypper patch` |
| **openSUSE Leap** | `sudo zypper list-updates` | `sudo zypper update` |
| **RHEL / Oracle / Alma** | `sudo dnf check-update` | `sudo dnf update` |
| **Debian / Ubuntu** | `sudo apt update && apt list --upgradable` | `sudo apt upgrade` |

If `zypper patch` updates zypper itself, it asks you to run it again. Do that before the reboot.

To keep a package at its current version:

| SUSE | RHEL family (needs the versionlock plugin) | Debian / Ubuntu |
| :--- | :--- | :--- |
| `sudo zypper addlock <pkg>` | `sudo dnf versionlock add <pkg>` | `sudo apt-mark hold <pkg>` |

---

## Step 4: Reboot and verify

**Goal:** prove that the patch is installed and the server works.

```powershell
Restart-Computer          # Windows
```

```bash
sudo systemctl reboot     # Linux
```

### 🖐️ Manual: Windows

| Check | Command | Expected | If not |
| :--- | :--- | :--- | :--- |
| Reboot happened | `(Get-CimInstance Win32_OperatingSystem).LastBootUpTime` | Time of your reboot | Reboot again |
| Pending reboot | The two `Test-Path` commands from step 1 | `False` | Reboot again |
| New updates | `Get-HotFix \| Sort-Object InstalledOn -Descending \| Select-Object -First 5` | Today's KBs | Look for failed updates |
| Failed updates | `Get-WinEvent -FilterHashtable @{LogName='System'; ProviderName='Microsoft-Windows-WindowsUpdateClient'; Id=20; StartTime=(Get-Date).AddDays(-1)}` | "No events were found" | See [Troubleshooting](#troubleshooting) |
| Unexpected shutdowns | `Get-WinEvent -FilterHashtable @{LogName='System'; Id=41,6008; StartTime=(Get-Date).AddDays(-1)}` | "No events were found" | Check the System log for a crash |
| Stopped services | `Get-CimInstance Win32_Service -Filter "StartMode='Auto' AND State<>'Running'"` | Same as step 1 | Start the service and check its log |
| Disk space | `Get-Volume -DriveLetter C` | 15 GB free or more | Clean up |

### 🖐️ Manual: Linux

| Check | Command | Expected | If not |
| :--- | :--- | :--- | :--- |
| Reboot happened | `uptime` | A few minutes | Reboot again |
| New kernel is running | `uname -r; ls /boot/vmlinuz-*` | Running the newest one | Check the GRUB default entry |
| Pending reboot | The command from step 1 | No reboot needed | Reboot again |
| Old libraries in use (SUSE) | `sudo zypper ps -s` | No processes | Restart the listed services |
| Failed services | `systemctl --failed` | Same as step 1 | `journalctl -u <service> -b` |
| Boot errors (not in the script) | `sudo journalctl -p err -b` | Nothing new | Investigate before closing |

### ⚡ With the script

The script compares with the baseline from step 1 and lists only the services that need attention:

| Result | Meaning |
| :--- | :--- |
| `FAIL` Running before, not running now | It stopped during the change. Look at this first |
| `WARN` Already stopped / already failed before patching | It was broken before you started |
| `PASS` | Everything that ran before is running again |

It tells you **which** service stopped, not **why**. For the reason, check its log: `journalctl -u <service> -b` on Linux, or Event Viewer on Windows.

**Windows** (saves a report for the change ticket)

```powershell
.\scripts\Invoke-PostPatchCheck.ps1 -ExportReport
```

<img src="docs/images/windows-post-check.svg" width="720" alt="Sample output of the Windows post-patch check: one service stopped during patching and one was already stopped">

**Linux** (saves a report for the change ticket)

```bash
sudo ./scripts/post-patch-check.sh --report
```

<img src="docs/images/linux-post-check.svg" width="720" alt="Sample output of the Linux post-patch check: nginx stopped during patching and backup-agent had already failed">

> **Always do this one by hand:** open the application, or ask its owner to test it. A healthy server does not prove a healthy application.

---

## Step 5: Close or roll back

### Everything works

- [ ] Attach the report, or your manual results, to the change ticket.
- [ ] Turn monitoring alerts back on.
- [ ] Resume the cluster node, if you drained it: `Resume-ClusterNode -Failback Immediate`
- [ ] Delete the VM snapshot after the agreed waiting time.

### Something is broken

Roll back while you are still inside the maintenance window.

| Platform | Command | Notes |
| :--- | :--- | :--- |
| **Windows**, cumulative update | `dism /online /get-packages /format:table`<br>`dism /online /remove-package /packagename:<name>` | `wusa /uninstall` does not work when the update also contains a servicing stack update |
| **Windows**, single KB | `wusa /uninstall /kb:<number> /norestart` | |
| **SLES** with Btrfs | `sudo snapper rollback <number>`, then reboot | Use the snapshot from before the patch |
| **SUSE**, one package | `sudo zypper install --oldpackage <pkg>=<version>` | |
| **RHEL family** | `sudo dnf history`, then `sudo dnf history undo <ID>` | The old packages must still be in a repository |
| **Debian / Ubuntu** | `sudo apt install <pkg>=<version>` | |
| **Linux**, bad kernel | Choose the previous kernel in the GRUB menu | Usually the fastest fix |

> **Careful with VM snapshots:** going back to one loses everything written after it. On databases, check with the owner first.

---

## Many servers at once (Ansible)

The [`ansible`](ansible/README.md) folder runs the same scripts on a list of Windows and Linux servers and shows one summary:

```text
FAIL  linux-srv01.example.com
      [FAIL] nginx.service : Running before, not running now (see: journalctl -u nginx.service -b)
PASS  linux-srv02.example.com
ERROR win-srv01.example.com
      Connection refused
```

It only runs the checks. It does not install patches or reboot.

---

## Script reference

| Result | Meaning | Exit code |
| :--- | :--- | :--- |
| `PASS` | Looks good | `0` |
| `WARN` | A person should look at it | `0` |
| `FAIL` | Blocks the change | `1` |

A server with only `WARN` results still returns `0`. The Linux scripts return `2` for an unknown option.

| Script | Options (default) |
| :--- | :--- |
| `Invoke-PrePatchCheck.ps1` | `-MinFreeSpaceGB` (15), `-CriticalFreeSpaceGB` (5), `-MaxPatchAgeDays` (45), `-ExcludeServices`, `-NewBaseline`, `-NoPause` |
| `Invoke-PostPatchCheck.ps1` | `-MaxUptimeHours` (24), `-HoursBack` (24), `-MinFreeSpaceGB` (15), `-CriticalFreeSpaceGB` (5), `-ExcludeServices`, `-ExportReport`, `-ReportPath`, `-NoPause` |
| `pre-patch-check.sh` | `--no-color`, `--new-baseline` |
| `post-patch-check.sh` | `--no-color`, `--report`, `--report-dir DIR` |

The baseline is saved in `C:\ProgramData\PatchCheck\baseline.json` on Windows and `/var/lib/patch-check/baseline.txt` on Linux. Without it, or if it is older than 7 days, the post-patch script shows a `WARN`.

For Tanium or any other automated run, add `-NoPause` so the Windows scripts do not wait for a key:

```powershell
.\scripts\Invoke-PostPatchCheck.ps1 -NoPause -ExportReport -ReportPath C:\Temp\PatchReports
```

### Automated tests

Every change runs the scripts on GitHub: Windows Server 2022 and 2025 (PowerShell 5.1 and 7) Ubuntu, openSUSE Leap, Oracle Linux, AlmaLinux and Debian. A test stops a service and checks that the script reports it. openSUSE, Oracle, AlmaLinux and Debian run in containers. The Ansible playbooks run against Ubuntu over SSH and Windows Server 2025 over WinRM. A real patch and reboot is not tested.

---

## Troubleshooting

| Platform | Problem | What to do |
| :--- | :--- | :--- |
| **Windows** | Update fails, or damaged system files | `DISM /Online /Cleanup-Image /RestoreHealth` first, then `sfc /scannow` |
| **Windows** | Downloads are stuck | Stop `wuauserv` and `bits`, delete the contents of `C:\Windows\SoftwareDistribution\Download`, start them again |
| **Windows** | You need the details | `C:\Windows\Logs\CBS\CBS.log`, or `Get-WindowsUpdateLog` |
| **SUSE** | Repository or dependency errors | `sudo zypper clean --all && sudo zypper refresh && sudo zypper verify` |
| **RHEL family** | Damaged RPM database | Back up `/var/lib/rpm`, then `sudo rpm --rebuilddb && sudo dnf clean all` |
| **Debian / Ubuntu** | Interrupted installation | `sudo dpkg --configure -a && sudo apt --fix-broken install` |
| **Linux** | You need the history | `/var/log/zypp/history`, `dnf history` or `/var/log/apt/history.log` |

---

## Planning notes

**Patch now, outside the normal cycle, when a vulnerability:**

- is in the [CISA Known Exploited Vulnerabilities](https://www.cisa.gov/known-exploited-vulnerabilities-catalog) list, or
- has a CVSS score of 9.0 or higher and the server is exposed to it.

**Check support dates** on [endoflife.date](https://endoflife.date). A server without vendor support gets no patches, so it needs an upgrade plan or paid extended support.

**Numbers worth tracking:** patch success rate, time from release to production for critical patches, and incidents caused by patching.

> **House rule:** Plan. Snapshot. Validate. Patch. Verify. And never patch production on a Friday.

---

## What comes next

- [ ] Wait for the services to start after a reboot, before checking them
- [ ] An optional Ansible playbook that also installs the updates and reboots, with a confirmation first
- [ ] One HTML report for all servers

**What broke after your last reboot?** If a script can catch it, I would like to add it. [Share your idea](https://github.com/stathislag/patching-validation-toolkit/issues/new?template=new_check.yml), or see [how to contribute](CONTRIBUTING.md).

If this saves you time during a maintenance window, a ⭐ helps other people find it.

## Repository layout

| Folder | What is in it |
| :--- | :--- |
| [`scripts`](scripts) | The four check scripts. They work on their own |
| [`ansible`](ansible) | Playbooks that run the scripts on many servers |
| [`tests`](tests) | Tests that GitHub runs on every change |
| [`docs/images`](docs/images) | Sample output used in this guide |

## License

[MIT](LICENSE)
