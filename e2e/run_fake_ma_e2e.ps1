<#
.SYNOPSIS
    End-to-end test of the fake-MA XClient msi on a host with no Trellix Agent (option B).

.DESCRIPTION
    1. Pre-flight (nothing is changed if it fails): admin, no MA, no XClient, no win_razor
       install\bin (that would make win_razor swap binaries), Artifactory credentials.
    2. Add the fake Agent registry key (fake_ma_key.ps1 -Enable) and seed the stub policy
       (self-protection off) into %ProgramData%TrellixXClient.
    3. msiexec /i the fake-MA msi; check XClient runs and MA is still absent.
    4. Run win_razor's tests with fake_ma_plugin.py (no MA, no binary swap):
         tests/test_ioc_alerts/setup_hxsim.py          provision with HXSim (fresh PKI, stub policy,
                                                        enrollment, intel key, IOC feed, alerting live)
         tests/test_audits/test_sysinfo.py::test_os_version
    5. Always, pass or fail: stop HXSim, uninstall XClient (while the key still exists - the msi's
       precheck also runs on uninstall), delete the stub policy, remove the fake key, and verify
       the host is back to "no MA key, no XClient" so normal side-loading tests work again.

    Logs go to e2e\logs\<timestamp>\. Exit code: 0 passed, 1 failed, 2 pre-flight refused.

.PARAMETER Msi
    Fake-MA msi. Default: newest build\RelWithDebInfo-fakema\output\xclient_fakema_*.msi.

.PARAMETER WinRazor
    win_razor checkout. Default: win_razor next to this repo.

.PARAMETER Tests
    win_razor test node ids to run after HXSim provisioning.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File e2e\run_fake_ma_e2e.ps1
#>
[CmdletBinding()]
param(
    [string]$Msi,
    [string]$WinRazor,
    [string[]]$Tests = @('tests/test_audits/test_sysinfo.py::test_os_version')
)

$ErrorActionPreference = 'Stop'
$e2eDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoDir = Split-Path -Parent $e2eDir
$keyTool = Join-Path $e2eDir 'fake_ma_key.ps1'
$logDir  = Join-Path $e2eDir ("logs\" + (Get-Date).ToString('yyyyMMdd_HHmmss'))
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
Start-Transcript -Path (Join-Path $logDir 'run.log') | Out-Null

function Write-Step([string]$Message) { Write-Host ''; Write-Host "=== $Message" -ForegroundColor Cyan }
function Fail-Preflight([string]$Message) {
    Write-Host "PRE-FLIGHT REFUSED: $Message" -ForegroundColor Red
    Stop-Transcript | Out-Null
    exit 2
}

$installer = New-Object -ComObject WindowsInstaller.Installer
function Get-MsiProperty([string]$Path, [string]$Name) {
    $db = $installer.GetType().InvokeMember('OpenDatabase', 'InvokeMethod', $null, $installer, @($Path, 0))
    $view = $db.GetType().InvokeMember('OpenView', 'InvokeMethod', $null, $db, @("SELECT ``Value`` FROM ``Property`` WHERE ``Property``='$Name'"))
    $view.GetType().InvokeMember('Execute', 'InvokeMethod', $null, $view, $null) | Out-Null
    $rec = $view.GetType().InvokeMember('Fetch', 'InvokeMethod', $null, $view, $null)
    $value = $rec.GetType().InvokeMember('StringData', 'GetProperty', $null, $rec, @(1))
    $view.GetType().InvokeMember('Close', 'InvokeMethod', $null, $view, $null) | Out-Null
    $value
}
# Product codes of installed products sharing the msi's UpgradeCode (any XClient build).
function Get-InstalledXClient([string]$UpgradeCode) {
    @($installer.GetType().InvokeMember('RelatedProducts', 'GetProperty', $null, $installer, @($UpgradeCode)))
}
function Get-XClientModes {
    @(Get-CimInstance Win32_Process -Filter "Name='xclient.exe'" | ForEach-Object {
        if ($_.CommandLine -match '--mode\s+(\w+)') { $Matches[1] }
    })
}
function Invoke-Msiexec([string]$Arguments, [string]$Log) {
    $p = Start-Process msiexec.exe -ArgumentList "$Arguments /qn /l*v `"$Log`"" -Wait -PassThru
    $p.ExitCode
}
function Invoke-WinRazorPython([string]$Code) {
    Push-Location $WinRazor
    try { & $python -c $Code 2>&1 | ForEach-Object { "$_" } } finally { Pop-Location }
}

# ---------------------------------------------------------------------------
# 1. Pre-flight
# ---------------------------------------------------------------------------
Write-Step '1. Pre-flight'
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { Fail-Preflight 'run as Administrator.' }

if (-not $Msi) {
    $Msi = Get-ChildItem (Join-Path $repoDir 'build\RelWithDebInfo-fakema\output') -Filter 'xclient_fakema_*.msi' -ErrorAction SilentlyContinue |
           Sort-Object LastWriteTime -Descending | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $Msi -or -not (Test-Path $Msi)) { Fail-Preflight "fake-MA msi not found ('$Msi'). Build it with build_msi.ps1 -XClientBinaries ..." }
$Msi = (Resolve-Path $Msi).Path
$version     = Get-MsiProperty $Msi 'ProductVersion'
$upgradeCode = Get-MsiProperty $Msi 'UpgradeCode'

if (-not $WinRazor) { $WinRazor = Join-Path (Split-Path -Parent $repoDir) 'win_razor' }
if (-not (Test-Path (Join-Path $WinRazor 'conftest.py'))) { Fail-Preflight "win_razor not found at '$WinRazor'." }
$WinRazor = (Resolve-Path $WinRazor).Path
$python = Join-Path $WinRazor 'venv\Scripts\python.exe'
if (-not (Test-Path $python)) { Fail-Preflight "win_razor venv missing: $python" }

$cmdagent = Join-Path $env:ProgramFiles 'McAfee\Agent\cmdagent.exe'
if (Test-Path $cmdagent) { Fail-Preflight "MA is installed ($cmdagent); uninstall it first - this test proves the msi works without MA." }
if (Test-Path 'HKLM:\SOFTWARE\WOW6432Node\McAfee\Agent') {
    if ($null -eq (Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\McAfee\Agent' -Name FakeForXClient -ErrorAction SilentlyContinue)) {
        Fail-Preflight 'a real MA registry key exists (HKLM\SOFTWARE\WOW6432Node\McAfee\Agent).'
    }
    Write-Warning 'A fake MA key from an earlier run is present; it will be reused and removed at the end.'
}
$installed = Get-InstalledXClient $upgradeCode
if ($installed.Count) { Fail-Preflight "XClient is already installed ($($installed -join ', ')); uninstall it first." }
if (Test-Path (Join-Path $WinRazor 'install\bin')) {
    Fail-Preflight "$WinRazor\install\bin exists, so win_razor would swap in those binaries; move it away."
}
if (-not $env:ARTIFACTORY_USER -or -not $env:ARTIFACTORY_TOKEN) { Fail-Preflight 'set ARTIFACTORY_USER and ARTIFACTORY_TOKEN (win_razor downloads HXSim sources/tools).' }

Write-Host "Msi        : $Msi"
Write-Host "Version    : $version (XCLIENT_VERSION for win_razor)"
Write-Host "Signature  : $((Get-AuthenticodeSignature $Msi).SignerCertificate.Subject)"
Write-Host "win_razor  : $WinRazor"
Write-Host "Logs       : $logDir"

$failures = New-Object System.Collections.Generic.List[string]
try {
    # -----------------------------------------------------------------------
    # 2. Fake Agent key
    # -----------------------------------------------------------------------
    Write-Step '2. Add the fake MA registry key'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $keyTool -Enable
    if ($LASTEXITCODE -ne 0) { throw "fake_ma_key.ps1 -Enable failed ($LASTEXITCODE)" }

    # Seed win_razor's key-less stub policy before the install. With no MA, this file is the only
    # policy source, and XClient's self-protection would otherwise lock it (and its folder) so
    # HXSim provisioning couldn't drop its PKI-pinned version. The template turns protection off.
    $stubTemplate = Join-Path $WinRazor 'install\ma_stub_policy.xml'
    if (-not (Select-String -Path $stubTemplate -SimpleMatch '"mxa/process/protection_enabled" value="false"' -Quiet)) {
        throw "$stubTemplate doesn't set mxa/process/protection_enabled=false"
    }
    $stubDir = Join-Path $env:ProgramData 'Trellix\XClient'
    New-Item -ItemType Directory -Force -Path $stubDir | Out-Null
    Copy-Item $stubTemplate (Join-Path $stubDir 'ma_stub_policy.xml') -Force
    Write-Host "Seeded $stubDir\ma_stub_policy.xml (self-protection off)"

    # -----------------------------------------------------------------------
    # 3. Install without MA
    # -----------------------------------------------------------------------
    Write-Step '3. Install the fake-MA msi (no MA on the host)'
    $rc = Invoke-Msiexec "/i `"$Msi`"" (Join-Path $logDir 'install.log')
    Write-Host "msiexec /i exit code: $rc"
    if ($rc -ne 0 -and $rc -ne 3010) { throw "msi install failed ($rc); see $logDir\install.log" }
    if (Test-Path $cmdagent) { throw 'MA appeared after the install; expected none.' }

    $deadline = (Get-Date).AddSeconds(180)
    # Only SERVICE until a policy enables Eventor; with the fake MA that is the stub policy HXSim
    # provisioning drops (with real MA it would be local_policy_config).
    do { Start-Sleep 5; $modes = Get-XClientModes } until ($modes -contains 'SERVICE' -or (Get-Date) -gt $deadline)
    Write-Host "xclient.exe modes running: $($modes -join ', ')"
    if ($modes -notcontains 'SERVICE') { throw 'XClient SERVICE did not start after install.' }
    $agentDll = Join-Path $env:ProgramFiles 'Trellix\XClient\mxAgent.dll'
    try {
        $fake = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($agentDll)).Contains('ma_stub.log')
        Write-Host "Installed mxAgent.dll linked against fake MA: $fake"
        if (-not $fake) { throw 'installed mxAgent.dll is not the fake-MA build' }
    } catch [UnauthorizedAccessException] { Write-Warning "Can't read $agentDll (self-protection); skipping marker check." }

    # -----------------------------------------------------------------------
    # 4. HXSim provisioning + sample test, through win_razor
    # -----------------------------------------------------------------------
    Write-Step '4. win_razor: provision with HXSim (no binary swap), then the sample test'
    $env:XCLIENT_VERSION = $version
    $env:PYTHONPATH = $e2eDir
    $pytestArgs = @('-m', 'pytest', '-p', 'fake_ma_plugin', '--confcutdir=tests', '-p', 'no:cacheprovider',
                    "--junitxml=$logDir\junit.xml", '-o', "log_file=$logDir\pytest.log",
                    'tests/test_ioc_alerts/setup_hxsim.py') + $Tests
    Write-Host "> python $($pytestArgs -join ' ')"
    Push-Location $WinRazor
    try {
        $ErrorActionPreference = 'Continue'
        & $python @pytestArgs 2>&1 | ForEach-Object { "$_" }
        $pytestRc = $LASTEXITCODE
        $ErrorActionPreference = 'Stop'
    } finally { Pop-Location }
    Write-Host "pytest exit code: $pytestRc"
    Write-Host "xclient.exe modes running after provisioning: $((Get-XClientModes) -join ', ')"
    if ($pytestRc -ne 0) { $failures.Add("win_razor tests failed (pytest exit $pytestRc); see $logDir\junit.xml") }
}
catch {
    $failures.Add($_.Exception.Message)
}
finally {
    # -----------------------------------------------------------------------
    # 5. Cleanup - always
    # -----------------------------------------------------------------------
    Write-Step '5. Cleanup'
    $cleanupProblems = New-Object System.Collections.Generic.List[string]

    try {
        Invoke-WinRazorPython "from tests.util import hxsim_ioc; hxsim_ioc.stop_all_hxsim(); hxsim_ioc.READY_MARKER.unlink(missing_ok=True); print('HXSim stopped, ready marker removed')"
    } catch { $cleanupProblems.Add("stopping HXSim: $($_.Exception.Message)") }

    # Uninstall while the fake key still exists: ProductPreChecks also runs on uninstall.
    foreach ($code in Get-InstalledXClient $upgradeCode) {
        $rc = Invoke-Msiexec "/x $code" (Join-Path $logDir 'uninstall.log')
        Write-Host "msiexec /x $code exit code: $rc"
        if ($rc -ne 0 -and $rc -ne 3010) { $cleanupProblems.Add("uninstall of $code failed ($rc); see $logDir\uninstall.log") }
    }

    $stubDir = Join-Path $env:ProgramData 'Trellix\XClient'
    foreach ($f in 'ma_stub_policy.xml', 'ma_stub.log') {
        $p = Join-Path $stubDir $f
        if (Test-Path $p) { Remove-Item $p -Force -ErrorAction SilentlyContinue; Write-Host "Removed $p" }
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $keyTool -Disable
    if ($LASTEXITCODE -ne 0) { $cleanupProblems.Add("fake_ma_key.ps1 -Disable failed ($LASTEXITCODE)") }

    # Host must be back to what normal side-loading expects.
    if (Test-Path 'HKLM:\SOFTWARE\WOW6432Node\McAfee\Agent') { $cleanupProblems.Add('MA registry key still present') }
    $left = Get-InstalledXClient $upgradeCode
    if ($left.Count) { $cleanupProblems.Add("XClient still installed: $($left -join ', ')") }
    if (Test-Path (Join-Path $env:ProgramFiles 'Trellix\XClient\xclient.exe')) { $cleanupProblems.Add('xclient.exe still present') }

    if ($cleanupProblems.Count) {
        foreach ($c in $cleanupProblems) { Write-Host "CLEANUP PROBLEM: $c" -ForegroundColor Red }
        $failures.Add('cleanup incomplete')
    } else {
        Write-Host 'Host restored: no MA key, no XClient.' -ForegroundColor Green
    }
}

Write-Host ''
if ($failures.Count) {
    foreach ($f in $failures) { Write-Host "FAILED: $f" -ForegroundColor Red }
    Write-Host "E2E RESULT: FAIL  (logs: $logDir)" -ForegroundColor Red
    Stop-Transcript | Out-Null
    exit 1
}
Write-Host "E2E RESULT: PASS  (logs: $logDir)" -ForegroundColor Green
Stop-Transcript | Out-Null
exit 0
