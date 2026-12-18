<#
.SYNOPSIS
    Post-Patching Verification & Health Check for Windows Server.
.DESCRIPTION
    Validates system state after a maintenance window: confirms recent reboot
    with exact boot timestamp, displays full Build.UBR version, verifies system
    drive free space, separates OS pending reboot flags from
    PendingFileRenameOperations pairs, checks active servicing processes, lists
    recently installed KBs, checks Windows Update installation failures (Event
    ID 20), unexpected shutdowns (41/6008), disk/NTFS errors, w32time sync
    status, and validates Automatic services with exit codes.
    Supports both CLI report export (-ExportReport) and an interactive Y/N save
    prompt to Desktop\PatchReports when run manually.
.PARAMETER MaxUptimeHours
    Maximum expected uptime in hours after a rebooted patch window (default: 24).
.PARAMETER HoursBack
    Lookback window in hours for installed KBs and event logs (default: 24).
.PARAMETER MinFreeSpaceGB
    Warning threshold in GB for free space on the system drive (default: 15).
.PARAMETER CriticalFreeSpaceGB
    Blocking failure threshold in GB for free space on the system drive (default: 5).
.PARAMETER ExcludeServices
    Automatic service names excluded from stopped-service checks.
.PARAMETER ExportReport
    Exports a plain-text validation report without prompting.
.PARAMETER ReportPath
    Target directory for the exported report file (default: current directory
    for -ExportReport, or Desktop\PatchReports for the interactive Y/N prompt).
.PARAMETER NoPause
    Skips interactive prompts (recommended for automated runners).
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 720)]
    [int]$MaxUptimeHours = 24,
    [ValidateRange(1, 720)]
    [int]$HoursBack = 24,
    [ValidateRange(1, 10000)]
    [int]$MinFreeSpaceGB = 15,
    [ValidateRange(1, 10000)]
    [int]$CriticalFreeSpaceGB = 5,
    [string[]]$ExcludeServices = @("sppsvc", "gpsvc", "RemoteRegistry", "edgeupdate", "MapsBroker"),
    [switch]$ExportReport,
    [string]$ReportPath = ".",
    [switch]$NoPause
)

$ErrorActionPreference = "Stop"
$IssuesFound = 0
$ExitCode = 0
$RunningFromFile = -not [string]::IsNullOrWhiteSpace($PSCommandPath)
$ReportLines = [System.Collections.Generic.List[string]]::new()
$Divider = "=" * 60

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
    $ReportLines.Add("[$Status] $CheckName : $Details")
}

$Header = "Windows Post-Patch Verification Report - $env:COMPUTERNAME ($(Get-Date -Format 'yyyy-MM-dd HH:mm:ss'))"
Write-Host $Divider -ForegroundColor Cyan
Write-Host " $Header" -ForegroundColor Cyan
Write-Host $Divider -ForegroundColor Cyan
$ReportLines.Add($Divider)
$ReportLines.Add($Header)
$ReportLines.Add($Divider)

# Runtime Administrator check (replaces #Requires so errors stay visible)
$CurrentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$CurrentPrincipal = [Security.Principal.WindowsPrincipal]::new($CurrentIdentity)
$IsAdmin = $CurrentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

if (-not $IsAdmin) {
    Write-CheckResult -Status "FAIL" -CheckName "Privileges" -Details "Administrator rights required. Right-click and run PowerShell as Administrator."
    $IssuesFound++
} else {
    try {
        # 1. OS Build (including UBR) & Post-Reboot Uptime Verification
        $LastBoot = $null
        try {
            $OS = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
            if ($null -eq $OS -or $null -eq $OS.LastBootUpTime) {
                throw "OS metadata or LastBootUpTime was empty."
            }
            $LastBoot = $OS.LastBootUpTime
            $CV = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -Name UBR -ErrorAction SilentlyContinue
            $BuildDisplay = if ($null -ne $CV -and $null -ne $CV.UBR) { "$($OS.BuildNumber).$($CV.UBR)" } else { "$($OS.BuildNumber)" }

            $Uptime = (Get-Date) - $LastBoot
            $TotalHours = [math]::Round($Uptime.TotalHours, 1)
            $LastBootText = $LastBoot.ToString('yyyy-MM-dd HH:mm:ss')
            $UptimeText = "$($Uptime.Days) days, $($Uptime.Hours) hours, $($Uptime.Minutes) mins (${TotalHours}h, Last boot: $LastBootText)"

            Write-CheckResult -Status "PASS" -CheckName "OS Build" -Details "$($OS.Caption) (Build $BuildDisplay)"
            if ($Uptime.TotalHours -gt $MaxUptimeHours) {
                Write-CheckResult -Status "WARN" -CheckName "Reboot Verification" -Details "Uptime is $UptimeText - Verify if reboot was skipped"
            } elseif ($Uptime.TotalMinutes -lt 5) {
                Write-CheckResult -Status "PASS" -CheckName "Reboot Verification" -Details "Recent reboot confirmed: $UptimeText (Very recent boot - delayed services may still be starting)"
            } else {
                Write-CheckResult -Status "PASS" -CheckName "Reboot Verification" -Details "Reboot confirmed: $UptimeText"
            }
        } catch {
            Write-CheckResult -Status "FAIL" -CheckName "OS & Reboot Verification" -Details "Failed to query OS info: $($_.Exception.Message)"
            $IssuesFound++
        }

        # 2. System Drive Free Space (Confirm patching did not exhaust space)
        try {
            $SysDrive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'" -ErrorAction Stop
            if ($null -eq $SysDrive -or $null -eq $SysDrive.Size -or $SysDrive.Size -le 0 -or $null -eq $SysDrive.FreeSpace) {
                throw "Could not retrieve free space for $($env:SystemDrive)."
            }
            $TotalGB = [math]::Round($SysDrive.Size / 1GB, 2)
            $FreeGB = [math]::Round($SysDrive.FreeSpace / 1GB, 2)
            $FreePct = [math]::Round(($SysDrive.FreeSpace / $SysDrive.Size) * 100, 1)
            if ($FreeGB -lt $CriticalFreeSpaceGB) {
                Write-CheckResult -Status "FAIL" -CheckName "Disk Space ($($env:SystemDrive))" -Details "$FreeGB GB free of $TotalGB GB ($FreePct% free - Below critical $CriticalFreeSpaceGB GB)"
                $IssuesFound++
            } elseif ($FreeGB -lt $MinFreeSpaceGB) {
                Write-CheckResult -Status "WARN" -CheckName "Disk Space ($($env:SystemDrive))" -Details "$FreeGB GB free of $TotalGB GB ($FreePct% free - Below recommended $MinFreeSpaceGB GB)"
            } else {
                Write-CheckResult -Status "PASS" -CheckName "Disk Space ($($env:SystemDrive))" -Details "$FreeGB GB free of $TotalGB GB ($FreePct% free)"
            }
        } catch {
            Write-CheckResult -Status "FAIL" -CheckName "Disk Space ($($env:SystemDrive))" -Details "Query failed: $($_.Exception.Message)"
            $IssuesFound++
        }

        # 3. Pending Reboot Flags (OS flags fail; PendingFileRenameOperations parsed in pairs)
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
            Write-CheckResult -Status "FAIL" -CheckName "Pending Reboot State" -Details "Still pending ($($OsRebootReasons -join ', '))$ExtraPfr - Additional reboot required"
            $IssuesFound++
        } elseif ($PfrEntries.Count -gt 0) {
            if ($NonTempPfr.Count -gt 0) {
                $UniqueNonTemp = @($NonTempPfr | Select-Object -Unique)
                $Shown = @($UniqueNonTemp | Select-Object -First 3)
                $ExtraCount = $UniqueNonTemp.Count - $Shown.Count
                $MoreText = if ($ExtraCount -gt 0) { " (+$ExtraCount more)" } else { "" }
                Write-CheckResult -Status "WARN" -CheckName "PendingFileRename" -Details "$($PfrEntries.Count) op(s) ($($NonTempPfr.Count) non-temp: $($Shown -join '; ')$MoreText) - Verify if reboot is needed"
            } else {
                $UniqueTemp = @($PfrEntries | Select-Object -Unique)
                $Shown = @($UniqueTemp | Select-Object -First 2)
                $ExtraCount = $UniqueTemp.Count - $Shown.Count
                $MoreText = if ($ExtraCount -gt 0) { " (+$ExtraCount more)" } else { "" }
                Write-CheckResult -Status "PASS" -CheckName "Pending Reboot State" -Details "Clean (OS flags clear; $($PfrEntries.Count) temp cleanup op(s): $($Shown -join '; ')$MoreText)"
            }
        } else {
            Write-CheckResult -Status "PASS" -CheckName "Pending Reboot State" -Details "Clean (no pending reboot flags)"
        }

        # 4. Active Installers / Post-Reboot Servicing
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
            Write-CheckResult -Status "WARN" -CheckName "Active Installers" -Details "Detected: $($ActiveInstallers -join ', ') - Post-reboot servicing may still be running"
        } else {
            Write-CheckResult -Status "PASS" -CheckName "Active Installers" -Details "No active MSI/CBS/DISM servicing detected"
        }

        # 5. Recently Installed KBs (Get-HotFix stores date only, not exact install time)
        $Cutoff = (Get-Date).AddHours(-$HoursBack)
        $CutoffDate = $Cutoff.Date
        try {
            $RecentKBs = @(Get-HotFix -ErrorAction Stop |
                Where-Object { $_.InstalledOn -is [datetime] -and $_.InstalledOn -ge $CutoffDate } |
                Sort-Object InstalledOn -Descending)
            if ($RecentKBs.Count -gt 0) {
                $KBList = ($RecentKBs.HotFixID | Select-Object -Unique) -join ", "
                Write-CheckResult -Status "PASS" -CheckName "Recent KBs (since $($CutoffDate.ToString('yyyy-MM-dd')))" -Details $KBList
            } else {
                Write-CheckResult -Status "WARN" -CheckName "Recent KBs (since $($CutoffDate.ToString('yyyy-MM-dd')))" -Details "No new KBs recorded (date-level check)"
            }
        } catch {
            Write-CheckResult -Status "WARN" -CheckName "Recent KBs" -Details "Could not query hotfixes: $($_.Exception.Message)"
        }

        # 6. Windows Update Client Installation Failures (Event ID 20)
        $EventStart = if ($null -ne $LastBoot -and $LastBoot -gt $Cutoff) { $LastBoot } else { $Cutoff }
        $EventScope = if ($null -ne $LastBoot -and $LastBoot -gt $Cutoff) { "since last boot" } else { "in last $HoursBack hours" }
        try {
            $WUErrors = @(Get-WinEvent -FilterHashtable @{
                LogName      = 'System'
                ProviderName = 'Microsoft-Windows-WindowsUpdateClient'
                Level        = 2
                Id           = 20
                StartTime    = $EventStart
            } -ErrorAction Stop)
            if ($WUErrors.Count -gt 0) {
                $FirstMsg = ($WUErrors[0].Message -replace '\s+', ' ').Trim()
                Write-CheckResult -Status "FAIL" -CheckName "WindowsUpdate Events" -Details "$($WUErrors.Count) installation failure(s) ${EventScope}: $FirstMsg"
                $IssuesFound++
            } else {
                Write-CheckResult -Status "PASS" -CheckName "WindowsUpdate Events" -Details "0 installation failures $EventScope"
            }
        } catch {
            if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
                Write-CheckResult -Status "PASS" -CheckName "WindowsUpdate Events" -Details "0 installation failures $EventScope"
            } else {
                Write-CheckResult -Status "WARN" -CheckName "WindowsUpdate Events" -Details "Could not query System log: $($_.Exception.Message)"
            }
        }

        # 7. Unexpected Shutdowns / Crashes (Event ID 41 & 6008 in lookback window)
        try {
            $RawShutdowns = @(Get-WinEvent -FilterHashtable @{
                LogName      = 'System'
                ProviderName = @('Microsoft-Windows-Kernel-Power', 'EventLog')
                Id           = @(41, 6008)
                StartTime    = $Cutoff
            } -ErrorAction Stop)
            $ShutdownEvents = @($RawShutdowns | Where-Object {
                ($_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $_.Id -eq 41) -or
                ($_.ProviderName -eq 'EventLog' -and $_.Id -eq 6008)
            })
            if ($ShutdownEvents.Count -gt 0) {
                $LatestShutdownTime = $ShutdownEvents[0].TimeCreated.ToString('yyyy-MM-dd HH:mm:ss')
                Write-CheckResult -Status "WARN" -CheckName "Unexpected Shutdowns (${HoursBack}h)" -Details "$($ShutdownEvents.Count) event(s) (latest ID $($ShutdownEvents[0].Id) at $LatestShutdownTime) - Verify clean reboot"
            } else {
                Write-CheckResult -Status "PASS" -CheckName "Unexpected Shutdowns (${HoursBack}h)" -Details "0 unexpected shutdown or crash events"
            }
        } catch {
            if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
                Write-CheckResult -Status "PASS" -CheckName "Unexpected Shutdowns (${HoursBack}h)" -Details "0 unexpected shutdown or crash events"
            } else {
                Write-CheckResult -Status "WARN" -CheckName "Unexpected Shutdowns (${HoursBack}h)" -Details "Could not query System log: $($_.Exception.Message)"
            }
        }

        # 8. Recent Disk / NTFS Errors
        try {
            $DiskErrors = @(Get-WinEvent -FilterHashtable @{
                LogName      = 'System'
                ProviderName = @('Disk', 'Ntfs')
                Level        = 2
                StartTime    = $EventStart
            } -ErrorAction Stop)
            if ($DiskErrors.Count -gt 0) {
                Write-CheckResult -Status "WARN" -CheckName "Disk/NTFS Events" -Details "$($DiskErrors.Count) error event(s) $EventScope (latest ID: $($DiskErrors[0].Id)) - Inspect System log"
            } else {
                Write-CheckResult -Status "PASS" -CheckName "Disk/NTFS Events" -Details "0 disk or NTFS error events $EventScope"
            }
        } catch {
            if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') {
                Write-CheckResult -Status "PASS" -CheckName "Disk/NTFS Events" -Details "0 disk or NTFS error events $EventScope"
            } else {
                Write-CheckResult -Status "WARN" -CheckName "Disk/NTFS Events" -Details "Could not query System log: $($_.Exception.Message)"
            }
        }

        # 9. Time Sync Service & Actual Sync Status / Age (w32time)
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

        # 10. Automatic Services Health (with DisplayName & ExitCode)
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
                Write-CheckResult -Status "FAIL" -CheckName "Automatic Services" -Details "Stopped services detected: $($SvcDetails -join ', ')"
                $IssuesFound++
            } else {
                Write-CheckResult -Status "PASS" -CheckName "Automatic Services" -Details "All expected automatic services are running"
            }
        } catch {
            Write-CheckResult -Status "WARN" -CheckName "Automatic Services" -Details "Could not query services: $($_.Exception.Message)"
        }
    } catch {
        Write-CheckResult -Status "FAIL" -CheckName "Unexpected Error" -Details $_.Exception.Message
        $IssuesFound++
    }
}

Write-Host $Divider -ForegroundColor Cyan
$ReportLines.Add($Divider)
if ($IssuesFound -gt 0) {
    $Summary = "RESULT: $IssuesFound post-patch issue(s) detected. Investigate before closing Change Ticket."
    Write-Host " $Summary" -ForegroundColor Red
    $ReportLines.Add($Summary)
    $ExitCode = 1
} else {
    $Summary = "RESULT: Host passed all post-patch verification checks."
    Write-Host " $Summary" -ForegroundColor Green
    $ReportLines.Add($Summary)
    $ExitCode = 0
}

# Report export: automatic via -ExportReport, or interactive Y/N prompt to Desktop\PatchReports
$DoExport = [bool]$ExportReport
$TargetReportPath = $ReportPath
$IsNonInteractiveArg = [bool]([Environment]::GetCommandLineArgs() | Where-Object { $_ -match '^-{1,2}NonI(nteractive)?$' })
$IsInteractiveConsole = (-not $NoPause) -and (-not $IsNonInteractiveArg) -and ($Host.Name -eq 'ConsoleHost') -and (-not [Console]::IsInputRedirected)

if (-not $DoExport -and $IsInteractiveConsole) {
    $DesktopDir = [Environment]::GetFolderPath('Desktop')
    if ([string]::IsNullOrWhiteSpace($DesktopDir)) {
        $DesktopDir = Join-Path -Path $env:USERPROFILE -ChildPath "Desktop"
    }
    $DefaultInteractiveDir = Join-Path -Path $DesktopDir -ChildPath "PatchReports"
    $PromptTargetDir = if ($ReportPath -eq ".") { $DefaultInteractiveDir } else { $ReportPath }

    Write-Host ""
    try {
        $SaveAnswer = Read-Host "Save report to '$PromptTargetDir'? (Y/N)"
        if ($SaveAnswer -match '^[Yy]') {
            $DoExport = $true
            $TargetReportPath = $PromptTargetDir
        } else {
            Write-Host " Report not saved." -ForegroundColor DarkGray
        }
    } catch {
        Write-Verbose "Interactive report prompt skipped: $($_.Exception.Message)"
    }
}

if ($DoExport) {
    try {
        if (-not (Test-Path -LiteralPath $TargetReportPath)) {
            New-Item -ItemType Directory -Path $TargetReportPath -Force | Out-Null
        }
        $TargetDir = (Resolve-Path -LiteralPath $TargetReportPath -ErrorAction Stop).ProviderPath
        $FileName = "PostPatch-Report-$($env:COMPUTERNAME)-$(Get-Date -Format 'yyyyMMdd-HHmm').txt"
        $FullReportPath = Join-Path -Path $TargetDir -ChildPath $FileName
        $Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        [System.IO.File]::WriteAllLines($FullReportPath, $ReportLines.ToArray(), $Utf8NoBom)
        Write-Host " Report saved to: $FullReportPath" -ForegroundColor Cyan
    } catch {
        Write-CheckResult -Status "WARN" -CheckName "Report Export" -Details "Failed to save report: $($_.Exception.Message)"
    }
}

if ($RunningFromFile) {
    Wait-BeforeExit -Skip:$NoPause
    exit $ExitCode
} else {
    Write-Host " (Interactive paste detected - skipping pause and exit to keep console open)" -ForegroundColor DarkGray
}
