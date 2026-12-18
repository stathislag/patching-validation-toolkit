<#
.SYNOPSIS
    Pre-Patching Health & Readiness Check for Windows Server.
.DESCRIPTION
    Performs read-only checks for OS details (including UBR), uptime with boot
    timestamp, memory, disk space across fixed drives, pending reboots (separated
    from PendingFileRenameOperations), active installers, Windows Update services,
    WSUS/Direct Update reachability and WinHTTP proxy, failover cluster role,
    time synchronization status and age, stopped automatic services with exit
    codes, recent disk/NTFS errors, and last installed KB age.
.PARAMETER MinFreeSpaceGB
    Warning threshold in GB for free space on the system drive (default: 15).
.PARAMETER CriticalFreeSpaceGB
    Blocking failure threshold in GB for free space on the system drive (default: 5).
.PARAMETER MaxPatchAgeDays
    Warning threshold in days for the most recently installed KB (default: 45).
.PARAMETER ExcludeServices
    Automatic service names excluded from stopped-service warnings.
.PARAMETER NoPause
    Skips the "Press Enter to finish" prompt (recommended for automated runners).
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 10000)]
    [int]$MinFreeSpaceGB = 15,
    [ValidateRange(1, 10000)]
    [int]$CriticalFreeSpaceGB = 5,
    [ValidateRange(1, 3650)]
    [int]$MaxPatchAgeDays = 45,
    [string[]]$ExcludeServices = @("sppsvc", "gpsvc", "RemoteRegistry", "edgeupdate", "MapsBroker"),
    [switch]$NoPause
)

$ErrorActionPreference = "Stop"
$IssuesFound = 0
$RunningFromFile = -not [string]::IsNullOrWhiteSpace($PSCommandPath)

if ($CriticalFreeSpaceGB -gt $MinFreeSpaceGB) {
    $CriticalFreeSpaceGB = $MinFreeSpaceGB
}

function Wait-BeforeExit {
    param([switch]$Skip)
    $IsNonInteractive = [bool]([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-{1,2}NonI(nteractive)?$' })
    if (-not $Skip -and -not $IsNonInteractive -and $Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected) {
        Write-Host ""
        try {
            [void](Read-Host "Press Enter to finish")
        } catch {
            Write-Verbose "Interactive input not supported: $($_.Exception.Message)"
        }
    }
}

function Write-CheckResult {
    param(
        [ValidateSet("PASS", "WARN", "FAIL")]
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

function Test-TcpPort {
    param(
        [Parameter(Mandatory = $true)][string]$HostName,
        [Parameter(Mandatory = $true)][int]$Port,
        [int]$TimeoutMs = 2000
    )
    $TcpClient = [System.Net.Sockets.TcpClient]::new()
    $Async = $null
    try {
        $Async = $TcpClient.BeginConnect($HostName, $Port, $null, $null)
        if (-not $Async.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }
        $TcpClient.EndConnect($Async)
        return $TcpClient.Connected
    } catch {
        return $false
    } finally {
        if ($null -ne $Async) { $Async.AsyncWaitHandle.Close() }
        $TcpClient.Close()
        $TcpClient.Dispose()
    }
}

$Divider = "=" * 60
Write-Host $Divider -ForegroundColor Cyan
Write-Host " Windows Pre-Patch Validation Report - $env:COMPUTERNAME" -ForegroundColor Cyan
Write-Host " Timestamp: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan
Write-Host $Divider -ForegroundColor Cyan

# Runtime Administrator check (replaces #Requires so errors stay visible)
$CurrentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$CurrentPrincipal = [Security.Principal.WindowsPrincipal]::new($CurrentIdentity)
$IsAdmin = $CurrentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $IsAdmin) {
    Write-CheckResult -Status "FAIL" -CheckName "Privileges" -Details "Administrator rights required. Right-click and run PowerShell as Administrator."
    $IssuesFound++
} else {
    try {
        # 1. OS, Build (with UBR), Uptime (with minutes & boot time) & Available Memory
        try {
            $OS = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
            if ($null -eq $OS -or $null -eq $OS.LastBootUpTime) {
                throw "OS metadata or LastBootUpTime was empty."
            }
            $CV = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -Name UBR -ErrorAction SilentlyContinue
            $BuildDisplay = if ($null -ne $CV -and $null -ne $CV.UBR) { "$($OS.BuildNumber).$($CV.UBR)" } else { "$($OS.BuildNumber)" }

            $Uptime = (Get-Date) - $OS.LastBootUpTime
            $LastBootText = $OS.LastBootUpTime.ToString('yyyy-MM-dd HH:mm:ss')
            $UptimeText = "$($Uptime.Days) days, $($Uptime.Hours) hours, $($Uptime.Minutes) mins (Last boot: $LastBootText)"

            Write-CheckResult -Status "PASS" -CheckName "OS & Build" -Details "$($OS.Caption) (Build $BuildDisplay)"
            if ($Uptime.Days -gt 60) {
                Write-CheckResult -Status "WARN" -CheckName "System Uptime" -Details "$UptimeText (High uptime - consider pre-reboot if needed)"
            } elseif ($Uptime.TotalMinutes -lt 5) {
                Write-CheckResult -Status "PASS" -CheckName "System Uptime" -Details "$UptimeText (Very recent boot - delayed services may still be starting)"
            } else {
                Write-CheckResult -Status "PASS" -CheckName "System Uptime" -Details $UptimeText
            }

            if ($OS.TotalVisibleMemorySize -gt 0) {
                $TotalMemGB = [math]::Round($OS.TotalVisibleMemorySize / 1MB, 2)
                $FreeMemGB = [math]::Round($OS.FreePhysicalMemory / 1MB, 2)
                $FreeMemPct = [math]::Round(($OS.FreePhysicalMemory / $OS.TotalVisibleMemorySize) * 100, 1)
                if ($FreeMemPct -lt 10 -or $FreeMemGB -lt 1) {
                    Write-CheckResult -Status "WARN" -CheckName "Memory (RAM)" -Details "$FreeMemGB GB free of $TotalMemGB GB ($FreeMemPct% free - Low available memory)"
                } else {
                    Write-CheckResult -Status "PASS" -CheckName "Memory (RAM)" -Details "$FreeMemGB GB free of $TotalMemGB GB ($FreeMemPct% free)"
                }
            }
        } catch {
            Write-CheckResult -Status "FAIL" -CheckName "OS & Uptime" -Details "Failed to query OS info: $($_.Exception.Message)"
            $IssuesFound++
        }

        # 2. Disk Space (System Drive + Other Fixed Drives)
        try {
            $FixedDrives = @(Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DriveType=3" -ErrorAction Stop)
            $SysDriveChecked = $false
            $LowOtherDrives = @()

            foreach ($Drive in $FixedDrives) {
                if ($null -eq $Drive.Size -or $Drive.Size -le 0 -or $null -eq $Drive.FreeSpace) {
                    continue
                }
                $DriveTotalGB = [math]::Round($Drive.Size / 1GB, 2)
                $DriveFreeGB = [math]::Round($Drive.FreeSpace / 1GB, 2)
                $DriveFreePct = [math]::Round(($Drive.FreeSpace / $Drive.Size) * 100, 1)

                if ($Drive.DeviceID -ieq $env:SystemDrive) {
                    $SysDriveChecked = $true
                    if ($DriveFreeGB -lt $CriticalFreeSpaceGB) {
                        Write-CheckResult -Status "FAIL" -CheckName "Disk Space ($($Drive.DeviceID))" -Details "$DriveFreeGB GB free of $DriveTotalGB GB ($DriveFreePct% free - Below critical $CriticalFreeSpaceGB GB)"
                        $IssuesFound++
                    } elseif ($DriveFreeGB -lt $MinFreeSpaceGB) {
                        Write-CheckResult -Status "WARN" -CheckName "Disk Space ($($Drive.DeviceID))" -Details "$DriveFreeGB GB free of $DriveTotalGB GB ($DriveFreePct% free - Below recommended $MinFreeSpaceGB GB)"
                    } else {
                        Write-CheckResult -Status "PASS" -CheckName "Disk Space ($($Drive.DeviceID))" -Details "$DriveFreeGB GB free of $DriveTotalGB GB ($DriveFreePct% free)"
                    }
                } elseif ($DriveTotalGB -ge 2) {
                    if ($DriveFreeGB -lt 5 -or $DriveFreePct -lt 10) {
                        $LowOtherDrives += "$($Drive.DeviceID) ($DriveFreeGB GB / $DriveFreePct% free)"
                    }
                }
            }

            if (-not $SysDriveChecked) {
                Write-CheckResult -Status "FAIL" -CheckName "Disk Space ($($env:SystemDrive))" -Details "Could not retrieve free space for $($env:SystemDrive)"
                $IssuesFound++
            }
            if ($LowOtherDrives.Count -gt 0) {
                Write-CheckResult -Status "WARN" -CheckName "Other Fixed Drives" -Details "Low space: $($LowOtherDrives -join ', ')"
            } elseif ($FixedDrives.Count -gt 1) {
                Write-CheckResult -Status "PASS" -CheckName "Other Fixed Drives" -Details "All other fixed drives have sufficient free space"
            }
        } catch {
            Write-CheckResult -Status "FAIL" -CheckName "Disk Space" -Details "Query failed: $($_.Exception.Message)"
            $IssuesFound++
        }

        # 3. Pending Reboot Checks (OS flags separated from PendingFileRenameOperations pairs)
        $OsRebootReasons = @()

        if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending") {
            $OsRebootReasons += "CBS"
        }
        $PackagesPendingPath = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\PackagesPending"
        if ((Test-Path $PackagesPendingPath) -and ((Get-ChildItem -Path $PackagesPendingPath -ErrorAction SilentlyContinue | Measure-Object).Count -gt 0)) {
            $OsRebootReasons += "CBS-PackagesPending"
        }
        if (Test-Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired") {
            $OsRebootReasons += "WindowsUpdate"
        }

        $ActiveName = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName" -Name ComputerName -ErrorAction SilentlyContinue).ComputerName
        $PendingName = (Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName" -Name ComputerName -ErrorAction SilentlyContinue).ComputerName
        if ($ActiveName -and $PendingName -and ($ActiveName -ne $PendingName)) {
            $OsRebootReasons += "ComputerRename ($ActiveName -> $PendingName)"
        }
        if (Test-Path "HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon\JoinDomain") {
            $OsRebootReasons += "DomainJoin"
        }

        $PfrProp = Get-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager" -Name PendingFileRenameOperations -ErrorAction SilentlyContinue
        $PfrEntries = @()
        $NonTempPfr = @()
        if ($null -ne $PfrProp -and $null -ne $PfrProp.PendingFileRenameOperations) {
            $RawPfr = @($PfrProp.PendingFileRenameOperations)
            for ($i = 0; $i -lt $RawPfr.Count; ) {
                $Src = [string]$RawPfr[$i]
                if ([string]::IsNullOrWhiteSpace($Src)) {
                    $i++
                    continue
                }
                $Dst = if (($i + 1) -lt $RawPfr.Count) { [string]$RawPfr[$i + 1] } else { "" }
                $CleanSrc = $Src -replace '^[!*0-9]*\\\?\?\\', ''
                $CleanDst = $Dst -replace '^[!*0-9]*\\\?\?\\', ''
                $Op = if ([string]::IsNullOrWhiteSpace($CleanDst)) {
                    "DELETE $CleanSrc"
                } else {
                    "RENAME $CleanSrc -> $CleanDst"
                }
                $PfrEntries += $Op
                $IsTemp = ($CleanSrc -match '\\Windows\\(SystemTemp|Temp)\\') -and ([string]::IsNullOrWhiteSpace($CleanDst) -or ($CleanDst -match '\\Windows\\(SystemTemp|Temp)\\'))
                if (-not $IsTemp) {
                    $NonTempPfr += $Op
                }
                $i += 2
            }
        }

        if ($OsRebootReasons.Count -gt 0) {
            $ExtraPfr = if ($PfrEntries.Count -gt 0) { " + PendingFileRename ($($PfrEntries.Count) op(s), $($NonTempPfr.Count) non-temp)" } else { "" }
            Write-CheckResult -Status "WARN" -CheckName "Pending Reboot" -Details "OS reboot flag(s): $($OsRebootReasons -join ', ')$ExtraPfr - Reboot prior to patching recommended"
        } elseif ($PfrEntries.Count -gt 0) {
            if ($NonTempPfr.Count -gt 0) {
                $UniqueNonTemp = @($NonTempPfr | Select-Object -Unique)
                $Shown = @($UniqueNonTemp | Select-Object -First 3)
                $ExtraCount = $UniqueNonTemp.Count - $Shown.Count
                $MoreText = if ($ExtraCount -gt 0) { " (+$ExtraCount more)" } else { "" }
                Write-CheckResult -Status "WARN" -CheckName "PendingFileRename" -Details "$($PfrEntries.Count) op(s) ($($NonTempPfr.Count) non-temp: $($Shown -join '; ')$MoreText) - Review before rebooting"
            } else {
                $UniqueTemp = @($PfrEntries | Select-Object -Unique)
                $Shown = @($UniqueTemp | Select-Object -First 2)
                $ExtraCount = $UniqueTemp.Count - $Shown.Count
                $MoreText = if ($ExtraCount -gt 0) { " (+$ExtraCount more)" } else { "" }
                Write-CheckResult -Status "PASS" -CheckName "PendingFileRename" -Details "$($PfrEntries.Count) temp cleanup op(s) only ($($Shown -join '; ')$MoreText) - Non-OS"
            }
        } else {
            Write-CheckResult -Status "PASS" -CheckName "Pending Reboot" -Details "No pending reboot flags detected"
        }

        # 4. Active Installers / Servicing Processes
        $ActiveInstallers = @()
        $RunningProcs = @(Get-Process -Name "TiWorker", "wusa", "dism" -ErrorAction SilentlyContinue)
        if ($RunningProcs.Count -gt 0) {
            $ProcNames = ($RunningProcs.Name | Select-Object -Unique) -join ", "
            $ActiveInstallers += "Process($ProcNames)"
        }
        $MsiMutex = $null
        try {
            $MsiMutex = [System.Threading.Mutex]::OpenExisting("Global\_MSIExecute")
            $ActiveInstallers += "WindowsInstaller(ActiveMSI)"
        } catch [System.Threading.WaitHandleCannotBeOpenedException] {
            Write-Verbose "No active MSI installation detected."
        } catch {
            Write-Verbose "Could not inspect MSI mutex: $($_.Exception.Message)"
        } finally {
            if ($null -ne $MsiMutex) { $MsiMutex.Dispose() }
        }
        if ($ActiveInstallers.Count -gt 0) {
            Write-CheckResult -Status "WARN" -CheckName "Active Installers" -Details "Detected: $($ActiveInstallers -join ', ') - Wait before patching"
        } else {
            Write-CheckResult -Status "PASS" -CheckName "Active Installers" -Details "No active MSI/CBS/DISM servicing detected"
        }

        # 5. Core Update Services
        $CoreServices = @("wuauserv", "bits", "cryptsvc", "TrustedInstaller")
        foreach ($SvcName in $CoreServices) {
            try {
                $Svc = Get-Service -Name $SvcName -ErrorAction Stop
                if ($null -eq $Svc) {
                    throw "Service object returned null."
                }
                if ($Svc.StartType -eq "Disabled") {
                    Write-CheckResult -Status "FAIL" -CheckName "Service ($SvcName)" -Details "Service is DISABLED"
                    $IssuesFound++
                } else {
                    Write-CheckResult -Status "PASS" -CheckName "Service ($SvcName)" -Details "State: $($Svc.Status) | StartType: $($Svc.StartType)"
                }
            } catch {
                Write-CheckResult -Status "FAIL" -CheckName "Service ($SvcName)" -Details "Could not query service: $($_.Exception.Message)"
                $IssuesFound++
            }
        }

        # 6. Update Source (WSUS with UseWUServer=1, or Direct Update + WinHTTP proxy & TCP 443)
        $WuPolicy = Get-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" -Name WUServer -ErrorAction SilentlyContinue
        $WuAuPolicy = Get-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU" -Name UseWUServer -ErrorAction SilentlyContinue
        $WuServer = if ($null -ne $WuPolicy -and -not [string]::IsNullOrWhiteSpace($WuPolicy.WUServer)) { $WuPolicy.WUServer.Trim() } else { $null }
        $UseWuServer = ($null -ne $WuAuPolicy -and $WuAuPolicy.UseWUServer -eq 1)

        if ($UseWuServer -and $WuServer) {
            try {
                $UriInput = if ($WuServer -match '^https?://') { $WuServer } else { "http://$WuServer" }
                $Uri = [System.Uri]$UriInput
                $Port = if ($Uri.Port -gt 0) { $Uri.Port } elseif ($Uri.Scheme -eq 'https') { 443 } else { 80 }
                if (Test-TcpPort -HostName $Uri.Host -Port $Port -TimeoutMs 2000) {
                    Write-CheckResult -Status "PASS" -CheckName "Update Source (WSUS)" -Details "$WuServer (UseWUServer=1; TCP $Port reachable)"
                } else {
                    Write-CheckResult -Status "WARN" -CheckName "Update Source (WSUS)" -Details "$WuServer (UseWUServer=1; TCP $Port unreachable within 2s)"
                }
            } catch {
                Write-CheckResult -Status "WARN" -CheckName "Update Source (WSUS)" -Details "$WuServer (Reachability check failed: $($_.Exception.Message))"
            }
        } elseif ($UseWuServer -and -not $WuServer) {
            Write-CheckResult -Status "WARN" -CheckName "Update Source (WSUS)" -Details "UseWUServer=1 is enabled, but WUServer URL is missing"
        } else {
            $StaleNote = if ($WuServer) { " [Note: WUServer=$WuServer ignored; UseWUServer!=1]" } else { "" }
            $WinHttpProxy = $null
            $ProxyUnknown = $false
            $OldEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = "Continue"
                $NetshOut = (& netsh winhttp show proxy 2>$null) -join "`n"
                if ($NetshOut -match 'Proxy Server\(s\)\s*:\s*([^\r\n]+)') {
                    $WinHttpProxy = $Matches[1].Trim()
                } elseif ($NetshOut -notmatch 'Direct access') {
                    $ProxyUnknown = $true
                }
            } catch {
                $ProxyUnknown = $true
            } finally {
                $ErrorActionPreference = $OldEap
            }

            if ($WinHttpProxy) {
                Write-CheckResult -Status "PASS" -CheckName "Update Source" -Details "Direct Windows Update via WinHTTP proxy ($WinHttpProxy; direct TCP probe skipped)$StaleNote"
            } else {
                $ProxyNote = if ($ProxyUnknown) { "WinHTTP proxy: check manually" } else { "WinHTTP: direct" }
                if (Test-TcpPort -HostName "sls.update.microsoft.com" -Port 443 -TimeoutMs 2000) {
                    Write-CheckResult -Status "PASS" -CheckName "Update Source" -Details "Direct Windows Update (sls.update.microsoft.com:443 reachable; $ProxyNote)$StaleNote"
                } else {
                    Write-CheckResult -Status "WARN" -CheckName "Update Source" -Details "Direct Windows Update (sls.update.microsoft.com:443 unreachable within 2s; $ProxyNote)$StaleNote"
                }
            }
        }

        # 7. Failover Cluster Node Detection
        $ClusterSvc = Get-Service -Name "ClusSvc" -ErrorAction SilentlyContinue
        if ($null -ne $ClusterSvc -and $ClusterSvc.Status -eq "Running") {
            Write-CheckResult -Status "WARN" -CheckName "Failover Cluster" -Details "ClusSvc is Running - Drain roles (Suspend-ClusterNode -Drain) before rebooting"
        } else {
            Write-CheckResult -Status "PASS" -CheckName "Failover Cluster" -Details "Not an active cluster node"
        }

        # 8. Time Sync Service & Actual Sync Status / Age (w32time)
        $TimeSvc = Get-Service -Name "w32time" -ErrorAction SilentlyContinue
        if ($null -eq $TimeSvc) {
            Write-CheckResult -Status "WARN" -CheckName "Time Sync (w32time)" -Details "Service not found"
        } elseif ($TimeSvc.Status -ne "Running") {
            Write-CheckResult -Status "WARN" -CheckName "Time Sync (w32time)" -Details "State: $($TimeSvc.Status) | StartType: $($TimeSvc.StartType)"
        } else {
            $OldEap = $ErrorActionPreference
            $W32Lines = @()
            $W32Exit = 1
            try {
                $ErrorActionPreference = "Continue"
                $W32Lines = @(& w32tm /query /status 2>&1)
                $W32Exit = $LASTEXITCODE
            } catch {
                $W32Exit = 1
            } finally {
                $ErrorActionPreference = $OldEap
            }

            if ($W32Exit -ne 0) {
                Write-CheckResult -Status "WARN" -CheckName "Time Sync (w32time)" -Details "Running, but w32tm /query /status failed (exit $W32Exit)"
            } else {
                $W32Text = $W32Lines -join "`n"
                $Stratum = if ($W32Text -match '(?m)^[^:\r\n]*Stratum[^:\r\n]*:\s*(\d+)') { [int]$Matches[1] } else { $null }
                $Source = if ($W32Text -match '(?m)^Source\s*:\s*([^\r\n]+)') { $Matches[1].Trim() } else { $null }
                $LastSync = if ($W32Text -match '(?m)^Last Successful Sync Time\s*:\s*([^\r\n]+)') { $Matches[1].Trim() } else { $null }

                $InfoParts = @()
                if ($Source) { $InfoParts += "Source: $Source" }
                if ($null -ne $Stratum) { $InfoParts += "Stratum: $Stratum" }
                if ($LastSync) { $InfoParts += "LastSync: $LastSync" }
                $SyncSummary = if ($InfoParts.Count -gt 0) { $InfoParts -join ' | ' } else { "Status queried" }

                $SyncAgeHours = $null
                if ($LastSync -and $LastSync -notmatch 'unspecified') {
                    $ParsedSync = [datetime]::MinValue
                    if ([datetime]::TryParse($LastSync, [System.Globalization.CultureInfo]::CurrentCulture, [System.Globalization.DateTimeStyles]::None, [ref]$ParsedSync)) {
                        $SyncAgeHours = ((Get-Date) - $ParsedSync).TotalHours
                    }
                }

                $Unsynced = ($null -ne $Stratum -and $Stratum -eq 0) -or
                            ($Source -match 'Local CMOS Clock|Free-running System Clock') -or
                            ($LastSync -match 'unspecified')
                $StaleSync = ($null -ne $SyncAgeHours -and $SyncAgeHours -gt 168)

                if ($Unsynced) {
                    Write-CheckResult -Status "WARN" -CheckName "Time Sync (w32time)" -Details "Running, but not synced to NTP/domain ($SyncSummary)"
                } elseif ($StaleSync) {
                    $SyncAgeDays = [math]::Round($SyncAgeHours / 24, 1)
                    Write-CheckResult -Status "WARN" -CheckName "Time Sync (w32time)" -Details "Last sync was $SyncAgeDays days ago ($SyncSummary)"
                } elseif (-not $Source -and $null -eq $Stratum) {
                    Write-CheckResult -Status "WARN" -CheckName "Time Sync (w32time)" -Details "Running, but could not parse status (verify with w32tm /query /status)"
                } else {
                    Write-CheckResult -Status "PASS" -CheckName "Time Sync (w32time)" -Details "Synced ($SyncSummary)"
                }
            }
        }

        # 9. Baseline Stopped Automatic Services (with DisplayName & ExitCode)
        try {
            $StoppedAuto = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object {
                $_.StartMode -eq "Auto" -and
                $_.DelayedAutoStart -ne $true -and
                $_.State -ne "Running" -and
                $_.Name -notin $ExcludeServices -and
                $_.Name -notmatch '^(cbdhsvc|CDPUserSvc|OneSyncSvc|WpnUserService|clr_optimization|gupdate)'
            })
            if ($StoppedAuto.Count -gt 0) {
                $SvcDetails = $StoppedAuto | ForEach-Object {
                    $ExitInfo = if ($_.ExitCode -eq 1066) { "ExitCode=1066/Svc=$($_.ServiceSpecificExitCode)" } else { "ExitCode=$($_.ExitCode)" }
                    "$($_.DisplayName) [$($_.Name), $ExitInfo]"
                }
                Write-CheckResult -Status "WARN" -CheckName "Stopped Auto Services" -Details ($SvcDetails -join ", ")
            } else {
                Write-CheckResult -Status "PASS" -CheckName "Stopped Auto Services" -Details "All expected automatic services are running"
            }
        } catch {
            Write-CheckResult -Status "WARN" -CheckName "Stopped Auto Services" -Details "Could not query services: $($_.Exception.Message)"
        }

        # 10. Recent Disk / NTFS Errors (Last 24h)
        try {
            $DiskErrors = @(Get-WinEvent -FilterHashtable @{
                LogName      = 'System'
                ProviderName = @('Disk', 'Ntfs')
                Level        = 2
                StartTime    = (Get-Date).AddHours(-24)
            } -ErrorAction Stop)
            Write-CheckResult -Status "WARN" -CheckName "Disk/NTFS Events (24h)" -Details "$($DiskErrors.Count) error event(s) (latest ID: $($DiskErrors[0].Id)) - Inspect before reboot"
        } catch {
            if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
                Write-CheckResult -Status "PASS" -CheckName "Disk/NTFS Events (24h)" -Details "0 disk or NTFS error events in System log"
            } else {
                Write-CheckResult -Status "WARN" -CheckName "Disk/NTFS Events (24h)" -Details "Could not query System log: $($_.Exception.Message)"
            }
        }

        # 11. Last Installed Patch (with age threshold)
        try {
            $LastPatch = Get-HotFix -ErrorAction Stop |
                Where-Object { $_.InstalledOn -is [datetime] } |
                Sort-Object InstalledOn -Descending |
                Select-Object -First 1
            if ($null -ne $LastPatch) {
                $DaysSincePatch = ((Get-Date).Date - $LastPatch.InstalledOn.Date).Days
                $InstalledDateStr = $LastPatch.InstalledOn.ToString('yyyy-MM-dd')
                if ($DaysSincePatch -lt 0) {
                    Write-CheckResult -Status "WARN" -CheckName "Last Installed KB" -Details "$($LastPatch.HotFixID) on $InstalledDateStr (Future date - check system clock)"
                } elseif ($DaysSincePatch -gt $MaxPatchAgeDays) {
                    Write-CheckResult -Status "WARN" -CheckName "Last Installed KB" -Details "$($LastPatch.HotFixID) on $InstalledDateStr ($DaysSincePatch days ago - Older than $MaxPatchAgeDays days)"
                } else {
                    Write-CheckResult -Status "PASS" -CheckName "Last Installed KB" -Details "$($LastPatch.HotFixID) on $InstalledDateStr ($DaysSincePatch days ago)"
                }
            } else {
                Write-CheckResult -Status "WARN" -CheckName "Last Installed KB" -Details "No KB entries with valid installation dates found"
            }
        } catch {
            Write-CheckResult -Status "WARN" -CheckName "Last Installed KB" -Details "Could not query hotfixes: $($_.Exception.Message)"
        }
    } catch {
        Write-CheckResult -Status "FAIL" -CheckName "Unexpected Error" -Details $_.Exception.Message
        $IssuesFound++
    }
}

Write-Host $Divider -ForegroundColor Cyan
if ($IssuesFound -gt 0) {
    Write-Host " RESULT: $IssuesFound blocking issue(s) found. Resolve before patching." -ForegroundColor Red
    $ExitCode = 1
} else {
    Write-Host " RESULT: Host passed critical pre-patch checks." -ForegroundColor Green
    $ExitCode = 0
}

if ($RunningFromFile) {
    Wait-BeforeExit -Skip:$NoPause
    exit $ExitCode
} else {
    Write-Host " (Interactive paste detected - skipping pause and exit to keep console open)" -ForegroundColor DarkGray
}
