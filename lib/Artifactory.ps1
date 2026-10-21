# Orbit installer builds on Artifactory, dot-sourced by compare_msi.ps1 and build_fakema_latest.ps1.
# Layout (the one win_razor's tests\util\artifactory.py reads):
#   XClientInstaller-local/WIN_<a.b.c>/b<build>.<n>/xclient_<a.b.c>.<build>_x64.msi   (<n> is a rebuild counter)
# Needs ARTIFACTORY_USER / ARTIFACTORY_TOKEN.

$script:ArtifactoryUrl = 'https://artifactory.trellix.com/artifactory/'

function Get-ArtifactoryHeaders {
    if (-not $env:ARTIFACTORY_USER -or -not $env:ARTIFACTORY_TOKEN) {
        throw 'Set ARTIFACTORY_USER and ARTIFACTORY_TOKEN (Artifactory user name and identity token).'
    }
    $pair = [Text.Encoding]::UTF8.GetBytes("$($env:ARTIFACTORY_USER):$($env:ARTIFACTORY_TOKEN)")
    @{ Authorization = 'Basic ' + [Convert]::ToBase64String($pair) }
}

# Names of the files and folders in an Artifactory folder.
function Get-ArtifactoryChildren([string]$Folder, $Headers) {
    $info = Invoke-RestMethod -Uri ($ArtifactoryUrl + 'api/storage/' + $Folder) -Headers $Headers -UseBasicParsing
    @($info.children | ForEach-Object { $_.uri.TrimStart('/') })
}

# The Orbit msi for a release: the highest b<build>.<n> folder (only <build> = $Build if given) that contains
# its msi. Builds that failed or are still running have none and are skipped.
# Returns @{ Version; Path } with Path the Artifactory path of the msi.
function Find-OrbitMsi([string]$Release, [int]$Build, $Headers) {
    $base = "XClientInstaller-local/WIN_$Release"
    $folders = foreach ($name in (Get-ArtifactoryChildren $base $Headers)) {
        if ($name -match '^b(\d+)\.(\d+)$' -and (-not $Build -or [int]$Matches[1] -eq $Build)) {
            [pscustomobject]@{ Name = $name; Build = [int]$Matches[1]; N = [int]$Matches[2] }
        }
    }
    foreach ($f in ($folders | Sort-Object Build, N -Descending)) {
        $msi = "xclient_$Release.$($f.Build)_x64.msi"
        if ((Get-ArtifactoryChildren "$base/$($f.Name)" $Headers) -contains $msi) {
            return [pscustomobject]@{ Version = "$Release.$($f.Build)"; Path = "$base/$($f.Name)/$msi" }
        }
        Write-Host "  skipping $base/$($f.Name): no $msi"
    }
    throw "No xclient_$Release.$(if ($Build) { $Build } else { '*' })_x64.msi in $ArtifactoryUrl$base"
}

# Downloads an artifact to $Dest (kept if it already matches Artifactory's SHA-256).
function Get-Artifact([string]$Path, [string]$Dest, $Headers) {
    $sha = (Invoke-RestMethod -Uri ($ArtifactoryUrl + 'api/storage/' + $Path) -Headers $Headers -UseBasicParsing).checksums.sha256
    if ((Test-Path $Dest) -and (Get-FileHash $Dest).Hash -eq $sha) { Write-Host "  cached: $Dest"; return }
    Write-Host "  downloading $ArtifactoryUrl$Path"
    $ProgressPreference = 'SilentlyContinue'   # the progress bar slows Invoke-WebRequest down a lot
    Invoke-WebRequest -Uri ($ArtifactoryUrl + $Path) -Headers $Headers -OutFile "$Dest.part" -UseBasicParsing
    if ((Get-FileHash "$Dest.part").Hash -ne $sha) { Remove-Item "$Dest.part"; throw "SHA-256 mismatch downloading $Path" }
    Move-Item "$Dest.part" $Dest -Force
}
