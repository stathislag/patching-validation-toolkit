# SPDX-License-Identifier: MIT
# Runs both Windows scripts on a real Windows Server. Used by GitHub Actions.
# It stops the Print Spooler for a moment, so do not run it on a real server.
$ErrorActionPreference = 'Stop'
$Shell = (Get-Process -Id $PID).Path
$Scripts = Join-Path (Split-Path $PSScriptRoot) 'scripts'
$BaselineFile = Join-Path $env:ProgramData 'PatchCheck\baseline.json'
$script:Errors = 0

function Invoke-Script {
    param([string]$Name, [string[]]$Options)
    $Output = & $Shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Scripts $Name) -NoPause @Options | Out-String -Width 500
    [pscustomobject]@{ Text = $Output; Code = $LASTEXITCODE }
}

function Assert-That {
    param([string]$Description, [bool]$Condition)
    if ($Condition) { Write-Host "ok: $Description" }
    else { Write-Host "NOT OK: $Description"; $script:Errors++ }
}

Set-Service Spooler -StartupType Automatic
Start-Service Spooler
if (Test-Path $BaselineFile) { Remove-Item $BaselineFile }

$Run = Invoke-Script 'Invoke-PostPatchCheck.ps1'
Assert-That 'warns when there is no baseline' ($Run.Text -match '\[WARN\] Baseline : Not found')

$Run = Invoke-Script 'Invoke-PrePatchCheck.ps1'
Write-Host $Run.Text
Assert-That 'pre-check saves the baseline' ($Run.Text -match '\[PASS\] Baseline : Saved, [1-9]')
Assert-That 'pre-check has no broken checks' ($Run.Text -notmatch 'Query failed')
Assert-That 'pre-check reaches the result' ($Run.Text -match 'RESULT:')

$Run = Invoke-Script 'Invoke-PostPatchCheck.ps1'
Assert-That 'running service is not reported' ($Run.Text -notmatch '\[Spooler\]')

# A second pre-check must not replace the baseline, unless it is asked to or the baseline is old
$First = Get-Content $BaselineFile -Raw
Start-Sleep -Seconds 1
$Run = Invoke-Script 'Invoke-PrePatchCheck.ps1'
Assert-That 'second pre-check warns' ($Run.Text -match '\[WARN\] Baseline : Already saved at')
Assert-That 'second pre-check changes nothing' ((Get-Content $BaselineFile -Raw) -eq $First)
$Run = Invoke-Script 'Invoke-PrePatchCheck.ps1' '-NewBaseline'
Assert-That '-NewBaseline replaces it' ($Run.Text -match '\[PASS\] Baseline : Saved')
Assert-That 'the replaced baseline is kept as a copy' ((Get-Content ($BaselineFile -replace 'baseline.json', 'baseline.previous.json') -Raw) -eq $First)
$Data = Get-Content $BaselineFile -Raw | ConvertFrom-Json
$Data.Saved = (Get-Date).AddHours(-30).ToString('yyyy-MM-dd HH:mm:ss')
$Data | ConvertTo-Json | Set-Content $BaselineFile -Encoding UTF8
$Run = Invoke-Script 'Invoke-PrePatchCheck.ps1'
Assert-That 'a baseline older than 24 hours is replaced' ($Run.Text -match '\[PASS\] Baseline : Saved')

Stop-Service Spooler -Force
$Folder = Join-Path ([IO.Path]::GetTempPath()) 'patch-report'
$Run = Invoke-Script 'Invoke-PostPatchCheck.ps1' '-ExportReport', '-ReportPath', $Folder
Write-Host $Run.Text
Assert-That 'service that stopped is a FAIL' ($Run.Text -match '\[FAIL\] .*\[Spooler\] : Running before, not running now')
Assert-That 'exit code is 1 on FAIL' ($Run.Code -eq 1)
Assert-That 'post-check has no broken checks' ($Run.Text -notmatch 'Query failed|Could not read')
Assert-That 'report is saved' ((Get-Content (Join-Path $Folder '*.txt') -Raw) -match '\[Spooler\]')

$null = Invoke-Script 'Invoke-PrePatchCheck.ps1' '-NewBaseline'
$Run = Invoke-Script 'Invoke-PostPatchCheck.ps1'
Assert-That 'service stopped before patching is only a WARN' ($Run.Text -match '\[WARN\] .*\[Spooler\] : Already stopped before patching')

Start-Service Spooler
Write-Host "$script:Errors problem(s)"
exit [int]($script:Errors -gt 0)
