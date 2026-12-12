$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

. (Join-Path $PSScriptRoot '..\app\AdbCommon.ps1')
. (Join-Path $PSScriptRoot '..\app\WirelessDiscovery.ps1')

function Assert($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Get-Text([string]$Key, [object[]]$Values = @()) { $Key }
$script:logs = New-Object Collections.ArrayList
function Add-Log([string]$Message) { [void]$script:logs.Add($Message) }

# 1. Atomic text write creates, replaces, and leaves no leftover temp files.
$tempDir = Join-Path ([IO.Path]::GetTempPath()) ('ass-atomic-test-' + [Guid]::NewGuid().ToString('N'))
try {
    $targetFile = Join-Path $tempDir 'nested\settings.json'
    Write-TextAtomic $targetFile '{"step":1}'
    Assert ((Get-Content -LiteralPath $targetFile -Raw).Trim() -eq '{"step":1}') 'Initial atomic write failed'

    Write-TextAtomic $targetFile '{"step":2}'
    Assert ((Get-Content -LiteralPath $targetFile -Raw).Trim() -eq '{"step":2}') 'Atomic replacement failed'

    $leftovers = @(Get-ChildItem -LiteralPath (Split-Path $targetFile -Parent) -Filter '*.tmp.*')
    Assert ($leftovers.Count -eq 0) "Unexpected temp files left behind: $($leftovers.Count)"
} finally {
    Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
}

# 2. Battery dump parsing handles charging, discharging, and invalid inputs.
$chargingDump = @"
Current Battery Service state:
  AC powered: false
  USB powered: true
  status: 2
  level: 84
  scale: 100
"@
$b1 = ConvertFrom-BatteryDump $chargingDump
Assert ($null -ne $b1 -and $b1.Level -eq 84 -and $b1.Charging -eq $true) 'Charging battery dump parsed incorrectly'

$dischargingDump = @"
  status: 3
  level: 47
"@
$b2 = ConvertFrom-BatteryDump $dischargingDump
Assert ($null -ne $b2 -and $b2.Level -eq 47 -and $b2.Charging -eq $false) 'Discharging battery dump parsed incorrectly'
Assert ($null -eq (ConvertFrom-BatteryDump '')) 'Empty battery dump should return null'
Assert ($null -eq (ConvertFrom-BatteryDump 'error: device offline')) 'Error battery dump should return null'

# 3. Wireless 5555 keepalive skips USB, already-5555, and already-enabled devices,
#    and invokes tcpip 5555 + connect <ip>:5555 for TLS wireless debugging endpoints.
$script:adbCalls = New-Object Collections.ArrayList
function Invoke-Adb([string]$serial, [string[]]$adbArguments, [switch]$allowFailure) {
    [void]$script:adbCalls.Add("$serial|$($adbArguments -join ' ')")
    return @()
}
function Invoke-DiscoveryAdb([string[]]$Arguments, [int]$TimeoutMs = 4000) {
    [void]$script:adbCalls.Add("DISCOVERY|$($Arguments -join ' ')")
    return 'connected to 192.168.50.20:5555'
}

$devices = @(
    [pscustomobject]@{ Serial='USB123'; Identity='ID_USB'; IsUsb=$true },
    [pscustomobject]@{ Serial='192.168.50.10:5555'; Identity='ID_ALREADY_5555'; IsUsb=$false },
    [pscustomobject]@{ Serial='192.168.50.15:40123'; Identity='ID_DONE'; IsUsb=$false },
    [pscustomobject]@{ Serial='192.168.50.20:41234'; Identity='ID_TLS'; IsUsb=$false }
)
$enabled = @(Enable-WirelessKeepalive5555 $devices @('ID_DONE'))
Assert ($enabled -contains 'ID_ALREADY_5555') 'Already-5555 identity was not recorded'
Assert ($enabled -contains 'ID_TLS') 'TLS device keepalive did not succeed'
Assert ($enabled -notcontains 'ID_USB') 'USB device should not trigger wireless keepalive'
Assert ($enabled -notcontains 'ID_DONE') 'Already-enabled identity should be skipped'
Assert ($script:adbCalls.Count -eq 2) "Expected exactly 2 ADB calls, got $($script:adbCalls.Count)"
Assert ($script:adbCalls[0] -eq '192.168.50.20:41234|tcpip 5555') "Unexpected tcpip call: $($script:adbCalls[0])"
Assert ($script:adbCalls[1] -eq 'DISCOVERY|connect 192.168.50.20:5555') "Unexpected connect call: $($script:adbCalls[1])"

Write-Output 'PASS: atomic file write, battery dump parser, wireless 5555 keepalive'
