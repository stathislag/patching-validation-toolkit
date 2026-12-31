# SPDX-License-Identifier: MIT

<#
.SYNOPSIS
    Pre-patch health and readiness check for Windows Server.
.DESCRIPTION
    Checks before a maintenance window: build, uptime, memory, disk
    space, pending reboot flags, active installers, update services, update
    source, failover cluster, time sync, automatic services, disk errors and
    age of the last installed KB. Changes nothing except one file: it saves the
    current state (the baseline) in C:\ProgramData\PatchCheck, so
    Invoke-PostPatchCheck.ps1 can show what changed.
    Exit code: 0 = no FAIL results, 1 = at least one FAIL.
.PARAMETER MinFreeSpaceGB
    Warn when the system drive has less free space than this (default: 15).
.PARAMETER CriticalFreeSpaceGB
    Fail when the system drive has less free space than this (default: 5).
.PARAMETER MaxPatchAgeDays
    Warn when the newest installed KB is older than this (default: 45).
.PARAMETER ExcludeServices
    Automatic services to ignore.
.PARAMETER NewBaseline
    Replace a baseline from the last 24 hours. The old one stays in baseline.previous.json.
.PARAMETER NoPause
    Skip the "Press Enter to finish" prompt. Use it for automated runs.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 10000)][int]$MinFreeSpaceGB = 15,
    [ValidateRange(1, 10000)][int]$CriticalFreeSpaceGB = 5,
    [ValidateRange(1, 3650)][int]$MaxPatchAgeDays = 45,
    [string[]]$ExcludeServices = @('sppsvc', 'gpsvc', 'RemoteRegistry', 'edgeupdate', 'MapsBroker'),
    [switch]$NewBaseline,
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
$Failures = [System.Collections.Generic.List[string]]::new()

function Add-Result {
    param([ValidateSet('PASS', 'WARN', 'FAIL')][string]$Status, [string]$Name, [string]$Details)
    if ($Status -eq 'FAIL') { $Failures.Add($Name) }
    Write-Host "[$Status] $Name : $Details" -ForegroundColor (@{ PASS = 'Green'; WARN = 'Yellow'; FAIL = 'Red' }[$Status])
}

function Test-TcpPort {
    param([string]$HostName, [int]$Port)
    $Client = [System.Net.Sockets.TcpClient]::new()
    try { $Client.ConnectAsync($HostName, $Port).Wait(2000) } catch { $false } finally { $Client.Dispose() }
}

$Divider = '=' * 60
Write-Host $Divider -ForegroundColor Cyan
Write-Host "Windows Pre-Patch Report - $env:COMPUTERNAME ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))" -ForegroundColor Cyan
Write-Host $Divider -ForegroundColor Cyan

$Principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $Principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Add-Result FAIL 'Privileges' 'Run PowerShell as Administrator.'
} else {
    # 1. Build, uptime and memory
    try {
        $OS = Get-CimInstance Win32_OperatingSystem
        $UBR = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name UBR -ErrorAction SilentlyContinue).UBR
        Add-Result PASS 'OS Build' "$($OS.Caption) (Build $($OS.BuildNumber).$UBR)"

        $Days = [math]::Round(((Get-Date) - $OS.LastBootUpTime).TotalDays, 1)
        $Boot = "up $Days days, last boot $($OS.LastBootUpTime.ToString('yyyy-MM-dd HH:mm:ss'))"
        if ($Days -gt 60) { Add-Result WARN 'Uptime' "$Boot - consider a reboot before patching" }
        else { Add-Result PASS 'Uptime' $Boot }

        $FreeMem = [math]::Round($OS.FreePhysicalMemory / 1MB, 1)
        $TotalMem = [math]::Round($OS.TotalVisibleMemorySize / 1MB, 1)
        $Status = if ($FreeMem -lt 1 -or $FreeMem -lt $TotalMem * 0.1) { 'WARN' } else { 'PASS' }
        Add-Result $Status 'Memory' "$FreeMem GB free of $TotalMem GB"
    } catch { Add-Result FAIL 'OS' "Query failed: $($_.Exception.Message)" }

    # 2. Disk space (only the system drive can block patching)
    try {
        $Drives = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Where-Object { $_.Size -ge 2GB })
        if ($env:SystemDrive -notin $Drives.DeviceID) { throw "no data for $env:SystemDrive" }
        foreach ($Drive in $Drives) {
            $FreeGB = [math]::Round($Drive.FreeSpace / 1GB, 2)
            $Status = if ($Drive.DeviceID -eq $env:SystemDrive) {
                if ($FreeGB -lt $CriticalFreeSpaceGB) { 'FAIL' } elseif ($FreeGB -lt $MinFreeSpaceGB) { 'WARN' } else { 'PASS' }
            } elseif ($FreeGB -lt 5 -or $Drive.FreeSpace -lt $Drive.Size * 0.1) { 'WARN' } else { 'PASS' }
            Add-Result $Status "Disk Space ($($Drive.DeviceID))" "$FreeGB GB free of $([math]::Round($Drive.Size / 1GB, 2)) GB"
        }
    } catch { Add-Result FAIL 'Disk Space' "Query failed: $($_.Exception.Message)" }

    # 3. Pending reboot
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

        if ($Flags) { Add-Result WARN 'Pending Reboot' "Reboot before patching: $($Flags -join ', ')" }
        elseif ($Renames) { Add-Result WARN 'Pending Reboot' "File renames waiting: $(($Renames | Select-Object -First 3) -join '; ')" }
        else { Add-Result PASS 'Pending Reboot' 'None' }
    } catch { Add-Result WARN 'Pending Reboot' "Query failed: $($_.Exception.Message)" }

    # 4. Installers still running
    try {
        $Busy = @(Get-Process TiWorker, wusa, dism -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name -Unique)
        $Mutex = $null
        if ([System.Threading.Mutex]::TryOpenExisting('Global\_MSIExecute', [ref]$Mutex)) { $Busy += 'MSI'; $Mutex.Dispose() }
        if ($Busy) { Add-Result WARN 'Active Installers' "Wait before patching: $($Busy -join ', ')" }
        else { Add-Result PASS 'Active Installers' 'None' }
    } catch { Add-Result WARN 'Active Installers' "Query failed: $($_.Exception.Message)" }

    # 5. Services that Windows Update needs (stopped is fine, disabled or missing is not)
    $Broken = foreach ($Name in 'wuauserv', 'bits', 'cryptsvc', 'TrustedInstaller') {
        $Service = Get-Service $Name -ErrorAction SilentlyContinue
        if (-not $Service) { "$Name (not found)" } elseif ($Service.StartType -eq 'Disabled') { "$Name (disabled)" }
    }
    if ($Broken) { Add-Result FAIL 'Update Services' ($Broken -join ', ') }
    else { Add-Result PASS 'Update Services' 'None disabled' }

    # 6. Update source: WSUS, proxy or direct
    try {
        $Policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'
        $UseWsus = (Get-ItemProperty "$Policy\AU" -Name UseWUServer -ErrorAction SilentlyContinue).UseWUServer -eq 1
        $Wsus = (Get-ItemProperty $Policy -Name WUServer -ErrorAction SilentlyContinue).WUServer
        # Match host:port only, so it works in any Windows language
        $Proxy = if ("$(& netsh winhttp show proxy)" -match '\S+:\d+') { $Matches[0] }

        if ($UseWsus -and -not $Wsus) { Add-Result WARN 'Update Source' 'WSUS is enabled but no server is set' }
        elseif (-not $UseWsus -and $Proxy) { Add-Result PASS 'Update Source' "Windows Update through proxy $Proxy (not tested)" }
        else {
            $Url = [uri]$(if ($UseWsus) { $Wsus } else { 'https://sls.update.microsoft.com' })
            $Reachable = Test-TcpPort $Url.Host $Url.Port
            Add-Result $(if ($Reachable) { 'PASS' } else { 'WARN' }) 'Update Source' "$($Url.Host):$($Url.Port) $(if ($Reachable) { 'reachable' } else { 'not reachable' })"
        }
    } catch { Add-Result WARN 'Update Source' "Query failed: $($_.Exception.Message)" }

    # 7. Failover cluster
    if ((Get-Service ClusSvc -ErrorAction SilentlyContinue).Status -eq 'Running') {
        Add-Result WARN 'Failover Cluster' 'Active node - drain roles first (Suspend-ClusterNode -Drain)'
    } else { Add-Result PASS 'Failover Cluster' 'Not an active node' }

    # 8. Time sync
    try {
        $Source = "$(& w32tm /query /source)".Trim()
        if ($LASTEXITCODE -ne 0 -or $Source -match 'Local CMOS Clock|Free-running System Clock') { Add-Result WARN 'Time Sync' "Not synced ($Source)" }
        else { Add-Result PASS 'Time Sync' "Source: $Source" }
    } catch { Add-Result WARN 'Time Sync' "Query failed: $($_.Exception.Message)" }

    # 9. Automatic services already stopped before patching
    try {
        $Services = @(Get-CimInstance Win32_Service -Filter "StartMode='Auto'" | Where-Object {
                $_.Name -notin $ExcludeServices -and
                $_.Name -notmatch '^(cbdhsvc|CDPUserSvc|OneSyncSvc|WpnUserService|clr_optimization|gupdate)'
            })
        $Stopped = @($Services | Where-Object { $_.State -ne 'Running' -and -not $_.DelayedAutoStart })
        if ($Stopped) { Add-Result WARN 'Automatic Services' "Already stopped: $(($Stopped | ForEach-Object { "$($_.DisplayName) [$($_.Name), exit $($_.ExitCode)]" }) -join ', ')" }
        else { Add-Result PASS 'Automatic Services' 'All running' }
    } catch { Add-Result WARN 'Automatic Services' "Query failed: $($_.Exception.Message)" }

    # 10. Disk errors (Get-WinEvent throws when nothing matches)
    try {
        $Events = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Disk', 'Ntfs'; Level = 2; StartTime = (Get-Date).AddHours(-24) })
        Add-Result WARN 'Disk/NTFS Errors' "$($Events.Count) in last 24h, latest ID $($Events[0].Id) - check before rebooting"
    } catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { Add-Result PASS 'Disk/NTFS Errors' '0 in last 24h' }
        else { Add-Result WARN 'Disk/NTFS Errors' "Query failed: $($_.Exception.Message)" }
    }

    # 11. Last installed KB
    try {
        $Last = Get-HotFix | Where-Object InstalledOn | Sort-Object InstalledOn -Descending | Select-Object -First 1
        if (-not $Last) { throw 'no KB with an install date' }
        $Age = ((Get-Date).Date - $Last.InstalledOn.Date).Days
        $Status = if ($Age -lt 0 -or $Age -gt $MaxPatchAgeDays) { 'WARN' } else { 'PASS' }
        Add-Result $Status 'Last KB' "$($Last.HotFixID) on $($Last.InstalledOn.ToString('yyyy-MM-dd')) ($Age days ago)"
    } catch { Add-Result WARN 'Last KB' "Query failed: $($_.Exception.Message)" }

    # 12. Save the baseline for the post-patch check. A baseline from the last 24 hours is kept,
    # because saving a new one after patching would hide what changed.
    try {
        $Folder = New-Item -ItemType Directory -Path (Join-Path $env:ProgramData 'PatchCheck') -Force
        $File = Join-Path $Folder.FullName 'baseline.json'
        $Old = if (Test-Path -LiteralPath $File) { try { (Get-Content -LiteralPath $File -Raw | ConvertFrom-Json).Saved } catch { $null } }
        $Running = @($Services | Where-Object State -EQ 'Running')
        if ($Old -and [datetime]$Old -gt (Get-Date).AddDays(-1) -and -not $NewBaseline) {
            Add-Result WARN 'Baseline' "Already saved at $Old, not replaced. To start again: -NewBaseline (you lose the comparison with $Old)"
        } else {
            if ($Old) { Copy-Item -LiteralPath $File -Destination (Join-Path $Folder.FullName 'baseline.previous.json') -Force }
            @{
                Saved   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
                Build   = "$($OS.BuildNumber).$UBR"
                FreeGB  = ($Drives | Where-Object DeviceID -EQ $env:SystemDrive).FreeSpace / 1GB
                Running = @($Running.Name)
                Stopped = @($Services | Where-Object State -NE 'Running' | Select-Object -ExpandProperty Name)
            } | ConvertTo-Json | Set-Content -LiteralPath $File -Encoding UTF8
            Add-Result PASS 'Baseline' "Saved, $($Running.Count) running services ($File)"
        }
    } catch { Add-Result WARN 'Baseline' "Not saved: $($_.Exception.Message)" }
}

Write-Host $Divider -ForegroundColor Cyan
if ($Failures.Count) { Write-Host "RESULT: $($Failures.Count) blocking issue(s) found. Fix before patching." -ForegroundColor Red }
else { Write-Host 'RESULT: No blocking issues. Review any WARN before patching.' -ForegroundColor Green }

# Keep the window open when started with a double-click
if (-not $NoPause -and $PSCommandPath -and $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected) {
    try { [void](Read-Host 'Press Enter to finish') } catch { Write-Verbose 'No interactive console, pause skipped.' }
}

# When pasted into a console, do not close it
if ($PSCommandPath) { exit [int]($Failures.Count -gt 0) }
