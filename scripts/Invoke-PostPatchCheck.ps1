<#
.SYNOPSIS
    Post-Patching Verification & Health Check for Windows Server.
.DESCRIPTION
    Validates system state after maintenance window: confirms recent reboot,
    verifies no pending reboot flags remain, lists recently installed KBs,
    checks Windows Update client errors, and validates Automatic services.
.PARAMETER MaxUptimeHours
    Maximum expected uptime in hours after a rebooted patch window (default: 24).
.PARAMETER HoursBack
    Lookback window in hours for installed KBs and event logs (default: 24).
.PARAMETER ExportReport
    Exports a plain-text validation report for Change Management attachment.
#>

[CmdletBinding()]
param(
    [int]$MaxUptimeHours = 24,
    [int]$HoursBack = 24,
    [switch]$ExportReport
)

$ErrorActionPreference = "SilentlyContinue"
$IssuesFound = 0
$ReportLines = [System.Collections.Generic.List[string]]::new()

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
    $ReportLines.Add("[$Status] $CheckName : $Details")
}

$Header = "Windows Post-Patch Verification Report - $env:COMPUTERNAME ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))"
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host " $Header" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
$ReportLines.Add($Header)
$ReportLines.Add(("=" * 60))

# 1. OS Build & Post-Reboot Uptime Validation
$OS = Get-CimInstance -ClassName Win32_OperatingSystem
$Uptime = (Get-Date) - $OS.LastBootUpTime
$TotalHours = [math]::Round($Uptime.TotalHours, 1)

Write-CheckResult -Status "PASS" -CheckName "OS Build" -Details "$($OS.Caption) (Build $($OS.BuildNumber))"
if ($TotalHours -gt $MaxUptimeHours) {
    Write-CheckResult -Status "WARN" -CheckName "Reboot Verification" -Details "Uptime is $TotalHours hours (Last boot: $($OS.LastBootUpTime)) - Verify if reboot was skipped"
} else {
    Write-CheckResult -Status "PASS" -CheckName "Reboot Verification" -Details "Reboot confirmed ($TotalHours hours ago at $($OS.LastBootUpTime))"
}

# 2. Pending Reboot Flags (Should be clear post-patch)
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
    Write-CheckResult -Status "FAIL" -CheckName "Pending Reboot State" -Details "Still pending ($($RebootReasons -join ', ')) - Additional reboot required"
    $IssuesFound++
} else {
    Write-CheckResult -Status "PASS" -CheckName "Pending Reboot State" -Details "Clean (no pending reboot flags)"
}

# 3. Recently Installed KBs
$Cutoff = (Get-Date).AddHours(-$HoursBack)
$RecentKBs = Get-HotFix | Where-Object { $_.InstalledOn -ge $Cutoff.Date } | Sort-Object InstalledOn -Descending
if ($RecentKBs) {
    $KBList = ($RecentKBs.HotFixID) -join ", "
    Write-CheckResult -Status "PASS" -CheckName "Recent KBs ($HoursBack`h)" -Details $KBList
} else {
    Write-CheckResult -Status "WARN" -CheckName "Recent KBs ($HoursBack`h)" -Details "No new KBs recorded in the last $HoursBack hours"
}

# 4. Windows Update Client Errors in Event Log
$WUErrors = Get-WinEvent -FilterHashtable @{
    LogName      = 'System'
    ProviderName = 'Microsoft-Windows-WindowsUpdateClient'
    Level        = 2
    StartTime    = $Cutoff
}
if ($WUErrors) {
    Write-CheckResult -Status "FAIL" -CheckName "WindowsUpdate Events" -Details "$($WUErrors.Count) error event(s) logged in last $HoursBack hours"
    $IssuesFound++
} else {
    Write-CheckResult -Status "PASS" -CheckName "WindowsUpdate Events" -Details "0 update errors in System log"
}

# 5. Automatic Services Health
$StoppedAuto = Get-CimInstance -ClassName Win32_Service | Where-Object {
    $_.StartMode -eq "Auto" -and $_.State -ne "Running" -and $_.Name -notin @("sppsvc", "gpsvc", "RemoteRegistry", "edgeupdate", "MapsBroker")
}
if ($StoppedAuto) {
    $Names = ($StoppedAuto.Name) -join ", "
    Write-CheckResult -Status "FAIL" -CheckName "Automatic Services" -Details "Stopped services detected: $Names"
    $IssuesFound++
} else {
    Write-CheckResult -Status "PASS" -CheckName "Automatic Services" -Details "All expected automatic services are running"
}

Write-Host "============================================================" -ForegroundColor Cyan
if ($IssuesFound -gt 0) {
    $Summary = "RESULT: $IssuesFound post-patch issue(s) detected. Investigate before closing Change Ticket."
    Write-Host " $Summary" -ForegroundColor Red
    $ReportLines.Add($Summary)
} else {
    $Summary = "RESULT: Host passed all post-patch verification checks."
    Write-Host " $Summary" -ForegroundColor Green
    $ReportLines.Add($Summary)
}

if ($ExportReport) {
    $FileName = "PostPatch-Report-$($env:COMPUTERNAME)-$(Get-Date -Format 'yyyyMMdd-HHmm').txt"
    $ReportLines | Out-File -FilePath $FileName -Encoding UTF8
    Write-Host " Report saved to: $FileName" -ForegroundColor Cyan
}

if ($IssuesFound -gt 0) { exit 1 } else { exit 0 }
