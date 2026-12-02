<#
.SYNOPSIS
    Makes a fake-MA MSI from an Orbit XClient MSI by swapping in a fake-MA mxAgent.dll.

.DESCRIPTION
    Copies -Msi to -Out, replaces the mxAgent.dll in its embedded cabinet with -MxAgent (WiX DTF
    InstallPackage.UpdateFiles, which also updates the File table's size and version), gives it a new
    PackageCode (a different package from Orbit's, same ProductCode and version) and signs it with the
    Trellix test certificate, like any local build. Every other file stays Orbit's, byte for byte.

    Uses the WiX and UnifiedSigning packages from the Conan cache (present after any build_msi.ps1 run) and
    signtool.exe from the Windows 10/11 SDK.

.EXAMPLE
    .\fakema\patch_msi.ps1 -Msi reference\xclient_50.4.0.134_x64.msi -MxAgent C:\razor-ci\xclient_fake_ma\build\install\bin\mxAgent.dll -Out build\RelWithDebInfo-fakema\output\xclient_fakema_50.4.0.134_x64.msi
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Msi,
    [Parameter(Mandatory)][string]$MxAgent,
    [Parameter(Mandatory)][string]$Out,
    [string]$ConanHome = (Join-Path $env:USERPROFILE '.conan'),
    # Test signatures put on an unsigned mxAgent.dll. Both: Test Enterprise, then Test PPL appended (as
    # signcode_dev.cmake; passes on Windows 10/11). Enterprise: Test Enterprise only - on Windows Server 2016
    # the appended PPL signature is the one Windows reports, and XClient's binary trust check fails there.
    [ValidateSet('Both', 'Enterprise')][string]$MxAgentSignatures = 'Both'
)

$ErrorActionPreference = 'Stop'

function Find-ConanFile([string]$Package, [string]$File) {
    $hit = Get-ChildItem (Join-Path $ConanHome "data\$Package") -Recurse -Filter $File -ErrorAction SilentlyContinue |
           Where-Object FullName -like '*\package\*' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $hit) { throw "$File not found in the Conan cache ($ConanHome\data\$Package). Run build_msi.ps1 once first." }
    $hit.FullName
}

$Msi = (Resolve-Path $Msi).Path
$MxAgent = (Resolve-Path $MxAgent).Path
$Out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Out)
if (-not [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($MxAgent)).Contains('ma_stub.log')) {
    throw "$MxAgent is not a fake-MA build (no ma_stub.log marker)"
}

$dtf = Split-Path (Find-ConanFile 'WiX' 'Microsoft.Deployment.WindowsInstaller.Package.dll')
foreach ($a in 'WindowsInstaller', 'WindowsInstaller.Package', 'Compression', 'Compression.Cab') {
    Add-Type -Path (Join-Path $dtf "Microsoft.Deployment.$a.dll")
}
$pfx = Find-ConanFile 'UnifiedSigning' 'TrellixTestEnterprise.pfx'
$pplPfx = Find-ConanFile 'UnifiedSigning' 'TrellixTestPPL.pfx'
$testCert = New-Object Security.Cryptography.X509Certificates.X509Certificate2 $pfx
$signtool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\signtool.exe" -ErrorAction SilentlyContinue |
            Sort-Object FullName | Select-Object -Last 1 -ExpandProperty FullName
if (-not $signtool) { throw 'signtool.exe not found (Windows 10/11 SDK)' }

New-Item -ItemType Directory -Force -Path (Split-Path $Out) | Out-Null
Copy-Item $Msi $Out -Force
$work = "$Out.work"
if (Test-Path $work) { Remove-Item $work -Recurse -Force }

$pkg = New-Object Microsoft.Deployment.WindowsInstaller.Package.InstallPackage $Out, ([Microsoft.Deployment.WindowsInstaller.DatabaseOpenMode]::Transact)
try {
    $file = $pkg.Files['mxAgent.dll']
    if (-not $file) { throw "No File-table entry 'mxAgent.dll' in $Msi" }
    # UpdateFiles takes the new file from <WorkingDirectory>\<SourcePath> and rebuilds the cabinet holding it.
    $pkg.WorkingDirectory = $work
    $pkg.CompressionLevel = [Microsoft.Deployment.Compression.CompressionLevel]::Max
    $src = Join-Path $work $file.SourcePath
    New-Item -ItemType Directory -Force -Path (Split-Path $src) | Out-Null
    Copy-Item $MxAgent $src
    # Without MA, XClient checks the trust of its binaries before it starts the real-time driver event source
    # ("Error initializing MPT events"; then only DNS events are collected and no file/process IOC matches).
    # A local build signs mxAgent.dll as signcode_dev.cmake does; the Orbit agent's build leaves it unsigned.
    if ((Get-AuthenticodeSignature $src).Status -eq 'NotSigned') {
        $certs = if ($MxAgentSignatures -eq 'Both') { @($pfx, $pplPfx) } else { @($pfx) }   # primary Test Enterprise first
        foreach ($cert in $certs) {
            & $signtool sign /as /fd sha256 /ph /f $cert $src | Out-Host
            if ($LASTEXITCODE -ne 0) { throw "signtool failed on mxAgent.dll with $cert ($LASTEXITCODE)" }
        }
        Write-Host $(if ($MxAgentSignatures -eq 'Both') { 'Signed mxAgent.dll with the Trellix Test Enterprise and Test PPL certificates' }
                     else { 'Signed mxAgent.dll with the Trellix Test Enterprise certificate only' })
    }
    # Get-AuthenticodeSignature reports the primary signature on some Windows versions and the last appended
    # one on others (Windows Server 2016: Test PPL), so accept either test certificate.
    $testThumbprints = @($pfx, $pplPfx | ForEach-Object { (New-Object Security.Cryptography.X509Certificates.X509Certificate2 $_).Thumbprint })
    $agentSigner = (Get-AuthenticodeSignature $src).SignerCertificate
    if (-not $agentSigner -or $agentSigner.Thumbprint -notin $testThumbprints) {
        throw "mxAgent.dll is not signed with the test certificates (signer: $($agentSigner.Subject))"
    }
    Write-Host "Replacing $($file.TargetPath) in $(Split-Path $Out -Leaf) (rebuilds the cabinet, ~1 min)"
    $pkg.UpdateFiles([string[]]@('mxAgent.dll'))
    $pkg.SummaryInfo.RevisionNumber = [guid]::NewGuid().ToString('B').ToUpper()   # PackageCode
    $pkg.Commit()
}
finally {
    $pkg.Close()
    if (Test-Path $work) { Remove-Item $work -Recurse -Force }
}

# Same options as UnifiedSigning's signcode_dev.cmake uses for an MSI.
& $signtool sign /fd sha1 /ph /f $pfx $Out | Out-Host
if ($LASTEXITCODE -ne 0) { throw "signtool failed ($LASTEXITCODE)" }
$sig = Get-AuthenticodeSignature $Out
if (-not $sig.SignerCertificate -or $sig.SignerCertificate.Thumbprint -ne $testCert.Thumbprint) {
    throw "$Out is not signed with the test certificate $($testCert.Subject) (status $($sig.Status))"
}
# UnknownError: signed with the test certificate, but this host doesn't trust the Trellix test root
# (build agents don't; test hosts install it). Any other status is a broken signature.
if ($sig.Status -notin 'Valid', 'UnknownError') { throw "Signature of $Out is $($sig.Status): $($sig.StatusMessage)" }
if ($sig.Status -ne 'Valid') { Write-Host "Signature: test certificate, root not trusted on this host ($($sig.StatusMessage))" }
$sha = (Get-FileHash $Out).Hash
"$sha  $(Split-Path $Out -Leaf)" | Set-Content "$Out.sha256"
Write-Host "Fake-MA MSI: $Out ($([math]::Round((Get-Item $Out).Length / 1MB, 1)) MB, $($sig.SignerCertificate.Subject))"
