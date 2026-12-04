<#
.SYNOPSIS
    Makes the fake-MA XClient MSI for an Orbit XClient installer build (default: the latest), and checks it.

.DESCRIPTION
    1. Finds the Orbit installer build on Artifactory: the highest b<build>.<n> in
       XClientInstaller-local/WIN_<Release> that has its msi (lib\Artifactory.ps1), or -Version. Its console
       log names the XCBins build it packaged, whose console log names the XClient commit.
    2. Builds XClient against the fake MA SDK at that commit (fakema\Build-FakeXClient.ps1; downloads the
       build tools the host lacks).
    3. Downloads that Orbit msi and swaps the fake mxAgent.dll into it (fakema\patch_msi.ps1)
       -> <OutDir>\xclient_fakema_<version>_x64.msi (+ .sha256), test-signed.
    4. compare_msi.ps1 against the Orbit msi. Fails unless mxAgent.dll is the only payload file that differs.
    5. Writes <OutDir>\source.json: the Orbit msi, XCBins build, XClient and ma-sdk-fake commits.

    The MSI is patched rather than rebuilt from XClientInstaller: its Conan dependencies (XClientBinaries,
    Audits, ...) are published under one tag per release and overwritten, so a rebuild takes whatever was
    published last, not the binaries Orbit packaged. Patched, it installs and runs without Trellix Agent and
    is otherwise byte-identical to the Orbit build, so xclient_win_razor looks its version up as is.

    Needs ARTIFACTORY_USER / ARTIFACTORY_TOKEN, read access to XClient and ma-sdk-fake (GH_USER / GH_TOKEN
    or git's credentials), VS 2022 (MSVC 14.35), Windows SDK 10.0.22621 and the WDK; Conan logged in.

.PARAMETER Release
    XClient release to take the latest build of. Default: 50.4.0.

.PARAMETER Version
    Full Orbit version instead of the latest, e.g. 50.4.0.292. 'latest' or empty: the latest.

.PARAMETER WorkDir
    Fake-MA build folder; keep it short (MAX_PATH). Default: C:\fm.

.PARAMETER OutDir
    Output folder. Default: build\RelWithDebInfo-fakema\output next to this script.

.EXAMPLE
    .\build_fakema_latest.ps1 -Version 50.4.0.292 -WorkDir E:\fm
#>
[CmdletBinding()]
param(
    [string]$Release = '50.4.0',
    [string]$Version,
    [string]$WorkDir = 'C:\fm',
    [string]$OutDir,
    [string]$MaSdkFakeRepo = 'https://github.trellix.com/zhengyu-huang/ma-sdk-fake.git',
    [string]$MaSdkFakeRef = 'main',
    # Test signatures on the fake mxAgent.dll (fakema\patch_msi.ps1): Both (Enterprise + PPL) or Enterprise only.
    [ValidateSet('Both', 'Enterprise')][string]$MxAgentSignatures = 'Both',
    # The WiX (DTF) and UnifiedSigning (test certificate) packages patch_msi.ps1 uses, as XClientInstaller pins them.
    [string[]]$PatchPackages = @('WiX/v3.11.2@UnifiedPackages/production', 'UnifiedSigning/v251021@UnifiedPackages/production')
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $root 'lib\Artifactory.ps1')
function Write-Step([string]$Message) { Write-Host ''; Write-Host "=== $Message" -ForegroundColor Cyan }
if (-not $OutDir) { $OutDir = Join-Path $root 'build\RelWithDebInfo-fakema\output' }

try {
    $headers = Get-ArtifactoryHeaders
    Write-Step '1/5 Orbit installer build'
    if ($Version -and $Version -ne 'latest') {
        if ($Version -notmatch '^(\d+\.\d+\.\d+)\.(\d+)$') { throw "-Version must look like 50.4.0.292, not '$Version'" }
        $orbit = Find-OrbitMsi $Matches[1] ([int]$Matches[2]) $headers
    } else {
        $orbit = Find-OrbitMsi $Release 0 $headers
    }
    $source = Get-XClientSource $orbit.Path $headers
    Write-Host "Version    : $($orbit.Version)"
    Write-Host "Orbit msi  : $ArtifactoryUrl$($orbit.Path)"
    Write-Host "XCBins     : $ArtifactoryUrl$($source.XCBins)"
    Write-Host "XClient    : $($source.Branch) @ $($source.Commit)"
    # XCBins folder b<build>.<n>: <build> is the build number Orbit's binaries carry (mxAgent.dll <a.b.c>.<build>).
    if ($source.XCBins -notmatch '/b(\d+)\.\d+$') { throw "Can't read the build number from XCBins folder $($source.XCBins)" }
    $xcbinsBuild = [int]$Matches[1]
    Write-Host "Bin build  : $xcbinsBuild (stamped into the fake mxAgent.dll)"

    Write-Step "2/5 Fake-MA XClient at $($source.Commit)"
    $out = & (Join-Path $root 'fakema\Build-FakeXClient.ps1') -Commit $source.Commit -WorkDir $WorkDir `
             -MaSdkFakeRepo $MaSdkFakeRepo -MaSdkFakeRef $MaSdkFakeRef -BuildNumber $xcbinsBuild | ForEach-Object { Write-Host $_; $_ }
    $xclientInstall = ($out | Where-Object { $_ -like 'XCLIENT_INSTALL=*' } | Select-Object -Last 1) -replace '^XCLIENT_INSTALL=', ''
    if (-not $xclientInstall) { throw 'Build-FakeXClient.ps1 did not report its install folder' }
    $fakeSource = Get-Content (Join-Path $xclientInstall 'fakema_source.json') -Raw | ConvertFrom-Json

    Write-Step "3/5 Fake-MA MSI from Orbit $($orbit.Version)"
    # Build-FakeXClient.ps1 left CONAN_USER_HOME on its own Conan home; patch_msi.ps1 takes WiX and the test
    # certificate from the packages there.
    $pkgDir = Join-Path $WorkDir 'patch_packages'
    foreach ($ref in $PatchPackages) {
        & conan install $ref -pr Windows-x86_64-RelWithDebInfo -if $pkgDir | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "conan install $ref failed ($LASTEXITCODE)" }
    }
    $conanHome = (& conan config home | Select-Object -Last 1).Trim()
    $refDir = Join-Path $WorkDir 'reference'
    New-Item -ItemType Directory -Force -Path $refDir | Out-Null
    $orbitMsi = Join-Path $refDir ($orbit.Path -split '/')[-1]
    Get-Artifact $orbit.Path $orbitMsi $headers
    $msi = Join-Path $OutDir "xclient_fakema_$($orbit.Version)_x64.msi"
    & (Join-Path $root 'fakema\patch_msi.ps1') -Msi $orbitMsi -MxAgent (Join-Path $xclientInstall 'bin\mxAgent.dll') -Out $msi -ConanHome $conanHome -MxAgentSignatures $MxAgentSignatures

    Write-Step "4/5 Compare with Orbit $($orbit.Version)"
    $compareDir = Join-Path $WorkDir 'compare'   # holds both MSIs unpacked: kept out of OutDir
    & (Join-Path $root 'compare_msi.ps1') -Candidate $msi -Reference $orbitMsi -OutDir $compareDir
    $rows = Import-Csv (Join-Path $compareDir 'payload_diff.csv')
    $notSame = @($rows | Where-Object Status -ne 'SAME')
    if ($notSame.Count -ne 1 -or (Split-Path $notSame[0].File -Leaf) -ne 'mxAgent.dll' -or $notSame[0].Status -ne 'DIFFERENT') {
        $notSame | ForEach-Object { Write-Host "  [$($_.Status)] $($_.File)" -ForegroundColor Red }
        throw "Expected mxAgent.dll to be the only payload file that differs from Orbit $($orbit.Version)"
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $OutDir 'compare') | Out-Null
    Copy-Item (Join-Path $compareDir '*') (Join-Path $OutDir 'compare') -Include *.txt, *.csv

    Write-Step '5/5 source.json'
    [ordered]@{
        version            = $orbit.Version
        msi                = Split-Path $msi -Leaf
        sha256             = (Get-FileHash $msi).Hash
        orbit_msi          = "$ArtifactoryUrl$($orbit.Path)"
        xcbins             = "$ArtifactoryUrl$($source.XCBins)"
        xclient_branch     = $source.Branch
        xclient_commit     = $source.Commit
        ma_sdk_fake_repo   = $fakeSource.ma_sdk_fake_repo
        ma_sdk_fake_commit = $fakeSource.ma_sdk_fake_commit
        differs_from_orbit = 'mxAgent.dll only (fake MA SDK); test-signed'
        mxagent_signatures = $(if ($MxAgentSignatures -eq 'Both') { 'Trellix Test Enterprise + Trellix Test PPL' } else { 'Trellix Test Enterprise' })
    } | ConvertTo-Json | Set-Content (Join-Path $OutDir 'source.json')
    Get-Content (Join-Path $OutDir 'source.json') | Write-Host

    Write-Step 'SUCCESS'
    Write-Host "MSI        : $msi"
    Write-Host "Identical to Orbit $($orbit.Version) except mxAgent.dll (fake MA); test-signed"
    exit 0
}
catch {
    Write-Host ''
    Write-Host "FAILED: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
