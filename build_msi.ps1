<#
.SYNOPSIS
    Builds the XClient Windows .msi from an XClientInstaller source tree.

.DESCRIPTION
    Runs the verified local build flow out-of-source:
      0. (-Pull) Clone or fast-forward XClientInstaller from GitHub
      1. Load the VS 2022 x64 build environment (vcvars64.bat)
      2. conan install   (dependencies + payload staging)
      3. cmake configure (dev/test signing - production signing only works on Orbit)
      4. cmake --build   (xc-utility, actions.dll, WiX candle/light, signing)
      5. Verify the MSI signature and collect outputs

    Everything (build tree, MSI, logs) goes under <BuildRoot>\<BuildType>.

.PARAMETER SourcePath
    Path to the XClientInstaller source folder (contains conanfile.py).
    Default: .\src\XClientInstaller next to this script (the clone managed by -Pull).

.PARAMETER Pull
    Before building, clone SourcePath from RepoUrl if it doesn't exist, or fetch and
    fast-forward it to origin/<Branch>. Stops if tracked files have local changes.

.PARAMETER RepoUrl
    XClientInstaller git URL. Default: https://github.trellix.com/unified-agent/XClientInstaller.git

.PARAMETER Branch
    Branch to clone/pull. Default: develop.

.PARAMETER BuildType
    RelWithDebInfo (default) or Debug.

.PARAMETER Channel
    Conan user/channel. Default UnifiedAgent/production (v50.4.0 packages are not on develop).

.PARAMETER BuildRoot
    Root build folder. Default: .\build next to this script.

.PARAMETER Clean
    Delete the existing build folder for this BuildType before building.

.PARAMETER SkipConanInstall
    Reuse previously installed dependencies (skips step 2).

.PARAMETER ConanExe
    Path to conan.exe. Default: C:\venv3\Scripts\conan.exe, else conan on PATH.

.EXAMPLE
    .\build_msi.ps1 -Pull -Clean
    Pulls the latest develop into .\src\XClientInstaller and does a full rebuild.
.EXAMPLE
    .\build_msi.ps1 -SourcePath C:\Users\me\Desktop\XClientInstaller-develop
.EXAMPLE
    .\build_msi.ps1 -SourcePath ..\XClientInstaller-develop -BuildType Debug -Clean
#>
[CmdletBinding()]
param(
    [string]$SourcePath,

    [switch]$Pull,

    [string]$RepoUrl = 'https://github.trellix.com/unified-agent/XClientInstaller.git',

    [string]$Branch = 'develop',

    [ValidateSet('RelWithDebInfo', 'Debug')]
    [string]$BuildType = 'RelWithDebInfo',

    [string]$Channel = 'UnifiedAgent/production',

    [string]$BuildRoot,

    [switch]$Clean,

    [switch]$SkipConanInstall,

    [string]$ConanExe
)

$ErrorActionPreference = 'Stop'
$startTime = Get-Date

# ---------------------------------------------------------------------------
# Paths
# ---------------------------------------------------------------------------
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $BuildRoot) { $BuildRoot = Join-Path $scriptDir 'build' }
if (-not $SourcePath) { $SourcePath = Join-Path $scriptDir 'src\XClientInstaller' }

# Runs git and fails on non-zero exit (git writes progress to stderr, so don't treat that as an error).
function Invoke-Git {
    $ErrorActionPreference = 'Continue'
    & git @args 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed with exit code $LASTEXITCODE" }
}

if ($Pull) {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git not found on PATH (needed for -Pull).' }
    if (-not (Test-Path $SourcePath)) {
        Write-Host "Cloning $RepoUrl ($Branch) into $SourcePath"
        Invoke-Git clone --branch $Branch $RepoUrl $SourcePath
    } else {
        if (-not (Test-Path (Join-Path $SourcePath '.git'))) {
            throw "'$SourcePath' is not a git checkout, so -Pull can't update it. Remove it or pass a different -SourcePath."
        }
        # Only tracked files count: the build writes untracked ePO files into package\win.
        $dirty = Invoke-Git -C $SourcePath status --porcelain --untracked-files=no
        if ($dirty) { throw "Local changes in '$SourcePath'; commit or discard them before -Pull:`n$($dirty -join "`n")" }
        Write-Host "Updating $SourcePath to origin/$Branch"
        Invoke-Git -C $SourcePath fetch origin $Branch
        Invoke-Git -C $SourcePath checkout $Branch
        Invoke-Git -C $SourcePath merge --ff-only "origin/$Branch"
    }
}

if (-not (Test-Path $SourcePath)) { throw "Source folder '$SourcePath' not found. Pass -SourcePath, or -Pull to clone it." }
$SourcePath = (Resolve-Path $SourcePath).Path
$sourceCommit = if (Test-Path (Join-Path $SourcePath '.git')) {
    (& git -C $SourcePath log -1 --format='%h %ad %s' --date=short 2>$null) -join ''
}
if (-not (Test-Path (Join-Path $SourcePath 'conanfile.py'))) {
    throw "conanfile.py not found in '$SourcePath' - is this an XClientInstaller folder?"
}

$BuildDir = Join-Path $BuildRoot $BuildType
$LogDir   = Join-Path $BuildDir 'logs'
$OutDir   = Join-Path $BuildDir 'output'

if ($Clean -and (Test-Path $BuildDir)) {
    Write-Host "Cleaning $BuildDir"
    Remove-Item $BuildDir -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $BuildDir, $LogDir, $OutDir | Out-Null

$timestamp = $startTime.ToString('yyyyMMdd_HHmmss')
Start-Transcript -Path (Join-Path $LogDir "build_msi_$timestamp.log") | Out-Null

function Write-Step([string]$Message) {
    Write-Host ''
    Write-Host ('=' * 78) -ForegroundColor Cyan
    Write-Host "  $Message" -ForegroundColor Cyan
    Write-Host ('=' * 78) -ForegroundColor Cyan
}

# Runs a command line through cmd.exe (so stderr is merged without PowerShell
# turning it into error records), tees output to a log, and fails on non-zero exit.
function Invoke-Logged([string]$Name, [string]$CommandLine) {
    $log = Join-Path $LogDir "$Name.log"
    Write-Host "> $CommandLine"
    Write-Host "  (log: $log)"
    cmd /c "$CommandLine 2>&1" | Tee-Object -FilePath $log
    if ($LASTEXITCODE -ne 0) {
        throw "Step '$Name' failed with exit code $LASTEXITCODE. See $log"
    }
}

try {
    Write-Step 'Settings'
    Write-Host "Source     : $SourcePath"
    if ($sourceCommit) { Write-Host "Commit     : $sourceCommit" }
    Write-Host "Build dir  : $BuildDir"
    Write-Host "Build type : $BuildType"
    Write-Host "Channel    : $Channel"

    # Leftovers from an earlier in-source build can confuse CMake.
    if (Test-Path (Join-Path $SourcePath 'CMakeCache.txt')) {
        Write-Warning "Found CMakeCache.txt in the source folder (earlier in-source build). This script passes -S/-B so it is not reused, but consider cleaning the source tree."
    }

    # -----------------------------------------------------------------------
    # Tools
    # -----------------------------------------------------------------------
    Write-Step 'Checking tools'

    if (-not $ConanExe) {
        $ConanExe = if (Test-Path 'C:\venv3\Scripts\conan.exe') { 'C:\venv3\Scripts\conan.exe' }
                    else { (Get-Command conan -ErrorAction SilentlyContinue).Source }
    }
    if (-not $ConanExe -or -not (Test-Path $ConanExe)) { throw 'conan.exe not found. Pass -ConanExe.' }
    $conanVersion = & $ConanExe --version
    Write-Host "Conan      : $ConanExe ($conanVersion)"
    if ($conanVersion -notmatch 'version 1\.') { throw 'Conan 1.x is required (conanfile.py uses the 1.x API).' }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path $vswhere)) { throw 'vswhere.exe not found - is Visual Studio 2022 installed?' }
    $vsPath = & $vswhere -version '[17.0,18.0)' -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -latest -property installationPath
    if (-not $vsPath) { throw 'Visual Studio 2022 with C++ x64 tools not found.' }
    $vcvars = Join-Path $vsPath 'VC\Auxiliary\Build\vcvars64.bat'
    Write-Host "VS 2022    : $vsPath"

    # Import the x64 developer environment into this PowerShell session.
    cmd /c "`"$vcvars`" >nul 2>&1 && set" | ForEach-Object {
        if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($Matches[1])" -Value $Matches[2] }
    }
    if ($env:VSCMD_ARG_TGT_ARCH -ne 'x64') { throw 'Failed to load the VS x64 environment.' }

    $cmake = (Get-Command cmake -ErrorAction SilentlyContinue).Source
    if (-not $cmake) { throw 'cmake not found on PATH.' }
    Write-Host "CMake      : $cmake ($((& cmake --version)[0]))"

    Push-Location $BuildDir
    try {
        # -------------------------------------------------------------------
        # 1. conan install
        # -------------------------------------------------------------------
        if ($SkipConanInstall) {
            Write-Step '1/4 conan install (skipped)'
            if (-not (Test-Path 'conanbuildinfo.cmake')) { throw 'No previous conan install found; drop -SkipConanInstall.' }
        } else {
            Write-Step '1/4 conan install'
            Invoke-Logged 'conan_install' "`"$ConanExe`" install --update -pr Windows-x86_64-$BuildType `"$SourcePath`" $Channel --json conan_install.json"
        }

        # -------------------------------------------------------------------
        # 2. cmake configure
        #    Dev signing (test cert) - production signing aborts outside Orbit.
        # -------------------------------------------------------------------
        Write-Step '2/4 cmake configure'
        $optionDebug      = if ($BuildType -eq 'Debug') { 'ON' } else { 'OFF' }
        $optionProduction = if ($Channel -like '*/production') { 'ON' } else { 'OFF' }
        Invoke-Logged 'cmake_configure' ("cmake -G `"Visual Studio 17 2022`" -A x64 -T v143 " +
            "-DOPTION_PRODSIGNING=OFF -DOPTION_DEBUG=$optionDebug -DOPTION_PRODUCTION=$optionProduction " +
            "-DCONAN_EXPORTED=1 -Wno-dev --no-warn-unused-cli -S `"$SourcePath`" -B `"$BuildDir`"")

        # -------------------------------------------------------------------
        # 3. cmake build
        # -------------------------------------------------------------------
        Write-Step '3/4 cmake build'
        Invoke-Logged 'cmake_build' "cmake --build . --config $BuildType"

        # -------------------------------------------------------------------
        # 4. Verify and collect outputs
        # -------------------------------------------------------------------
        Write-Step '4/4 Verify and collect outputs'
        $msi = Get-ChildItem (Join-Path $BuildDir 'install') -Filter 'xclient_*.msi' -ErrorAction SilentlyContinue |
               Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if (-not $msi) { throw "No MSI found under $BuildDir\install" }

        $sig = Get-AuthenticodeSignature $msi.FullName
        Write-Host "Signature  : $($sig.Status) ($($sig.SignerCertificate.Subject))"
        if ($sig.Status -ne 'Valid') { Write-Warning 'MSI signature is not valid.' }

        Copy-Item $msi.FullName $OutDir -Force
        $sha = (Get-FileHash $msi.FullName -Algorithm SHA256).Hash
        "$sha  $($msi.Name)" | Set-Content (Join-Path $OutDir "$($msi.Name).sha256")

        # ePO package inputs are generated into the source tree by CMake.
        foreach ($f in 'PkgCatalog.xml', 'XClientDet.mcs', 'XClientInst.mcs') {
            $p = Join-Path $SourcePath "package\win\$f"
            if (Test-Path $p) { Copy-Item $p $OutDir -Force }
        }
    }
    finally {
        Pop-Location
    }

    $elapsed = (Get-Date) - $startTime
    Write-Step 'SUCCESS'
    Write-Host "MSI        : $(Join-Path $OutDir $msi.Name) ($([math]::Round($msi.Length / 1MB, 1)) MB)"
    Write-Host "SHA-256    : $sha"
    Write-Host "Outputs    : $OutDir"
    Write-Host "Logs       : $LogDir"
    Write-Host "Elapsed    : $($elapsed.ToString('hh\:mm\:ss'))"
}
catch {
    Write-Host ''
    Write-Host "BUILD FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Logs: $LogDir" -ForegroundColor Red
    Stop-Transcript | Out-Null
    exit 1
}

Stop-Transcript | Out-Null
exit 0
