<#
.SYNOPSIS
    Runs the vendored xclient_win_razor tests on the fake-MA MSI the job just built (Orbit RUN_TESTS).

.DESCRIPTION
    1. Finds xclient_fakema_*.msi in -OutDir.
    2. xclient_win_razor\setup.ps1 -TestsOnly: Python 3.9, PortableGit and the venv, under NWR_ROOT.
    3. xclient_win_razor\run_tests.ps1 -Msi <msi>: installs it, runs the tests, uninstalls it. With
       -IgnoreMA when a real MA is installed (the Orbit agent image has an ePO-managed Trellix Agent;
       the fake-MA XClient doesn't use it, and it is left as found).
    4. Copies the run's log folder (junit.xml, pytest.log, install/uninstall logs, results) to
       <OutDir>\test_logs, so it ships in the job's zip.
    Exit code: run_tests.ps1's (0 = all selected tests passed), or 2 if the tests could not start.

    Needs ARTIFACTORY_USER / ARTIFACTORY_TOKEN; XCLIENT_GITHUB_TOKEN (github.trellix.com read) for
    HXSim's source in the XClient repo.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File orbit\run_xclient_tests.ps1 -OutDir build\RelWithDebInfo-fakema\output
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutDir,
    [string]$Tests = 'tests',
    [string]$Label = 'orbit'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$razor = Join-Path $root 'xclient_win_razor'
function Write-Step([string]$Message) { Write-Host ''; Write-Host "=== $Message" -ForegroundColor Cyan }

try {
    $msi = Get-ChildItem $OutDir -Filter 'xclient_fakema_*.msi' | Select-Object -First 1
    if (-not $msi) { throw "No xclient_fakema_*.msi in $OutDir" }
    Write-Step "Tests on $($msi.Name)"
    Write-Host "Tests      : $Tests"
    Write-Host "NWR_ROOT   : $(if ($env:NWR_ROOT) { $env:NWR_ROOT } else { 'C:\nwr (default)' })"

    Write-Step 'Test toolchain (xclient_win_razor\setup.ps1 -TestsOnly)'
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $razor 'setup.ps1') -TestsOnly
    if ($LASTEXITCODE -ne 0) { throw "setup.ps1 -TestsOnly failed ($LASTEXITCODE)" }
}
catch {
    Write-Host "TESTS NOT RUN: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}

# A real MA (the Orbit agent image's) stays and is ignored; without one, run_tests.ps1 adds its fake key.
$realMa = (Test-Path 'C:\Program Files\McAfee\Agent\cmdagent.exe') -or
          ((Test-Path 'HKLM:\SOFTWARE\WOW6432Node\McAfee\Agent') -and
           $null -eq (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\McAfee\Agent' -Name FakeForXClient -ErrorAction SilentlyContinue))
# @(...) around the if: an if-expression unrolls a one-element array into a string, and splatting a string
# into powershell.exe passes garbage (it then exits 2 without running run_tests.ps1).
$maArgs = @(if ($realMa) { '-IgnoreMA' })
Write-Step "xclient_win_razor\run_tests.ps1 $($maArgs -join ' ')"
$logsBefore = @(Get-ChildItem (Join-Path $razor 'logs') -Directory -ErrorAction SilentlyContinue | ForEach-Object FullName)
& powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $razor 'run_tests.ps1') -Msi $msi.FullName @maArgs -Label $Label -Tests $Tests
$rc = $LASTEXITCODE
Write-Host "run_tests.ps1 exit code: $rc"

$runLogs = Get-ChildItem (Join-Path $razor 'logs') -Directory -ErrorAction SilentlyContinue |
           Where-Object { $_.FullName -notin $logsBefore } | Sort-Object LastWriteTime | Select-Object -Last 1
if ($runLogs) {
    $dest = Join-Path $OutDir 'test_logs'
    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    Copy-Item (Join-Path $runLogs.FullName '*') $dest -Recurse -Force
    Write-Host "Test logs copied to $dest"
} else {
    Write-Host 'No test log folder found' -ForegroundColor Yellow
}
exit $rc
