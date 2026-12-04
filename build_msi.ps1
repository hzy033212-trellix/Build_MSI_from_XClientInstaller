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

.PARAMETER XClientBinaries
    Build a fake-MA MSI from the install\ folder of an XClient build linked against the fake MA SDK
    (e.g. C:\razor-ci\xclient_fake_ma\build\install). After conan install it replaces only the
    staged binaries that link the fake (mxAgent.dll); the rest stays production-signed. Builds in
    <BuildRoot>\<BuildType>-fakema and names the output xclient_fakema_<ver>_x64.msi.
    The XClient commit should match the XClientBinaries package the MSI is built with.

.PARAMETER BuildNumber
    Fourth version field (default 9999 from properties.xml). properties.xml is changed only
    for the configure + build steps and restored right after.

.EXAMPLE
    .\build_msi.ps1 -Pull -Clean
    Pulls the latest develop into .\src\XClientInstaller and does a full rebuild.
.EXAMPLE
    .\build_msi.ps1 -Pull -Clean -XClientBinaries C:\razor-ci\xclient_fake_ma\build\install -BuildNumber 127
    Fake-MA MSI versioned 50.4.0.127 (see FAKE_MA_MSI.md).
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

    [string]$XClientBinaries,

    [ValidateRange(-1, 65535)]
    [int]$BuildNumber = -1,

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

# On Orbit agents, default the 4th version field to the Orbit build number.
if ($BuildNumber -lt 0 -and $env:ORBIT_BUILD_NUMBER_ONLY -match '^\d+$') {
    $BuildNumber = [int]$env:ORBIT_BUILD_NUMBER_ONLY
}

# Runs git and fails on non-zero exit (git writes progress to stderr, so don't treat that as an error).
function Invoke-Git {
    $ErrorActionPreference = 'Continue'
    & git @args 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed with exit code $LASTEXITCODE" }
}

# Tracked files that CMake regenerates into the source tree (configure_file in
# win\xc-utility\CMakeLists.txt); restored after each build so they never count as local changes.
$GeneratedTracked = @('win/xc-utility/xc-utility.rc')
function Restore-GeneratedFiles([string]$Repo) {
    if (-not (Test-Path (Join-Path $Repo '.git'))) { return }
    foreach ($f in $GeneratedTracked) {
        if (Invoke-Git -C $Repo status --porcelain -- $f) { Invoke-Git -C $Repo checkout -- $f | Out-Null }
    }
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
        Restore-GeneratedFiles $SourcePath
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

if ($XClientBinaries) {
    $XClientBinaries = (Resolve-Path $XClientBinaries).Path
    $agentDll = Join-Path $XClientBinaries 'bin\mxAgent.dll'
    if (-not (Test-Path (Join-Path $XClientBinaries 'bin\xclient.exe')) -or -not (Test-Path $agentDll)) {
        throw "'$XClientBinaries' has no bin\xclient.exe / bin\mxAgent.dll - pass the install\ folder of an XClient build."
    }
    # mxAgent.dll links ma-sdk statically; the fake leaves its log file name in the binary.
    if (-not [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($agentDll)).Contains('ma_stub.log')) {
        throw "$agentDll is not linked against the fake MA SDK (no 'ma_stub.log' marker)."
    }
}

# A fake-MA payload must never leak into a normal build tree, so it gets its own folder.
$BuildDir = Join-Path $BuildRoot $(if ($XClientBinaries) { "$BuildType-fakema" } else { $BuildType })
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
    if ($XClientBinaries) { Write-Host "Fake MA    : $XClientBinaries" }
    if ($BuildNumber -ge 0) { Write-Host "Build no.  : $BuildNumber" }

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

        # Fake MA: replace only the staged binaries that link the fake MA SDK (in practice
        # mxAgent.dll). Everything else keeps the real, production-signed files: xclientppl.exe runs
        # as a PPL service, and Code Integrity refuses a test-signed one (event 3004, service 1067).
        # conanfile.py imports() copies install\ to x64\xclient\ and install\plugin\* to x64\plugin\*.
        if ($XClientBinaries) {
            $stage = Join-Path $BuildDir 'x64'
            $replaced = @()
            foreach ($f in Get-ChildItem $XClientBinaries -Recurse -File -Include *.dll, *.exe) {
                if (-not [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($f.FullName)).Contains('ma_stub.log')) { continue }
                $rel = $f.FullName.Substring($XClientBinaries.Length + 1)
                $targets = @(Join-Path $stage "xclient\$rel")
                if ($rel -like 'plugin\*') { $targets += Join-Path $stage $rel }
                foreach ($t in $targets | Where-Object { Test-Path $_ }) {
                    Copy-Item $f.FullName $t -Force
                    $replaced += $t.Substring($stage.Length + 1)
                }
            }
            if (-not ($replaced -like '*\mxAgent.dll')) { throw "No staged mxAgent.dll was replaced from $XClientBinaries" }
            Write-Host "Fake MA binaries staged: $($replaced -join ', ')"
        }

        # -------------------------------------------------------------------
        # 2. cmake configure
        #    Dev signing (test cert) - production signing aborts outside Orbit.
        # -------------------------------------------------------------------
        Write-Step '2/4 cmake configure'
        $optionDebug      = if ($BuildType -eq 'Debug') { 'ON' } else { 'OFF' }
        $optionProduction = if ($Channel -like '*/production') { 'ON' } else { 'OFF' }
        # The version comes from properties.xml (the env-var route needs ORBIT_JOB_TYPE, which also
        # turns off signing). CMake re-runs during the build and reads it again, so it stays
        # patched through configure + build and is restored afterwards.
        $propsFile = Join-Path $SourcePath 'properties.xml'
        $propsOriginal = [IO.File]::ReadAllBytes($propsFile)
        # If ORBIT_JOB_TYPE is defined (any value), XClientInstaller's CMake switches to Orbit's
        # two-pass flow: it skips the installer on the first pass, skips test signing and takes
        # the version from MAJOR/MINOR/REVISION/BUILD_NUMBER_VERSION. Hide these for the
        # configure + build so the normal one-pass local flow runs; restored in finally.
        $orbitVars = 'ORBIT_JOB_TYPE', 'MAJOR_VERSION', 'MINOR_VERSION', 'REVISION_VERSION', 'BUILD_NUMBER_VERSION'
        $savedEnv = @{}
        foreach ($v in $orbitVars) {
            $val = [Environment]::GetEnvironmentVariable($v, 'Process')
            if ($null -ne $val) {
                $savedEnv[$v] = $val
                [Environment]::SetEnvironmentVariable($v, $null, 'Process')
            }
        }
        if ($savedEnv.Count) { Write-Host "Cleared for this build: $($savedEnv.Keys -join ', ')" }
        try {
            if ($BuildNumber -ge 0) {
                $text = [IO.File]::ReadAllText($propsFile)
                if ($text -notmatch 'name="defaultBuildNumber" value="\d+"') { throw "defaultBuildNumber not found in $propsFile" }
                [IO.File]::WriteAllText($propsFile, ($text -replace '(name="defaultBuildNumber" value=")\d+(")', "`${1}$BuildNumber`${2}"))
            }
            Invoke-Logged 'cmake_configure' ("cmake -G `"Visual Studio 17 2022`" -A x64 -T v143 " +
                "-DOPTION_PRODSIGNING=OFF -DOPTION_DEBUG=$optionDebug -DOPTION_PRODUCTION=$optionProduction " +
                "-DCONAN_EXPORTED=1 -Wno-dev --no-warn-unused-cli -S `"$SourcePath`" -B `"$BuildDir`"")

            # Fail early with a clear reason instead of an RC2127 error or "No MSI found" later.
            $cfgLog = Get-Content (Join-Path $LogDir 'cmake_configure.log') -Raw
            if ($cfgLog -match 'Skipping installer for this build') {
                throw "CMake skipped the installer (Orbit two-pass mode). ORBIT_JOB_TYPE must not be set for this build."
            }
            # The log also has XClient's own 3-part "Installer version: '50.4.0'"; only flag empty parts.
            if ($cfgLog -match "Installer version: '(|\.[^']*|[^']*\.|[^']*\.\.[^']*)'") {
                throw "CMake produced an installer version with an empty field: '$($Matches[1])'."
            }

            # ---------------------------------------------------------------
            # 3. cmake build
            # ---------------------------------------------------------------
            Write-Step '3/4 cmake build'
            Invoke-Logged 'cmake_build' "cmake --build . --config $BuildType"
        }
        finally {
            [IO.File]::WriteAllBytes($propsFile, $propsOriginal)
            foreach ($v in $savedEnv.Keys) { [Environment]::SetEnvironmentVariable($v, $savedEnv[$v], 'Process') }
        }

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

        $outName = if ($XClientBinaries) { $msi.Name -replace '^xclient_', 'xclient_fakema_' } else { $msi.Name }
        Copy-Item $msi.FullName (Join-Path $OutDir $outName) -Force
        $sha = (Get-FileHash $msi.FullName -Algorithm SHA256).Hash
        "$sha  $outName" | Set-Content (Join-Path $OutDir "$outName.sha256")

        # ePO package inputs are generated into the source tree by CMake.
        foreach ($f in 'PkgCatalog.xml', 'XClientDet.mcs', 'XClientInst.mcs') {
            $p = Join-Path $SourcePath "package\win\$f"
            if (Test-Path $p) { Copy-Item $p $OutDir -Force }
        }
        # Which Conan packages (XClientBinaries, Audits, ...) went into the payload, for traceability.
        if (Test-Path 'conan_install.json') { Copy-Item 'conan_install.json' $OutDir -Force }
    }
    finally {
        Pop-Location
        Restore-GeneratedFiles $SourcePath
    }

    $elapsed = (Get-Date) - $startTime
    Write-Step 'SUCCESS'
    Write-Host "MSI        : $(Join-Path $OutDir $outName) ($([math]::Round($msi.Length / 1MB, 1)) MB)"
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
