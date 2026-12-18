# 🛠️ Enterprise Patching Runbook & Validation Toolkit (Windows & Linux)
Script Linting & Validation Platform Automation License

An operational runbook and lightweight Pre-Flight & Post-Patch Validation Toolkit for Windows Server and Enterprise Linux (SLES/openSUSE, RHEL, Oracle Linux, AlmaLinux, Ubuntu/Debian). Built for systems engineers handling out-of-band critical CVEs, standalone hosts, or troubleshooting failed jobs from central patch management platforms (WSUS, Tanium, SUSE Manager, Satellite).

## 📑 Table of Contents
1. Operational Mindset & Lifecycle
2. End-to-End Patching Workflow (SOP)
3. Cross-Platform Command Matrix
4. Windows Server Patching Playbook
5. Enterprise Linux Patching Playbook
6. Validation Scripts (Pre-Flight & Post-Patch)
7. Example Console Output
8. Troubleshooting & Recovery Matrix
9. KPIs & Golden Rules

## 🔁 Operational Mindset & Lifecycle
Even in automated enterprise environments, CLI mastery is critical when emergency zero-day patches drop or central agents stall. Verified backups, VM snapshots, and logs are non-negotiable.

- **Mainstream Support:** Feature updates, bug fixes, and security patches.
- **Extended Support:** Security patches only; plan OS upgrades before expiration.
- **End-of-Life (EOL):** No vendor patches; requires Extended Security Updates (ESU) or migration.
- **Lifecycle Reference:** [endoflife.date](https://endoflife.date)

### Critical Patch Prioritization
Treat updates as Out-of-Band / Emergency when they:
- Address actively exploited zero-days or vulnerabilities with CVSS >= 7.0.
- Mitigate Remote Code Execution (RCE) vectors.
- Patch kernel or local privilege escalation flaws.

## 🔄 End-to-End Patching Workflow (SOP)
1. **Pre-Flight:** Run `Invoke-PrePatchCheck.ps1` or `pre-patch-check.sh` to verify disk space (`/boot` and `C:\`), active package lock holders, pending reboots, and baseline service health.
2. **Protection:** Confirm a recent, verified backup (e.g., Commvault) and take a hypervisor snapshot (VMware/Hyper-V) before touching production workloads.
3. **Execution:** Deploy updates in rings (Dev/Test -> Staging -> Production).
4. **Post-Patch Verification:** Reboot if required, run `Invoke-PostPatchCheck.ps1` or `post-patch-check.sh`, inspect stale libraries (`zypper ps -s`), and validate application endpoints.
5. **Sign-Off / Rollback:** Export the post-patch report (UTF-8 without BOM on Windows, `--report` / `--report-dir` on Linux) for the Change Ticket, or trigger rollback within the maintenance window if validation fails.

## ⚡ Cross-Platform Command Matrix
| Action | Windows (PowerShell / CMD) | Debian / Ubuntu | RHEL / Oracle / Alma | SUSE (SLES / openSUSE) |
| :--- | :--- | :--- | :--- | :--- |
| Refresh & List | `Get-WindowsUpdate` | `apt update && apt list --upgradable` | `dnf check-update` | `zypper refresh && zypper lu` |
| Install Updates | `Install-WindowsUpdate -AcceptAll` | `apt upgrade -y` | `dnf update -y` | `zypper update -y` |
| Hold / Lock Pkg | Hide via `PSWindowsUpdate` | `apt-mark hold <pkg>` | `dnf versionlock add <pkg>` | `zypper al <pkg>` |
| Patch History | `Get-HotFix` | `/var/log/apt/history.log` | `dnf history` | `/var/log/zypp/history` |
| Rollback | `wusa /uninstall /kb:XXXXXXX` | `apt install <pkg>=<ver>` | `dnf history undo <ID>` | `zypper in --oldpackage <pkg>` |
| Reboot / Restart Check | CBS / WindowsUpdate Registry | `/var/run/reboot-required` | `needs-restarting -r` | `zypper ps -s` |

## 🔷 Windows Server Patching Playbook
### 1. Discovery & Status
Get-HotFix                                      # List installed KBs
systeminfo | findstr /B /C:"OS Name" /C:"OS Version"
sconfig                                         # Interactive configuration for Server Core
Get-WindowsUpdateLog                            # Merge ETL traces into readable WindowsUpdate.log

### 2. Installation
# Using PSWindowsUpdate module
Get-WindowsUpdate -MicrosoftUpdate
Install-WindowsUpdate -MicrosoftUpdate -AcceptAll -AutoReboot

# Trigger native Windows Update scan (Server 2016+)
usoclient StartScan

:: Offline / standalone .msu installation
wusa.exe C:\Temp\KB5034122.msu /quiet /norestart

### 3. Verification & Rollback
- **Logs:** Event Viewer > Windows Logs > Setup and `C:\Windows\Logs\CBS\CBS.log`
- **Rollback:**
wusa.exe /uninstall /kb:5034122 /quiet /norestart

## 🐧 Enterprise Linux Patching Playbook
### Ubuntu / Debian
sudo apt update && sudo apt list --upgradable
sudo apt upgrade -y
sudo apt-mark hold <package>                     # Pin critical package version

### RHEL / Oracle Linux / AlmaLinux
sudo dnf check-update
sudo dnf update -y
sudo dnf history                                # Review transaction IDs
sudo dnf history undo <ID>                      # Rollback specific transaction

### SUSE Linux Enterprise (SLES / openSUSE)
sudo zypper refresh
sudo zypper update -y
sudo zypper al <package>                        # Lock package
sudo zypper ps -s                               # Identify processes holding deleted libraries

## 🧪 Validation Scripts (Pre-Flight & Post-Patch)
All validation scripts in `/scripts` are read-only by default, keep `catch` blocks lint-clean (`Write-Verbose` for `PSScriptAnalyzer` `PSAvoidUsingEmptyCatchBlock`), guard `exit` for interactive/paste sessions, and return standard exit codes (`0` = Passed, `1` = Blocking issues detected).

### Windows Server (PowerShell)
# Before maintenance window
.\scripts\Invoke-PrePatchCheck.ps1 -MinFreeSpaceGB 15

# After maintenance window & reboot (interactive Y/N prompt for Desktop\PatchReports)
.\scripts\Invoke-PostPatchCheck.ps1

# Non-interactive export (UTF-8 without BOM) & CI/automation mode
.\scripts\Invoke-PostPatchCheck.ps1 -ReportPath "C:\Temp\post-patch.txt" -NoPause

### Enterprise Linux (Bash)
chmod +x scripts/*.sh

# Before maintenance window (active lock checks via fuser/PID, tabular output)
sudo ./scripts/pre-patch-check.sh

# After maintenance window & reboot (tabular output, VM mcelog.service as WARN)
sudo ./scripts/post-patch-check.sh --report --report-dir /var/log/patch-reports
sudo ./scripts/post-patch-check.sh --no-color

### CI & Screenshot Hygiene
- Confirm green CI checks in `.github/workflows/lint.yml` (`PSScriptAnalyzer` + `ShellCheck`).
- Do not attach screenshots exposing public IPs or internal/cloud node names (e.g., `EC2AMAZ-...`).

## 🖥️ Example Console Output
STATUS | CHECK                 | DETAILS
-------+-----------------------+----------------------------------------------------------
PASS   | OS Release            | SUSE Linux Enterprise Server 15 SP5
PASS   | Active Kernel         | 5.14.21-150500.55.83-default
PASS   | Kernel Alignment      | Running latest installed kernel
PASS   | Package Locks         | No active lock holders detected
WARN   | Hardware Telemetry    | mcelog.service inactive on VM guest (expected)
PASS   | Stale Libraries       | 0 processes holding deleted libraries (zypper ps)
PASS   | Systemd Services      | 0 failed units

## 📉 Troubleshooting & Recovery Matrix
| Platform | Symptom / Failure | Diagnostic & Remediation Commands |
| :--- | :--- | :--- |
| Windows | Corrupted component store / failed KB | `sfc /scannow` followed by `DISM /Online /Cleanup-Image /RestoreHealth` |
| Windows | Windows Update stuck downloading | `net stop wuauserv && net stop bits` -> clear `C:\Windows\SoftwareDistribution\Download\*` -> restart services |
| Debian/Ubuntu | Interrupted `dpkg` / broken dependencies | `sudo dpkg --configure -a && sudo apt --fix-broken install` |
| RHEL/Oracle | Corrupted RPM database or stale cache | `sudo rm -f /var/lib/rpm/__db* && sudo rpm --rebuilddb && sudo dnf clean all` |
| SUSE | Repository metadata mismatch / broken deps | `sudo zypper clean --all && sudo zypper refresh && sudo zypper verify` |

## 📊 KPIs & Golden Rules
### Trackable Operational Metrics
- **Patch Success Rate:** Percentage of hosts patched cleanly without rollback.
- **Mean Time to Patch (MTTP):** Average execution duration per maintenance window.
- **Critical CVE Remediation SLA:** Time elapsed from vendor release to production deployment.
- **Post-Patch Incident Rate:** Service disruptions attributed to recent updates.

### Common Pitfalls to Avoid
- Patching without a VM snapshot or verified backup.
- Ignoring `/boot` or `C:\` free space before kernel/cumulative updates.
- Skipping vendor release notes and known-issue advisories.
- Forgetting to restart services holding old libraries (`zypper ps -s`).

> **The Patcher's Golden Rule:** Plan. Snapshot. Validate. Patch. Verify. And never patch production on a Friday.
