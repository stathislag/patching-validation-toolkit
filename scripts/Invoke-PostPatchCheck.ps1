# SPDX-License-Identifier: MIT

<#
.SYNOPSIS
    Post-patch verification and health check for Windows Server.
.DESCRIPTION
    Read-only checks after a maintenance window: reboot, build, disk space,
    pending reboot flags, active installers, recent KBs, failed updates,
    unexpected shutdowns, disk errors, time sync and automatic services.
    Compares with the baseline saved by Invoke-PrePatchCheck.ps1, if there is one.
    Exit code: 0 = no FAIL results, 1 = at least one FAIL.
.PARAMETER MaxUptimeHours
    Warn when uptime is higher than this (default: 24).
.PARAMETER HoursBack
    Lookback window in hours for KBs and event logs (default: 24).
.PARAMETER MinFreeSpaceGB
    Warn when the system drive has less free space than this (default: 15).
.PARAMETER CriticalFreeSpaceGB
    Fail when the system drive has less free space than this (default: 5).
.PARAMETER ExcludeServices
    Automatic services to ignore.
.PARAMETER ExportReport
    Save a text report without asking.
.PARAMETER ReportPath
    Report folder (default: current folder, or Desktop\PatchReports when prompted).
.PARAMETER NoPause
    Skip the prompts. Use it for automated runs.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 720)][int]$MaxUptimeHours = 24,
    [ValidateRange(1, 720)][int]$HoursBack = 24,
    [ValidateRange(1, 10000)][int]$MinFreeSpaceGB = 15,
    [ValidateRange(1, 10000)][int]$CriticalFreeSpaceGB = 5,
    [string[]]$ExcludeServices = @('sppsvc', 'gpsvc', 'RemoteRegistry', 'edgeupdate', 'MapsBroker'),
    [switch]$ExportReport,
    [string]$ReportPath = '.',
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
$Report = [System.Collections.Generic.List[string]]::new()
$Failures = [System.Collections.Generic.List[string]]::new()
$Cutoff = (Get-Date).AddHours(-$HoursBack)

function Write-Line {
    param([string]$Text, [string]$Color = 'Cyan')
    Write-Host $Text -ForegroundColor $Color
    $Report.Add($Text)
}

function Add-Result {
    param([ValidateSet('PASS', 'WARN', 'FAIL')][string]$Status, [string]$Name, [string]$Details)
    if ($Status -eq 'FAIL') { $Failures.Add($Name) }
    Write-Line "[$Status] $Name : $Details" (@{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red' }[$Status])
}

# Get-WinEvent throws when nothing matches; treat that as an empty result
function Get-EventList {
    param([hashtable]$Filter)
    try {
        Get-WinEvent -FilterHashtable (@{ LogName = 'System'; StartTime = $Cutoff } + $Filter) -ErrorAction Stop
    } catch {
        if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
    }
}

$Divider = '=' * 60
Write-Line $Divider
Write-Line "Windows Post-Patch Report - $env:COMPUTERNAME ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))"
Write-Line $Divider

$Principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Add-Result FAIL 'Privileges' 'Run PowerShell as Administrator.'
} else {
    # Baseline from the pre-patch check
    $Baseline = $null
    try {
        $BaselineFile = Join-Path $env:ProgramData 'PatchCheck\baseline.json'
        if (Test-Path -LiteralPath $BaselineFile) {
            $Baseline = Get-Content -LiteralPath $BaselineFile -Raw | ConvertFrom-Json
            if ([datetime]$Baseline.Saved -lt (Get-Date).AddDays(-7)) { Add-Result WARN 'Baseline' "Old, from $($Baseline.Saved)" }
            else { Add-Result PASS 'Baseline' "Comparing with $($Baseline.Saved)" }
        } else { Add-Result WARN 'Baseline' 'Not found - run Invoke-PrePatchCheck.ps1 before patching to see what changed' }
    } catch { $Baseline = $null; Add-Result WARN 'Baseline' "Could not read it: $($_.Exception.Message)" }

    # 1. Build and reboot
    try {
        $OS = Get-CimInstance Win32_OperatingSystem
        $UBR = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name UBR -ErrorAction SilentlyContinue).UBR
        $Build = "$($OS.BuildNumber).$UBR"
        $Was = if (-not $Baseline) { '' } elseif ($Baseline.Build -eq $Build) { ', same as before' } else { ", was $($Baseline.Build)" }
        Add-Result PASS 'OS Build' "$($OS.Caption) (Build $Build$Was)"

        $Hours = [math]::Round(((Get-Date) - $OS.LastBootUpTime).TotalHours, 1)
        $Boot = "up ${Hours}h, last boot $($OS.LastBootUpTime.ToString('yyyy-MM-dd HH:mm:ss'))"
        if ($Hours -gt $MaxUptimeHours) { Add-Result WARN 'Reboot' "$Boot - was the reboot skipped?" }
        else { Add-Result PASS 'Reboot' $Boot }
    } catch { Add-Result FAIL 'OS and Reboot' "Query failed: $($_.Exception.Message)" }

    # 2. System drive space
    try {
        $Drive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$env:SystemDrive'"
        if (-not $Drive.Size) { throw "no data for $env:SystemDrive" }
        $FreeGB = [math]::Round($Drive.FreeSpace / 1GB, 2)
        $Status = if ($FreeGB -lt $CriticalFreeSpaceGB) { 'FAIL' } elseif ($FreeGB -lt $MinFreeSpaceGB) { 'WARN' } else { 'PASS' }
        $Was = if ($Baseline) { " (was $([math]::Round($Baseline.FreeGB, 2)) GB)" }
        Add-Result $Status "Disk Space ($env:SystemDrive)" "$FreeGB GB free of $([math]::Round($Drive.Size / 1GB, 2)) GB$Was"
    } catch { Add-Result FAIL 'Disk Space' "Query failed: $($_.Exception.Message)" }

    # 3. Pending reboot (OS flags fail, leftover file renames only warn)
    try {
        $CV = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion'
        $Control = 'HKLM:\SYSTEM\CurrentControlSet\Control'
        $Flags = @(
            if (Test-Path "$CV\Component Based Servicing\RebootPending") { 'CBS' }
            if (Get-ChildItem "$CV\Component Based Servicing\PackagesPending" -ErrorAction SilentlyContinue) { 'CBS-PackagesPending' }
            if (Test-Path "$CV\WindowsUpdate\Auto Update\RebootRequired") { 'WindowsUpdate' }
            if (Test-Path 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\JoinDomain') { 'DomainJoin' }
            $Active = (Get-ItemProperty "$Control\ComputerName\ActiveComputerName" -ErrorAction SilentlyContinue).ComputerName
            $Pending = (Get-ItemProperty "$Control\ComputerName\ComputerName" -ErrorAction SilentlyContinue).ComputerName
            if ($Active -and $Pending -and $Active -ne $Pending) { "ComputerRename ($Active -> $Pending)" }
        )
        $Renames = @((Get-ItemProperty "$Control\Session Manager" -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations |
            Where-Object { $_ -and $_ -notmatch '\\Windows\\(SystemTemp|Temp)\\' })

        if ($Flags) { Add-Result FAIL 'Pending Reboot' "Another reboot is needed: $($Flags -join ', ')" }
        elseif ($Renames) { Add-Result WARN 'Pending Reboot' "File renames waiting: $(($Renames | Select-Object -First 3) -join '; ')" }
        else { Add-Result PASS 'Pending Reboot' 'None' }
    } catch { Add-Result WARN 'Pending Reboot' "Query failed: $($_.Exception.Message)" }

    # 4. Installers still running
    try {
        $Busy = @(Get-Process TiWorker, wusa, dism -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name -Unique)
        $Mutex = $null
        if ([System.Threading.Mutex]::TryOpenExisting('Global\_MSIExecute', [ref]$Mutex)) { $Busy += 'MSI'; $Mutex.Dispose() }
        if ($Busy) { Add-Result WARN 'Active Installers' "Still running: $($Busy -join ', ')" }
        else { Add-Result PASS 'Active Installers' 'None' }
    } catch { Add-Result WARN 'Active Installers' "Query failed: $($_.Exception.Message)" }

    # 5. Recent KBs (Get-HotFix stores the date only, not the time)
    try {
        $KBs = @(Get-HotFix | Where-Object { $_.InstalledOn -ge $Cutoff.Date } | Select-Object -ExpandProperty HotFixID -Unique)
        if ($KBs) { Add-Result PASS 'Recent KBs' ($KBs -join ', ') }
        else { Add-Result WARN 'Recent KBs' "None since $($Cutoff.ToString('yyyy-MM-dd'))" }
    } catch { Add-Result WARN 'Recent KBs' "Query failed: $($_.Exception.Message)" }

    # 6. Failed updates (event 20), except the ones that installed later (event 19, same KB)
    try {
        $Provider = 'Microsoft-Windows-WindowsUpdateClient'
        $Installed = @(Get-EventList @{ ProviderName = $Provider; Id = 19 })
        $Failed = @(Get-EventList @{ ProviderName = $Provider; Id = 20 } | Where-Object {
                $KB = [regex]::Match("$($_.Message)", 'KB\d+').Value
                $Time = $_.TimeCreated
                -not ($KB -and ($Installed | Where-Object { $_.TimeCreated -gt $Time -and $_.Message -match "$KB\b" }))
            } | Sort-Object TimeCreated -Descending)
        if ($Failed) { Add-Result FAIL 'Failed Updates' "$($Failed.Count) in last ${HoursBack}h, latest $($Failed[0].TimeCreated.ToString('yyyy-MM-dd HH:mm')): $($Failed[0].Message -replace '\s+', ' ')" }
        else { Add-Result PASS 'Failed Updates' "0 in last ${HoursBack}h" }
    } catch { Add-Result WARN 'Failed Updates' "Query failed: $($_.Exception.Message)" }

    # 7-8. System log: unexpected shutdowns and disk errors
    $EventChecks = @(
        @{ Name = 'Unexpected Shutdowns'; Status = 'WARN'; Filters = @(
                @{ ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41 }
                @{ ProviderName = 'EventLog'; Id = 6008 }) }
        @{ Name = 'Disk/NTFS Errors'; Status = 'WARN'; Filters = @(@{ ProviderName = 'Disk', 'Ntfs'; Level = 2 }) }
    )
    foreach ($Check in $EventChecks) {
        try {
            $Events = @($Check.Filters | ForEach-Object { Get-EventList $_ } | Sort-Object TimeCreated -Descending)
            if ($Events) {
                $Latest = "$($Events[0].TimeCreated.ToString('yyyy-MM-dd HH:mm')) ID $($Events[0].Id): $($Events[0].Message -replace '\s+', ' ')"
                Add-Result $Check.Status $Check.Name "$($Events.Count) in last ${HoursBack}h, latest $Latest"
            } else { Add-Result PASS $Check.Name "0 in last ${HoursBack}h" }
        } catch { Add-Result WARN $Check.Name "Query failed: $($_.Exception.Message)" }
    }

    # 9. Time sync
    try {
        $Source = "$(& w32tm /query /source)".Trim()
        if ($LASTEXITCODE -ne 0 -or $Source -match 'Local CMOS Clock|Free-running System Clock') { Add-Result WARN 'Time Sync' "Not synced ($Source)" }
        else { Add-Result PASS 'Time Sync' "Source: $Source" }
    } catch { Add-Result WARN 'Time Sync' "Query failed: $($_.Exception.Message)" }

    # 10. Services: list only what is stopped and should run, or ran before
    try {
        $Services = @(Get-CimInstance Win32_Service | Where-Object {
                $_.Name -notin $ExcludeServices -and
                $_.Name -notmatch '^(cbdhsvc|CDPUserSvc|OneSyncSvc|WpnUserService|clr_optimization|gupdate)'
            })
        $Problems = 0
        foreach ($Service in $Services | Where-Object State -NE 'Running') {
            $RanBefore = $Baseline -and $Service.Name -in $Baseline.Running
            $Label = "$($Service.DisplayName) [$($Service.Name)]"
            if ($RanBefore -and $Service.DelayedAutoStart) { Add-Result WARN $Label 'Running before, not running now (delayed start, check again in a few minutes)' }
            elseif ($RanBefore) { Add-Result FAIL $Label "Running before, not running now (exit $($Service.ExitCode), startup type $($Service.StartMode))" }
            elseif ($Service.StartMode -ne 'Auto' -or $Service.DelayedAutoStart) { continue }
            elseif ($Baseline -and $Service.Name -in $Baseline.Stopped) { Add-Result WARN $Label 'Already stopped before patching' }
            # 0 = stopped normally, 1077 = not started since boot
            elseif ($Service.ExitCode -in 0, 1077) { Add-Result WARN $Label 'Stopped without error' }
            else { Add-Result FAIL $Label "Stopped with error (exit $($Service.ExitCode))" }
            $Problems++
        }
        foreach ($Name in $Baseline.Running | Where-Object { $_ -and $_ -notin $Services.Name -and $_ -notin $ExcludeServices }) {
            Add-Result WARN $Name 'Running before, no longer installed'
            $Problems++
        }
        if (-not $Problems -and $Baseline) { Add-Result PASS 'Services' "All $(@($Baseline.Running).Count) services from the baseline are running" }
        elseif (-not $Problems) { Add-Result PASS 'Services' 'All automatic services are running' }
    } catch { Add-Result WARN 'Services' "Query failed: $($_.Exception.Message)" }
}

Write-Line $Divider
if ($Failures.Count) { Write-Line "RESULT: $($Failures.Count) issue(s) found. Investigate before closing the Change Ticket." Red }
else { Write-Line 'RESULT: Host passed all post-patch checks.' Green }

# Save the report: -ExportReport, or a Y/N prompt
$Interactive = -not $NoPause -and $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected
if (-not $ExportReport -and $Interactive) {
    try {
        if ((Read-Host 'Save report? (Y/N)') -match '^y') {
            $ExportReport = $true
            if ($ReportPath -eq '.') { $ReportPath = Join-Path ([Environment]::GetFolderPath('Desktop')) 'PatchReports' }
        }
    } catch { Write-Verbose 'No interactive console, prompt skipped.' }
}
if ($ExportReport) {
    try {
        $Folder = New-Item -ItemType Directory -Path $ReportPath -Force
        $File = Join-Path $Folder.FullName "PostPatch-Report-$env:COMPUTERNAME-$(Get-Date -Format 'yyyyMMdd-HHmm').txt"
        $Report | Set-Content -LiteralPath $File -Encoding UTF8
        Write-Host "Report saved to: $File" -ForegroundColor Cyan
    } catch { Write-Host "[WARN] Report not saved: $($_.Exception.Message)" -ForegroundColor Yellow }
}

# Keep the window open when started with a double-click
if ($Interactive -and $PSCommandPath) {
    try { [void](Read-Host 'Press Enter to finish') } catch { Write-Verbose 'No interactive console, pause skipped.' }
}

# When pasted into a console, do not close it
if ($PSCommandPath) { exit [int]($Failures.Count -gt 0) }
