<#
.SYNOPSIS
    Puts the fake-MA XClient build's tools on PATH, downloading the ones the host lacks into <ToolsDir>.

.DESCRIPTION
    Dot-source it, then call Use-FakeMaBuildTools -ToolsDir <dir>. For the current process only (PATH,
    nothing installed system-wide). Pins and downloads are the ones xclient_win_razor's tools\toolchain.ps1
    and setup.ps1 use (XClient's vdev_setup.md):

      CMake 3.25.3            GitHub release zip                    (XClient's cmake_minimum_required)
      Strawberry Perl 5.32.1  FireEye Artifactory msi, unpacked     (find_package(Perl); not Git's perl)
      Node.js 0.12.18         FireEye Artifactory msi + nodejs.zip  (mxCore links node.lib; npm 2.15.11)

    A tool already on PATH at the right version is used as is. Visual Studio 2022 (MSVC 14.35), the Windows
    SDK 10.0.22621 and the WDK (stampinf.exe) are only reported (installing them needs admin and a reboot);
    fakema\build\Build-FakeMaXClient.ps1 stage 0 checks everything again and lists what is missing.
#>

$script:FireEyeWinTools = 'https://artifactory.eng.fireeye.com/Agent-Tools/WinTools'

function Get-FakeMaDownload([string]$Url, [string]$Dest, [string]$Sha256) {
    if ((Test-Path $Dest) -and (-not $Sha256 -or (Get-FileHash $Dest -Algorithm SHA256).Hash -eq $Sha256)) { return $Dest }
    New-Item -ItemType Directory -Force -Path (Split-Path $Dest) | Out-Null
    Write-Host "  downloading $Url"
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    try { Invoke-WebRequest -Uri $Url -OutFile "$Dest.part" -UseBasicParsing }
    catch {
        # Windows PowerShell ignores HTTPS_PROXY: retry through it (github.com needs it on Orbit agents).
        $proxy = if ($env:HTTPS_PROXY) { $env:HTTPS_PROXY } else { $env:https_proxy }
        if (-not $proxy) { throw }
        Write-Host "  direct download failed ($($_.Exception.Message)); retrying through $proxy"
        Invoke-WebRequest -Uri $Url -OutFile "$Dest.part" -UseBasicParsing -Proxy $proxy
    }
    if ($Sha256) {
        $actual = (Get-FileHash "$Dest.part" -Algorithm SHA256).Hash
        if ($actual -ne $Sha256) { Remove-Item "$Dest.part" -Force; throw "$Url SHA-256 mismatch: got $actual, expected $Sha256" }
    }
    Move-Item "$Dest.part" $Dest -Force
    $Dest
}

function Expand-FakeMaMsi([string]$Msi, [string]$Dest) {
    if (Test-Path $Dest) { Remove-Item $Dest -Recurse -Force }
    $p = Start-Process msiexec.exe -ArgumentList '/a', "`"$Msi`"", '/qn', "TARGETDIR=`"$Dest`"", '/l*', "`"$Dest.log`"" -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "msiexec /a $Msi failed ($($p.ExitCode)); see $Dest.log" }
}

# First tool on PATH (not a WindowsApps stub or Git's MSYS copy) whose version output matches $Pattern.
function Test-ToolOnPath([string]$Exe, [string[]]$VersionArgs, [string]$Pattern) {
    $cmd = Get-Command $Exe -CommandType Application -ErrorAction SilentlyContinue |
           Where-Object { $_.Source -notmatch '\\WindowsApps\\|\\Git\\usr\\bin\\' } | Select-Object -First 1
    if (-not $cmd) { return $null }
    $out = (& $cmd.Source @VersionArgs 2>&1 | Out-String)
    if ($out -match $Pattern) { return $cmd.Source }
    $null
}

function Use-FakeMaBuildTools([Parameter(Mandatory)][string]$ToolsDir) {
    $downloads = Join-Path $ToolsDir 'downloads'
    $front = @()

    # Git's MSYS folder shadows native tools and its perl breaks the build.
    $env:Path = ($env:Path -split ';' | Where-Object { $_ -and $_ -notmatch '\\Git\\usr\\bin\\?$' }) -join ';'

    Write-Host '--- CMake 3.25.3'
    $dir = Join-Path $ToolsDir 'cmake'
    if (-not (Test-Path "$dir\bin\cmake.exe") -and -not ($found = Test-ToolOnPath cmake @('--version') 'version 3\.25\.3')) {
        $zip = Get-FakeMaDownload 'https://github.com/Kitware/CMake/releases/download/v3.25.3/cmake-3.25.3-windows-x86_64.zip' `
                                  (Join-Path $downloads 'cmake-3.25.3-windows-x86_64.zip')
        $tmp = "$dir.tmp"
        if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
        Expand-Archive $zip $tmp
        Move-Item (Get-ChildItem $tmp -Directory | Select-Object -First 1).FullName $dir
        Remove-Item $tmp -Recurse -Force
    }
    if (Test-Path "$dir\bin\cmake.exe") { $front += "$dir\bin"; Write-Host "  using $dir\bin\cmake.exe" }
    else { Write-Host "  using $found" }

    Write-Host '--- Strawberry Perl 5.32.1.1'
    $dir = Join-Path $ToolsDir 'perl'
    if (-not (Test-Path "$dir\perl\bin\perl.exe")) {
        $msi = Get-FakeMaDownload "$FireEyeWinTools/strawberry-perl-5.32.1.1-64bit.msi" (Join-Path $downloads 'strawberry-perl-5.32.1.1-64bit.msi') `
                                  '241a881670164feb0b91bb69d39fbbf84c981bec0d9f8c19959f8f48fd177768'
        $tmp = Join-Path $downloads 'perl-msi'
        Expand-FakeMaMsi $msi $tmp
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Get-ChildItem (Join-Path $tmp 'Strawberry') -Force | Move-Item -Destination $dir -Force
        Remove-Item $tmp -Recurse -Force
        # msiexec /a leaves the build-time C:\strawberry\ in the files relocation.txt lists (setup.ps1 does the same).
        $lines = @(Get-Content (Join-Path $dir 'relocation.txt'))
        $old = $lines[0].Trim(); $new = $dir.TrimEnd('\') + '\'
        $pairs = @(@($old, $new), @($old.Replace('\', '\\'), $new.Replace('\', '\\')), @($old.Replace('\', '/'), $new.Replace('\', '/')))
        $latin1 = [Text.Encoding]::GetEncoding(28591)
        foreach ($line in $lines | Select-Object -Skip 1) {
            if ($line -notmatch '^(.+):\w+$') { continue }
            $file = Join-Path $dir $Matches[1]
            if (-not (Test-Path $file)) { continue }
            $text = $fixed = $latin1.GetString([IO.File]::ReadAllBytes($file))
            foreach ($p in $pairs) { $fixed = [regex]::Replace($fixed, [regex]::Escape($p[0]), $p[1].Replace('$', '$$'), 'IgnoreCase') }
            if ($fixed -ne $text) { [IO.File]::WriteAllBytes($file, $latin1.GetBytes($fixed)) }
        }
    }
    $front += "$dir\perl\bin", "$dir\perl\site\bin", "$dir\c\bin"
    Write-Host "  using $dir\perl\bin\perl.exe"

    Write-Host '--- Node.js 0.12.18 (+ node.lib, npm 2.15.11)'
    $dir = Join-Path $ToolsDir 'node012'
    if (-not (Test-Path "$dir\lib\x64\node.lib")) {
        if (Test-Path $dir) { Remove-Item $dir -Recurse -Force }
        New-Item -ItemType Directory -Force -Path "$dir\node_modules", "$dir\lib\x64" | Out-Null
        $msi = Get-FakeMaDownload "$FireEyeWinTools/node-v0.12.18-x64.msi" (Join-Path $downloads 'node-v0.12.18-x64.msi') `
                                  '674e9f58b6d26c052076b6a75fd12bc25aa19aa79d86e79a092ab77caaf1cbae'
        $tmp = Join-Path $downloads 'node012-msi'
        Expand-FakeMaMsi $msi $tmp
        Copy-Item (Join-Path $tmp 'nodejs\node.exe') $dir
        Move-Item (Join-Path $tmp 'nodejs\node_modules\npm') (Join-Path $dir 'node_modules\npm')
        Remove-Item $tmp -Recurse -Force
        Copy-Item (Join-Path $dir 'node_modules\npm\bin\npm.cmd') (Join-Path $dir 'npm.cmd')
        $zip = Get-FakeMaDownload "$FireEyeWinTools/nodejs.zip" (Join-Path $downloads 'nodejs.zip') `
                                  '755ad156b9f2acea612e7a87c04cacbd4a1271813f21e5f044f17438f2964643'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            $entry = $archive.GetEntry('nodejs/lib/x64/node.lib')
            if (-not $entry) { throw "no nodejs/lib/x64/node.lib in $zip" }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, "$dir\lib\x64\node.lib", $true)
        } finally { $archive.Dispose() }
    }
    $front += $dir
    Write-Host "  using $dir\node.exe"

    $env:Path = (($front | Where-Object { Test-Path $_ }) + ($env:Path -split ';' | Where-Object { $_ -and $front -notcontains $_ })) -join ';'

    Write-Host '--- Host tools (reported only)'
    foreach ($t in 'git', 'python', 'conan') {
        $c = Get-Command $t -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        Write-Host ("  {0,-7}: {1}" -f $t, $(if ($c) { "$($c.Source)  ($((& $c.Source --version 2>&1 | Select-Object -First 1)))" } else { 'NOT FOUND' }))
    }
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $vs = if (Test-Path $vswhere) { & $vswhere -latest -products * -version '[17.0,18.0)' -property installationPath } else { $null }
    Write-Host "  VS 2022: $(if ($vs) { $vs } else { 'NOT FOUND' })"
    if ($vs) {
        $msvc = @(Get-ChildItem "$vs\VC\Tools\MSVC" -Directory -ErrorAction SilentlyContinue | ForEach-Object Name)
        Write-Host "  MSVC   : $($msvc -join ', ')  (14.35.* needed)"
    }
    $kits = "${env:ProgramFiles(x86)}\Windows Kits\10"
    Write-Host "  SDK    : $(@(Get-ChildItem "$kits\Include" -Directory -ErrorAction SilentlyContinue | ForEach-Object Name) -join ', ')  (10.0.22621.0 needed)"
    Write-Host "  WDK    : stampinf.exe $(if (Test-Path "$kits\bin\10.0.22621.0\x64\stampinf.exe") { 'present' } else { 'NOT FOUND' }) in $kits\bin\10.0.22621.0\x64"
}
