<#
.SYNOPSIS
    Reports whether this Orbit agent could run xclient_win_razor's tests itself. Changes nothing on the host.

.DESCRIPTION
    Read-only checks: account, admin rights and session; OS; Trellix test roots; security software (Defender,
    MA/ENS, an installed XClient); free disk; and network reach through the proxy to what the tests and
    setup.ps1 use (8.8.8.8, ipv6.google.com, github.com, github.trellix.com, Artifactory, the FireEye feeds,
    the xclient_win_razor repo). Prints one line per check and writes them to -Out. Always exits 0.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File orbit\agent_probe.ps1 -Out build\agent_probe.txt
#>
[CmdletBinding()]
param(
    [string]$Out,
    [string]$RazorRepo = 'https://github.com/hzy033212-trellix/xclient_win_razor.git'
)

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$lines = New-Object System.Collections.Generic.List[string]
function Report([string]$Name, $Value) { $l = '{0,-28}: {1}' -f $Name, $Value; $lines.Add($l); Write-Host $l }
function Try-Get([scriptblock]$Block) { try { & $Block } catch { "ERROR $($_.Exception.Message)" } }

Write-Host '=== Agent probe (read-only)'

# Account and session
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
Report 'Account' $id.Name
Report 'Administrator (elevated)' ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Report 'Session id' (Get-Process -Id $PID).SessionId
Report 'Interactive user session' (Try-Get { $q = (& quser 2>$null); if ($q) { ($q | Select-Object -Skip 1) -join ' | ' } else { 'none' } })
Report 'Jenkins agent as service' (Try-Get { $s = Get-CimInstance Win32_Service | Where-Object { $_.PathName -match 'java|jenkins|agent\.jar' } | Select-Object -First 1; if ($s) { "$($s.Name) as $($s.StartName)" } else { 'not found (not a service?)' } })

# OS
$os = Get-CimInstance Win32_OperatingSystem
Report 'OS' "$($os.Caption) $($os.Version) build $($os.BuildNumber)"
Report 'Product type' $(switch ($os.ProductType) { 1 { 'workstation' } 2 { 'domain controller' } 3 { 'server' } default { $os.ProductType } })
Report 'PowerShell' $PSVersionTable.PSVersion
Report 'Reboot pending' ((Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                          [bool](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue))
# Each pending rename on its own line: xclient_win_razor refuses to start if one involves \drivers\mfe, McAfee or Trellix.
$pending = @((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations | Where-Object { $_ })
Report 'Pending file renames' $pending.Count
$pending | Select-Object -First 30 | ForEach-Object { Report '  pending' $_ }
Report 'Pending rename blocks razor' ([bool]($pending | Where-Object { $_ -match '\\drivers\\mfe|McAfee|Trellix' }))
Report 'CBS RebootPending' (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
Report 'WU RebootRequired' (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
$bcd = (& bcdedit /enum '{current}' 2>$null)
Report 'bcdedit testsigning' $(($bcd | Select-String 'testsigning') -replace '\s+', ' '; if (-not ($bcd | Select-String 'testsigning')) { 'not set (off)' })
Report 'bcdedit nointegritychecks' $(if ($bcd | Select-String 'nointegritychecks') { ($bcd | Select-String 'nointegritychecks') -replace '\s+', ' ' } else { 'not set (off)' })
Report 'Secure Boot' (Try-Get { Confirm-SecureBootUEFI -ErrorAction Stop })

# Trellix test roots (the fake-MA MSI and mxAgent.dll are test-signed)
foreach ($store in 'Root', 'TrustedPublisher') {
    $c = @(Get-ChildItem "Cert:\LocalMachine\$store" | Where-Object Subject -like 'CN=Trellix Test*' | ForEach-Object { $_.Subject -replace '^CN=' })
    Report "Trellix Test certs ($store)" $(if ($c) { $c -join ', ' } else { 'none' })
}

# Security software
Report 'Defender' (Try-Get { $m = Get-MpComputerStatus; "AV $($m.AntivirusEnabled), real-time $($m.RealTimeProtectionEnabled), tamper $($m.IsTamperProtected)" })
Report 'McAfee/Trellix Agent (MA)' $(if (Test-Path 'C:\Program Files\McAfee\Agent\cmdagent.exe') { 'INSTALLED' } else { 'not installed' })
Report 'MA registry key' $(if (Test-Path 'HKLM:\SOFTWARE\WOW6432Node\McAfee\Agent') { 'present' } else { 'absent' })
# Whether MA could be removed before a no-MA test (read-only: nothing is uninstalled).
$maDir = 'C:\Program Files\McAfee\Agent'
if (Test-Path "$maDir\cmdagent.exe") {
    Report 'MA FrmInst.exe' $(foreach ($p in "$maDir\x86\FrmInst.exe", "$maDir\FrmInst.exe") { if (Test-Path $p) { $p; break } })
    $ma = Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\McAfee\Agent' -ErrorAction SilentlyContinue
    foreach ($n in 'AgentVersion', 'AgentMode', 'ePOServerList', 'LastASCTime', 'Installed Path') {
        if ($ma -and $null -ne $ma.$n) { Report "MA reg $n" $ma.$n }
    }
    # cmdagent -i: agent info (mode, ePO server, last contact); output is plain text.
    $info = Try-Get { & "$maDir\cmdagent.exe" -i 2>&1 }
    $info | Where-Object { $_ -match 'Version|Mode|Server|Policy|Guid|Communication|Status|Managed' } | Select-Object -First 12 |
        ForEach-Object { Report '  cmdagent -i' ($_.ToString().Trim()) }
    Report 'MA services' ((Get-Service | Where-Object { $_.Name -match '^(masvc|macmnsvc|mfemms|mfefire|mfevtp|mfetp|McAfeeFramework|xagt|dxlsvc|DXL)' } |
        ForEach-Object { "$($_.Name)($($_.Status),$($_.StartType))" }) -join ' ')
    # Self protection: Access Protection keeps the MA folder and services from being changed.
    Report 'MA self-protection driver' $(if (Get-CimInstance Win32_SystemDriver | Where-Object { $_.Name -in 'mfeaack', 'mfehidk' -and $_.State -eq 'Running' }) { 'running' } else { 'none running' })
    $sp = Get-ItemProperty 'HKLM:\SOFTWARE\WOW6432Node\McAfee\SystemCore\VSCore\On Access Scanner\BehaviourBlocking' -ErrorAction SilentlyContinue
    Report 'VSCore AP setting' $(if ($sp) { "APEnabled=$($sp.APEnabled)" } else { 'no VSCore AP key' })
    $prod = Get-CimInstance Win32_Product -Filter "Name like 'Trellix Agent%' or Name like 'McAfee Agent%'" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($prod) { Report 'MA product' "$($prod.Name) $($prod.Version) $($prod.IdentifyingNumber)" }
}
Report 'XClient installed' $(if (Test-Path 'C:\Program Files\Trellix\XClient\xclient.exe') { 'YES' } else { 'no' })
$mfe = @(Get-CimInstance Win32_SystemDriver | Where-Object Name -like 'mfe*' | ForEach-Object { "$($_.Name)($($_.State))" })
Report 'mfe* kernel drivers' $(if ($mfe) { $mfe -join ' ' } else { 'none' })
# Each mfe* driver with its file version: an older mfehidk from another product (ENS) already loaded would
# stop XClient's MPT 26.x from starting its event source ("Error initializing MPT events").
Get-CimInstance Win32_SystemDriver | Where-Object Name -like 'mfe*' | ForEach-Object {
    $sys = Join-Path "$env:SystemRoot\System32\drivers" (Split-Path $_.PathName -Leaf)
    $ver = if (Test-Path $sys) { (Get-Item $sys).VersionInfo.FileVersion } else { 'file missing' }
    Report "  driver $($_.Name)" "$($_.State) $($_.StartMode) $ver"
}
$uninst = @(Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
                             'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*' -ErrorAction SilentlyContinue |
            Where-Object { $_.DisplayName -match 'McAfee|Trellix|Endpoint Security|FireEye' } |
            ForEach-Object { "$($_.DisplayName) $($_.DisplayVersion)" } | Sort-Object -Unique)
Report 'Uninstall entries (mfe/ENS)' $(if ($uninst) { $uninst -join ', ' } else { 'none' })
$av = @(Try-Get { Get-CimInstance Win32_Product -Filter "Name like '%McAfee%' or Name like '%Trellix%' or Name like '%Endpoint Security%'" | ForEach-Object Name })
Report 'McAfee/Trellix products' $(if ($av) { $av -join ', ' } else { 'none' })
Report 'File system filters' (Try-Get { ((& fltmc filters 2>$null) | Select-Object -Skip 3 | ForEach-Object { ($_ -split '\s+')[0] } | Where-Object { $_ }) -join ' ' })

# Disk
foreach ($d in Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3') {
    Report "Disk $($d.DeviceID) free" ('{0:N1} GB of {1:N1} GB' -f ($d.FreeSpace / 1GB), ($d.Size / 1GB))
}

# Tools the tests would otherwise download
Report 'C:\nwr exists' (Test-Path 'C:\nwr')
Report 'python' (Try-Get { (& python --version 2>&1) -join ' ' })
Report 'git' (Try-Get { (& git --version 2>&1) -join ' ' })

# Network (the tests' own targets, then setup.ps1's downloads through the proxy)
Report 'Proxy (HTTPS_PROXY)' $env:HTTPS_PROXY
Report 'TCP 8.8.8.8:80 direct' (Try-Get { $c = New-Object Net.Sockets.TcpClient; $ok = $c.ConnectAsync('8.8.8.8', 80).Wait(5000); $c.Close(); $ok })
Report 'UDP/ICMP 8.8.8.8 ping' (Try-Get { (New-Object Net.NetworkInformation.Ping).Send('8.8.8.8', 3000).Status })
Report 'DNS www.google.com' (Try-Get { ([Net.Dns]::GetHostAddresses('www.google.com') | Select-Object -First 2) -join ' ' })
Report 'DNS ipv6.google.com (AAAA)' (Try-Get { ([Net.Dns]::GetHostAddresses('ipv6.google.com') | Select-Object -First 1) -join ' ' })
Report 'IPv6 global address' (Try-Get { $a = Get-NetIPAddress -AddressFamily IPv6 -ErrorAction Stop | Where-Object { $_.PrefixOrigin -ne 'WellKnown' -and $_.IPAddress -notlike 'fe80*' -and $_.IPAddress -ne '::1' }; if ($a) { ($a.IPAddress) -join ' ' } else { 'none' } })
foreach ($u in 'https://www.google.com', 'https://github.com', 'https://github.trellix.com',
               'https://artifactory.trellix.com/artifactory/api/system/ping', 'https://artifactory.eng.fireeye.com/Agent-Tools/WinTools/') {
    foreach ($via in 'direct', 'proxy') {
        Report "HTTP $via $(([uri]$u).Host)" (Try-Get {
            $p = @{ Uri = $u; UseBasicParsing = $true; TimeoutSec = 15; Method = 'Head' }
            if ($via -eq 'proxy') { if (-not $env:HTTPS_PROXY) { return 'no proxy set' }; $p.Proxy = $env:HTTPS_PROXY }
            try { (Invoke-WebRequest @p).StatusCode } catch { if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { throw } }
        })
    }
}
# The xclient_win_razor repo, with the job's GitHub credential if set (as an HTTP header, not stored)
Report 'xclient_win_razor ls-remote' (Try-Get {
    $auth = @()
    if ($env:GH_USER -and $env:GH_TOKEN) {
        $b = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("$($env:GH_USER):$($env:GH_TOKEN)"))
        $auth = @('-c', 'credential.helper=', '-c', "http.extraHeader=Authorization: Basic $b")
    }
    $env:GIT_TERMINAL_PROMPT = '0'
    $r = & git @auth ls-remote --heads $RazorRepo main 2>&1
    if ($LASTEXITCODE -eq 0) { "OK $(($r | Select-Object -First 1) -replace '\s+refs.*')" } else { "FAILED ($LASTEXITCODE): $(($r | Select-Object -Last 1))" }
})

if ($Out) {
    New-Item -ItemType Directory -Force -Path (Split-Path $Out) | Out-Null
    $lines | Set-Content $Out
    Write-Host "Probe written to $Out"
}
exit 0
