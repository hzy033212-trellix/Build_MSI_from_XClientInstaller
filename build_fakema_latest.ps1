<#
.SYNOPSIS
    Makes the fake-MA XClient MSI for the latest Orbit XClient installer build, and checks it against that build.

.DESCRIPTION
    1. Finds the latest Orbit installer build of -Release on Artifactory: the highest b<build>.<n> in
       XClientInstaller-local/WIN_<Release> that has its msi (lib\Artifactory.ps1). -Version pins one instead.
    2. Builds XClient against the fake MA SDK at the XClient commit that build was made from
       (fakema\build_fake_xclient.py, using win_razor's tooling; skipped if that commit is already built).
    3. Downloads that Orbit msi and swaps the fake mxAgent.dll into it (fakema\patch_msi.ps1)
       -> build\RelWithDebInfo-fakema\output\xclient_fakema_<version>_x64.msi
    4. compare_msi.ps1 against the Orbit msi. Fails unless mxAgent.dll is the only payload file that differs.

    The MSI is patched rather than rebuilt from XClientInstaller: its Conan dependencies (XClientBinaries,
    Audits, ...) are all published under one tag per release, so a local build takes whatever was published
    last, not the builds Orbit packaged.

    Needs ARTIFACTORY_USER / ARTIFACTORY_TOKEN, the WiX and UnifiedSigning Conan packages (any build_msi.ps1
    run), the Windows SDK's signtool, and win_razor with its venv and the fake-MA build prerequisites
    (win_razor\tools\xclient_fake_ma_build\README.md).

.PARAMETER Release
    XClient release to take the latest build of. Default: 50.4.0.

.PARAMETER Version
    Full Orbit version to build for instead of the latest, e.g. 50.4.0.127.

.PARAMETER WinRazor
    win_razor checkout. Default: win_razor next to this repo (e.g. Desktop\win_razor).

.PARAMETER Force
    Rebuild the fake-MA XClient even if its commit is already built.

.EXAMPLE
    .\build_fakema_latest.ps1
.EXAMPLE
    .\build_fakema_latest.ps1 -Version 50.4.0.127
#>
[CmdletBinding()]
param(
    [string]$Release = '50.4.0',
    [string]$Version,
    [string]$WinRazor,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $root 'lib\Artifactory.ps1')
function Write-Step([string]$Message) { Write-Host ''; Write-Host "=== $Message" -ForegroundColor Cyan }

if (-not $WinRazor) { $WinRazor = Join-Path (Split-Path -Parent $root) 'win_razor' }
$python = Join-Path $WinRazor 'venv\Scripts\python.exe'
if (-not (Test-Path $python)) { throw "win_razor venv not found: '$python'. Pass -WinRazor <win_razor checkout>." }
$WinRazor = (Resolve-Path $WinRazor).Path

try {
    $headers = Get-ArtifactoryHeaders
    Write-Step '1/4 Latest Orbit installer build'
    if ($Version) {
        if ($Version -notmatch '^(\d+\.\d+\.\d+)\.(\d+)$') { throw "-Version must look like 50.4.0.127, not '$Version'" }
        $orbit = Find-OrbitMsi $Matches[1] ([int]$Matches[2]) $headers
    } else {
        $orbit = Find-OrbitMsi $Release 0 $headers
    }
    Write-Host "Version    : $($orbit.Version)"
    Write-Host "Orbit msi  : $ArtifactoryUrl$($orbit.Path)"

    Write-Step "2/4 Fake-MA XClient at the commit $($orbit.Version) was built from"
    $pyArgs = @('-I', (Join-Path $root 'fakema\build_fake_xclient.py'), '--version', $orbit.Version, '--win-razor', $WinRazor)
    if ($Force) { $pyArgs += '--force' }
    $out = & $python @pyArgs | ForEach-Object { Write-Host $_; $_ }
    if ($LASTEXITCODE -ne 0) { throw "Fake-MA XClient build failed (exit code $LASTEXITCODE)" }
    $xclientInstall = ($out | Where-Object { $_ -like 'XCLIENT_INSTALL=*' } | Select-Object -Last 1) -replace '^XCLIENT_INSTALL=', ''
    if (-not $xclientInstall) { throw 'build_fake_xclient.py did not report its install folder' }

    Write-Step "3/4 Fake-MA MSI from Orbit $($orbit.Version)"
    $refDir = Join-Path $root 'reference'
    New-Item -ItemType Directory -Force -Path $refDir | Out-Null
    $orbitMsi = Join-Path $refDir ($orbit.Path -split '/')[-1]
    Get-Artifact $orbit.Path $orbitMsi $headers
    $msi = Join-Path $root "build\RelWithDebInfo-fakema\output\xclient_fakema_$($orbit.Version)_x64.msi"
    & (Join-Path $root 'fakema\patch_msi.ps1') -Msi $orbitMsi -MxAgent (Join-Path $xclientInstall 'bin\mxAgent.dll') -Out $msi

    Write-Step "4/4 Compare with Orbit $($orbit.Version)"
    $compareDir = Join-Path $root 'compare'
    & (Join-Path $root 'compare_msi.ps1') -Candidate $msi -Reference $orbitMsi -OutDir $compareDir
    $rows = Import-Csv (Join-Path $compareDir 'payload_diff.csv')
    $notSame = @($rows | Where-Object Status -ne 'SAME')
    if ($notSame.Count -ne 1 -or (Split-Path $notSame[0].File -Leaf) -ne 'mxAgent.dll' -or $notSame[0].Status -ne 'DIFFERENT') {
        $notSame | ForEach-Object { Write-Host "  [$($_.Status)] $($_.File)" -ForegroundColor Red }
        throw "Expected mxAgent.dll to be the only payload file that differs from Orbit $($orbit.Version)"
    }

    Write-Step 'SUCCESS'
    Write-Host "MSI        : $msi"
    Write-Host "Identical to Orbit $($orbit.Version) except mxAgent.dll (fake MA); test-signed"
    Write-Host "Test it    : powershell -ExecutionPolicy Bypass -File e2e\run_fake_ma_e2e.ps1 -Msi `"$msi`""
    exit 0
}
catch {
    Write-Host ''
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
