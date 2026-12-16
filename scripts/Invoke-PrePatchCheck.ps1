<#
.SYNOPSIS
    Pre-Patching Health & Readiness Check for Windows Server.
.DESCRIPTION
    Performs read-only checks for OS details, uptime, system drive free space,
    pending reboots, Windows Update services, and stopped automatic services.
#>

[CmdletBinding()]
param(
    [int]$MinFreeSpaceGB = 15
)

$ErrorActionPreference = "SilentlyContinue"
$IssuesFound = 0

function Write-CheckResult {
    param(
        [string]$Status,
        [string]$CheckName,
        [string]$Details
    )
    switch ($Status) {
        "PASS" { Write-Host "[PASS] " -ForegroundColor Green -NoNewline }
        "WARN" { Write-Host "[WARN] " -ForegroundColor Yellow -NoNewline }
        "FAIL" { Write-Host "[FAIL] " -ForegroundColor Red -NoNewline }
    }
    Write-Host "$CheckName : $Details"
}

Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " Windows Pre-Patch Validation Report - $env:COMPUTERNAME" -ForegroundColor Cyan
Write-Host " Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

# 1. OS & Uptime
$OS = Get-CimInstance -ClassName Win32_OperatingSystem
$Uptime = (Get-Date) - $OS.LastBootUpTime
Write-CheckResult -Status "PASS" -CheckName "OS & Build" -Details "$($OS.Caption) (Build $($OS.BuildNumber))"
if ($Uptime.Days -gt 60) {
    Write-CheckResult -Status "WARN" -CheckName "System Uptime" -Details "$($Uptime.Days) days (High uptime - consider pre-reboot if needed)"
} else {
    Write-CheckResult -Status "PASS" -CheckName "System Uptime" -Details "$($Uptime.Days) days, $($Uptime.Hours) hours"
}

# 2. System Drive Free Space
$SysDrive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'"
$FreeGB = [math]::Round($SysDrive.FreeSpace / 1GB, 2)
if ($FreeGB -lt 5) {
    Write-CheckResult -Status "FAIL" -CheckName "Disk Space ($($env:SystemDrive))" -Details "$FreeGB GB free (Critically low)"
    $IssuesFound++
} elseif ($FreeGB -lt $MinFreeSpaceGB) {
    Write-CheckResult -Status "WARN" -CheckName "Disk Space ($($env:SystemDrive))" -Details "$FreeGB GB free (Below recommended $MinFreeSpaceGB GB)"
} else {
    Write-CheckResult -Status "PASS" -CheckName "Disk Space ($($env:SystemDrive))" -Details "$FreeGB GB free"
}

# 3. Pending Reboot Checks
$PendingReboot = $false
$RebootReasons = @()

if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
    $PendingReboot = $true; $RebootReasons += "CBS"
}
if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") {
    $PendingReboot = $true; $RebootReasons += "WindowsUpdate"
}
$PendingFileRename = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" -Name PendingFileRenameOperations).PendingFileRenameOperations
if ($PendingFileRename) {
    $PendingReboot = $true; $RebootReasons += "PendingFileRename"
}

if ($PendingReboot) {
    Write-CheckResult -Status "WARN" -CheckName "Pending Reboot" -Details "Detected ($($RebootReasons -join ', ')) - Reboot prior to patching recommended"
} else {
    Write-CheckResult -Status "PASS" -CheckName "Pending Reboot" -Details "No pending reboot flags detected"
}

# 4. Core Update Services
$CoreServices = @("wuauserv", "bits", "cryptsvc", "TrustedInstaller")
foreach ($SvcName in $CoreServices) {
    $Svc = Get-Service -Name $SvcName
    if ($Svc.StartType -eq "Disabled") {
        Write-CheckResult -Status "FAIL" -CheckName "Service ($SvcName)" -Details "Service is DISABLED"
        $IssuesFound++
    } else {
        Write-CheckResult -Status "PASS" -CheckName "Service ($SvcName)" -Details "State: $($Svc.Status) | StartType: $($Svc.StartType)"
    }
}

# 5. Baseline Stopped Automatic Services
$StoppedAuto = Get-CimInstance -ClassName Win32_Service | Where-Object {
    $_.StartMode -eq "Auto" -and $_.State -ne "Running" -and $_.Name -notin @("sppsvc", "gpsvc", "RemoteRegistry", "edgeupdate", "MapsBroker")
}
if ($StoppedAuto) {
    $Names = ($StoppedAuto.Name) -join ", "
    Write-CheckResult -Status "WARN" -CheckName "Stopped Auto Services" -Details $Names
} else {
    Write-CheckResult -Status "PASS" -CheckName "Stopped Auto Services" -Details "All expected automatic services are running"
}

# 6. Last Installed Patch
$LastPatch = Get-HotFix | Sort-Object InstalledOn -Descending | Select-Object -First 1
if ($LastPatch) {
    Write-CheckResult -Status "PASS" -CheckName "Last Installed KB" -Details "$($LastPatch.HotFixID) on $($LastPatch.InstalledOn.ToShortDateString())"
}

Write-Host "============================================================" -ForegroundColor Cyan
if ($IssuesFound -gt 0) {
    Write-Host " RESULT: $IssuesFound blocking issue(s) found. Resolve before patching." -ForegroundColor Red
    exit 1
} else {
    Write-Host " RESULT: Host passed critical pre-patch checks." -ForegroundColor Green
    exit 0
}
