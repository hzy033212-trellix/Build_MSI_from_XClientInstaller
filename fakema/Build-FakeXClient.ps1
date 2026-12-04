<#
.SYNOPSIS
    Builds XClient against the fake MA SDK at one XClient commit; prints XCLIENT_INSTALL=<install folder>.

.DESCRIPTION
    <WorkDir>\XClient\       https://github.trellix.com/unified-agent/XClient at -Commit (shallow fetch)
    <WorkDir>\ma-sdk-fake\   -MaSdkFakeRepo at -MaSdkFakeRef
    <WorkDir>\tools\         build tools the host lacks (Install-BuildTools.ps1)
    <WorkDir>\conan\         the Conan home of this build: the fake replaces ma-sdk in the Conan cache,
                             so it gets its own cache instead of the host's (other builds on the host
                             keep the real ma-sdk). Config, remotes and remote logins (.conan.db) are
                             copied from the current home (without logins: ARTIFACTORY_USER / _TOKEN).
    <WorkDir>\build\         the build (fakema\build\build.cmd, xclient_win_razor's tools\fakema\build);
                             <WorkDir>\build\install\bin holds xclient.exe and the fake-MA mxAgent.dll

    GitHub access: GH_USER / GH_TOKEN, if set, are sent as an Authorization header (never written to
    .git\config); otherwise git's own credentials are used. Keep WorkDir short (MAX_PATH), e.g. E:\fm.

.EXAMPLE
    .\fakema\Build-FakeXClient.ps1 -Commit d6328317441baa631960cc24d90aa35cc38d430c -WorkDir E:\fm
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$Commit,
    [Parameter(Mandatory)][string]$WorkDir,
    [string]$XClientRepo   = 'https://github.trellix.com/unified-agent/XClient.git',
    [string]$MaSdkFakeRepo = 'https://github.trellix.com/zhengyu-huang/ma-sdk-fake.git',
    [string]$MaSdkFakeRef  = 'main',
    # Build number stamped into the binaries (XClient's mxAgent\configure_version.cmake reads
    # ORBIT_BUILD_NUMBER_ONLY): the XCBins build's, so the fake mxAgent.dll gets the file version of the one it replaces.
    [ValidateRange(0, 65535)][int]$BuildNumber = 0
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $here 'Install-BuildTools.ps1')
function Write-Step([string]$Message) { Write-Host ''; Write-Host "=== $Message" -ForegroundColor Cyan }

New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$WorkDir = (Resolve-Path $WorkDir).Path

$gitAuth = @()
if ($env:GH_USER -and $env:GH_TOKEN) {
    $basic = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($env:GH_USER):$($env:GH_TOKEN)"))
    $gitAuth = @('-c', 'credential.helper=', '-c', "http.extraHeader=Authorization: Basic $basic")
}
function Invoke-Git {
    & git @args
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed ($LASTEXITCODE)" }
}

# Clean shallow checkout of $Ref (branch or commit) in $Dest; returns the commit.
function Sync-Repo([string]$Url, [string]$Ref, [string]$Dest) {
    if (-not (Test-Path (Join-Path $Dest '.git'))) {
        if (Test-Path $Dest) { Remove-Item $Dest -Recurse -Force }
        Invoke-Git init -q $Dest
        Invoke-Git -C $Dest remote add origin $Url
    }
    Invoke-Git -C $Dest config core.longpaths true
    $fetch = @($gitAuth) + @('-C', $Dest, 'fetch', '-q', '--depth', '1', 'origin', $Ref)
    Invoke-Git @fetch
    Invoke-Git -C $Dest reset -q --hard FETCH_HEAD
    Invoke-Git -C $Dest clean -q -ffdx
    (& git -C $Dest rev-parse HEAD).Trim()
}

Write-Step 'Sources'
$xclient = Join-Path $WorkDir 'XClient'
$fake = Join-Path $WorkDir 'ma-sdk-fake'
$xcCommit = Sync-Repo $XClientRepo $Commit $xclient
Write-Host "XClient     : $XClientRepo @ $xcCommit"
$fakeCommit = Sync-Repo $MaSdkFakeRepo $MaSdkFakeRef $fake
Write-Host "ma-sdk-fake : $MaSdkFakeRepo $MaSdkFakeRef @ $fakeCommit"
if ($xcCommit -ne $Commit) { throw "Checked out $xcCommit, not $Commit" }

# XClient's CMakeLists.txt runs `cmd /c tools\set-repo-options.sh`, which asks Windows which program opens
# .sh files (hangs a service account). Run it with Git Bash instead (as xclient_win_razor does).
$git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
$bash = @('..\bin\bash.exe', '..\..\bin\bash.exe', '..\..\usr\bin\bash.exe') |
        ForEach-Object { Join-Path (Split-Path $git) $_ } | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $bash) { throw "Git Bash not found next to $git" }
$bash = (Resolve-Path $bash).Path.Replace('\', '/')
$cmakeLists = Join-Path $xclient 'CMakeLists.txt'
$text = [IO.File]::ReadAllText($cmakeLists)
$needle = 'COMMAND cmd /c tools\\set-repo-options.sh'
if ($text.Contains($needle)) {
    [IO.File]::WriteAllText($cmakeLists, $text.Replace($needle, "COMMAND `"$bash`" tools/set-repo-options.sh"))
    Write-Host "Patched CMakeLists.txt: set-repo-options.sh runs with $bash"
} else {
    Write-Host "CMakeLists.txt has no '$needle'; not patched"
}

Write-Step 'Build tools'
Use-FakeMaBuildTools -ToolsDir (Join-Path $WorkDir 'tools')

Write-Step 'Conan home for this build'
$conanHome = (& conan config home | Select-Object -Last 1).Trim()
$isolated = Join-Path $WorkDir 'conan'
$newHome = Join-Path $isolated '.conan'
New-Item -ItemType Directory -Force -Path (Join-Path $newHome 'profiles') | Out-Null
foreach ($f in 'conan.conf', 'remotes.json', 'settings.yml', '.conan.db') {   # .conan.db: the remote logins
    if (Test-Path (Join-Path $conanHome $f)) { Copy-Item (Join-Path $conanHome $f) $newHome -Force }
}
Copy-Item (Join-Path $conanHome 'profiles\*') (Join-Path $newHome 'profiles') -Force
$env:CONAN_USER_HOME = $isolated
$env:CONAN_NON_INTERACTIVE = '1'
& conan config set storage.path=./data   # a copied absolute path would share the host's cache
if ($LASTEXITCODE -ne 0) { throw 'conan config set storage.path failed' }
Write-Host "Copied config from $conanHome to $newHome"
if (-not (Test-Path (Join-Path $conanHome '.conan.db')) -and $env:ARTIFACTORY_USER -and $env:ARTIFACTORY_TOKEN) {
    $remotes = @(& conan remote list | ForEach-Object { if ($_ -match '^([^:\s]+):\s+http') { $Matches[1] } })
    foreach ($r in $remotes) {
        & conan user -r $r -p $env:ARTIFACTORY_TOKEN $env:ARTIFACTORY_USER *> $null
        Write-Host "  conan remote $r : $(if ($LASTEXITCODE -eq 0) { 'logged in' } else { "login failed ($LASTEXITCODE)" })"
    }
}

Write-Step 'Fake-MA XClient build'
$buildDir = Join-Path $WorkDir 'build'
$savedBuildNumber = $env:ORBIT_BUILD_NUMBER_ONLY   # on Orbit: this job's own number
$env:ORBIT_BUILD_NUMBER_ONLY = "$BuildNumber"
Write-Host "Version stamp: build number $BuildNumber (ORBIT_BUILD_NUMBER_ONLY)"
try {
    & cmd /c (Join-Path $here 'build\build.cmd') -XClientSource $xclient -FakeSdkSource $fake -BuildDir $buildDir
} finally {
    $env:ORBIT_BUILD_NUMBER_ONLY = $savedBuildNumber
}
if ($LASTEXITCODE -ne 0) { throw "fakema\build\build.cmd failed ($LASTEXITCODE); logs in $(Join-Path $here 'build\logs')" }

$install = Join-Path $buildDir 'install'
$agent = Join-Path $install 'bin\mxAgent.dll'
if (-not (Test-Path $agent) -or -not [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($agent)).Contains('ma_stub.log')) {
    throw "$agent is missing or not linked against the fake MA SDK"
}
# The numeric FILEVERSION (what Windows Installer compares); the FileVersion string is only "50.4.0".
$vi = (Get-Item $agent).VersionInfo
$fileVersion = '{0}.{1}.{2}.{3}' -f $vi.FileMajorPart, $vi.FileMinorPart, $vi.FileBuildPart, $vi.FilePrivatePart
Write-Host "mxAgent.dll file version: $fileVersion"
if ($BuildNumber -and $fileVersion -notmatch "\.$BuildNumber$") { throw "mxAgent.dll file version $fileVersion does not end in .$BuildNumber" }
@{ xclient_commit =$xcCommit; ma_sdk_fake_repo = $MaSdkFakeRepo; ma_sdk_fake_commit = $fakeCommit } |
    ConvertTo-Json | Set-Content (Join-Path $install 'fakema_source.json')
"XCLIENT_INSTALL=$install"
