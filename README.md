# 🛠️ Enterprise Patching Runbook & Validation Toolkit (Windows & Linux)

![Platform](https://img.shields.io/badge/Platform-Windows%20Server%20%7C%20Enterprise%20Linux-0078D6?style=flat-square)
![Automation](https://img.shields.io/badge/Scripts-PowerShell%20%7C%20Bash-2EA44F?style=flat-square)
![Focus](https://img.shields.io/badge/Focus-Change%20Management%20%26%20Incident%20Prevention-orange?style=flat-square)

An operational runbook and lightweight pre-flight validation toolkit for **Windows Server** and **Enterprise Linux** (RHEL, Oracle Linux, SUSE, Ubuntu/Debian). Built for systems engineers handling **out-of-band critical CVEs**, standalone hosts, or troubleshooting failed jobs from central patch management platforms (WSUS, Tanium, SUSE Manager, Satellite).

---

## 📑 Table of Contents
1. [Operational Mindset & Lifecycle](#-operational-mindset--lifecycle)
2. [End-to-End Patching Workflow (SOP)](#-end-to-end-patching-workflow-sop)
3. [Cross-Platform Command Matrix](#-cross-platform-command-matrix)
4. [Windows Server Patching Playbook](#-windows-server-patching-playbook)
5. [Enterprise Linux Patching Playbook](#-enterprise-linux-patching-playbook)
6. [Pre-Flight Validation Scripts](#-pre-flight-validation-scripts)
7. [Troubleshooting & Recovery Matrix](#-troubleshooting--recovery-matrix)
8. [KPIs & Golden Rules](#-kpis--golden-rules)

---

## 🔁 Operational Mindset & Lifecycle

Even in automated enterprise environments, CLI mastery is critical when emergency zero-day patches drop or central agents stall. **Verified backups, VM snapshots, and logs are non-negotiable.**

* **Mainstream Support:** Feature updates, bug fixes, and security patches.
* **Extended Support:** Security patches only; plan OS upgrades before expiration.
* **End-of-Life (EOL):** No vendor patches; requires Extended Security Updates (ESU) or migration.
* **Lifecycle Reference:** [endoflife.date](https://endoflife.date)

### Critical Patch Prioritization
Treat updates as **Out-of-Band / Emergency** when they:
* Address actively exploited **zero-days** or vulnerabilities with **CVSS ≥ 7.0**.
* Mitigate **Remote Code Execution (RCE)** vectors.
* Patch **kernel** or **local privilege escalation** flaws.

---

## 🔄 End-to-End Patching Workflow (SOP)

```text
[1. Pre-Flight] ──▶ [2. Protect] ──▶ [3. Execute] ──▶ [4. Verify] ──▶ [5. Sign-Off]
 Disk / Uptime      VM Snapshot /    Install KBs /    Reboot / Logs    Close Change
 Pending Reboot     Backup Check     Packages         Service Health   & Update CMDB
```

1. **Pre-Flight Check:** Run the validation scripts (`scripts/`) to verify disk space (`/boot` and `C:\`), pending reboots, and baseline service health.
2. **Protection:** Confirm a recent, verified backup (e.g., Commvault) and take a hypervisor snapshot (VMware/Hyper-V) before touching production workloads.
3. **Execution:** Deploy updates in rings (Dev/Test → Staging → Production).
4. **Verification:** Reboot if required, inspect setup/package logs, check for stale libraries (`zypper ps -s`), and validate application endpoints.
5. **Rollback (If Needed):** Uninstall offending KBs, downgrade packages via transaction history, or revert snapshot within the approved maintenance window.

---

## ⚡ Cross-Platform Command Matrix

| Action | Windows (PowerShell / CMD) | Debian / Ubuntu | RHEL / Oracle / Alma | SUSE (SLES / openSUSE) |
| :--- | :--- | :--- | :--- | :--- |
| **Refresh & List** | `Get-WindowsUpdate` | `apt update && apt list --upgradable` | `dnf check-update` | `zypper refresh && zypper lu` |
| **Install Updates** | `Install-WindowsUpdate -AcceptAll` | `apt upgrade -y` | `dnf update -y` | `zypper update -y` |
| **Hold / Lock Pkg** | Hide via `PSWindowsUpdate` | `apt-mark hold <pkg>` | `dnf versionlock add <pkg>` | `zypper al <pkg>` |
| **Patch History** | `Get-HotFix` | `/var/log/apt/history.log` | `dnf history` | `/var/log/zypp/history` |
| **Rollback** | `wusa /uninstall /kb:XXXXXXX` | `apt install <pkg>=<ver>` | `dnf history undo <ID>` | `zypper in --oldpackage <pkg>` |
| **Reboot / Restart Check** | CBS / WindowsUpdate Registry | `/var/run/reboot-required` | `needs-restarting -r` | `zypper ps -s` |

---

## 🔷 Windows Server Patching Playbook

### 1. Discovery & Status
```powershell
Get-HotFix                                      # List installed KBs
systeminfo | findstr /B /C:"OS Name" /C:"OS Version"
sconfig                                         # Interactive configuration for Server Core
Get-WindowsUpdateLog                            # Merge ETL traces into readable WindowsUpdate.log
```

### 2. Installation
```powershell
# Using PSWindowsUpdate module
Get-WindowsUpdate -MicrosoftUpdate
Install-WindowsUpdate -MicrosoftUpdate -AcceptAll -AutoReboot

# Trigger native Windows Update scan (Server 2016+)
usoclient StartScan
```
```cmd
:: Offline / standalone .msu installation
wusa.exe C:\Temp\KB5034122.msu /quiet /norestart
```

### 3. Verification & Rollback
* **Logs:** `Event Viewer > Windows Logs > Setup` and `C:\Windows\Logs\CBS\CBS.log`
* **Rollback:**
```cmd
wusa.exe /uninstall /kb:5034122 /quiet /norestart
```

---

## 🐧 Enterprise Linux Patching Playbook

### Ubuntu / Debian
```bash
sudo apt update && sudo apt list --upgradable
sudo apt upgrade -y
sudo apt-mark hold <package>                     # Pin critical package version
```

### RHEL / Oracle Linux / AlmaLinux
```bash
sudo dnf check-update
sudo dnf update -y
sudo dnf history                                # Review transaction IDs
sudo dnf history undo <ID>                      # Rollback specific transaction
```

### SUSE Linux Enterprise (SLES / openSUSE)
```bash
sudo zypper refresh
sudo zypper update -y
sudo zypper al <package>                        # Lock package
sudo zypper ps -s                               # Identify processes holding deleted libraries
```

---

## 🧪 Pre-Flight Validation Scripts

Before starting a maintenance window, run the read-only health check scripts located in `/scripts` to catch common blockers early:

* **`scripts/Invoke-PrePatchCheck.ps1` (Windows):** Checks administrator context, OS build, uptime, `C:\` free space thresholds, pending reboot registry keys (CBS, Windows Update, PendingFileRenameOperations), Windows Update services, and stopped Automatic services.
* **`scripts/pre-patch-check.sh` (Linux):** Detects distribution and kernel version, checks `/` and `/boot` disk utilization, inspects active package manager locks (`dpkg`, `yum/dnf`, `zypper`), checks pending reboot flags, and lists failed `systemd` units.

---

## 📉 Troubleshooting & Recovery Matrix

| Platform | Symptom / Failure | Diagnostic & Remediation Commands |
| :--- | :--- | :--- |
| **Windows** | Corrupted component store / failed KB | `sfc /scannow` followed by `DISM /Online /Cleanup-Image /RestoreHealth` |
| **Windows** | Windows Update stuck downloading | `net stop wuauserv && net stop bits` → clear `C:\Windows\SoftwareDistribution\Download\*` → restart services |
| **Debian/Ubuntu** | Interrupted `dpkg` / broken dependencies | `sudo dpkg --configure -a && sudo apt --fix-broken install` |
| **RHEL/Oracle** | Corrupted RPM database or stale cache | `sudo rm -f /var/lib/rpm/__db* && sudo rpm --rebuilddb && sudo dnf clean all` |
| **SUSE** | Repository metadata mismatch / broken deps | `sudo zypper clean --all && sudo zypper refresh && sudo zypper verify` |

---

## 📊 KPIs & Golden Rules

### Trackable Operational Metrics
* **Patch Success Rate:** Percentage of hosts patched cleanly without rollback.
* **Mean Time to Patch (MTTP):** Average execution duration per maintenance window.
* **Critical CVE Remediation SLA:** Time elapsed from vendor release to production deployment.
* **Post-Patch Incident Rate:** Service disruptions attributed to recent updates.

### Common Pitfalls to Avoid
* ❌ Patching without a **VM snapshot** or verified **backup**.
* ❌ Ignoring `/boot` or `C:\` free space before kernel/cumulative updates.
* ❌ Skipping vendor release notes and known-issue advisories.
* ❌ Forgetting to restart services holding old libraries (`zypper ps -s`).

> **The Patcher's Golden Rule:**  
> *Plan. Snapshot. Validate. Patch. Verify.*  
> **And never patch production on a Friday.**
