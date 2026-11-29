$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
. (Join-Path $PSScriptRoot '..\app\WirelessDiscovery.ps1')
function Assert($Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Add-Log([string]$Message) {}
function Get-Text([string]$Key) { $Key }
function Get-TestDevice([string]$Serial = '192.168.50.8:5555') {
    [pscustomobject]@{Serial=$Serial; Identity='TEST_DEVICE'; Details='model:Test'}
}

Assert (Test-WirelessEndpoint '192.168.50.8:5555') 'Valid endpoint rejected'
Assert (-not (Test-WirelessEndpoint '999.168.1.1:5555')) 'Invalid IPv4 accepted'
Assert (-not (Test-WirelessEndpoint '192.168.50.8:65536')) 'Invalid port accepted'
Assert (-not (Test-DiscoveryTarget @() 'old' 'TEST_DEVICE')) 'Empty device list matched'
Assert (Test-DiscoveryTarget @((Get-TestDevice '192.168.50.9:41234')) 'old-address' 'TEST_DEVICE') 'Stable identity did not survive address change'

$transports = @(ConvertFrom-AdbDeviceList @(
    'adb-test._adb-tls-connect._tcp device model:Test',
    '192.168.50.8:5555 device model:Test',
    'test-usb unauthorized usb:1-2',
    'test-usb-2 offline usb:1-3',
    'test-usb-3 device model:Test',
    'emulator-5554 device model:Test'
))
Assert ($transports.Count -eq 4) 'Offline or unauthorized devices were treated as usable'
Assert (@($transports | Where-Object IsUsb).Count -eq 1) 'Non-USB transport was classified as USB'

# Fast path must never search when the selected physical device is online.
function Get-DiscoveryDevices { Get-TestDevice }
function Find-OpenWirelessEndpoints { throw 'Unexpected port scan on fast path' }
function Invoke-DiscoveryAdb { throw 'Unexpected ADB connect on fast path' }
$result = @(Find-WirelessDevices 'old-address' 'TEST_DEVICE' '')
Assert ($result.Count -eq 1) 'Fast path lost the device'

# Saved-address reconnection must work from an empty ADB list.
$script:testConnected = $false
function Get-DiscoveryDevices { if ($script:testConnected) { Get-TestDevice } }
function Find-OpenWirelessEndpoints { param($Endpoints, $TimeoutMs) $Endpoints }
function Invoke-DiscoveryAdb { param($Arguments, $TimeoutMs)
    if ($Arguments[0] -ne 'connect') { throw 'Unexpected discovery after cached reconnection' }
    $script:testConnected = $true
    'connected'
}
$result = @(Find-WirelessDevices '192.168.50.8:5555' 'TEST_DEVICE' '')
Assert ($result.Count -eq 1) 'Cache reconnect failed'

# Only connect-service ports are used; pairing-service ports must be ignored.
$script:testConnected = $false
$script:testConnects = @()
function Find-OpenWirelessEndpoints { param($Endpoints, $TimeoutMs) }
function Invoke-DiscoveryAdb { param($Arguments, $TimeoutMs)
    if ($Arguments[0] -eq 'mdns') {
        return "test _adb-tls-pairing._tcp 192.168.50.8:40000`ntest _adb-tls-connect._tcp 192.168.50.8:41000"
    }
    if ($Arguments[0] -eq 'connect') {
        $script:testConnects += $Arguments[1]
        $script:testConnected = $true
        return 'connected'
    }
    throw 'Unexpected command'
}
function Get-LocalWirelessCandidates { throw 'LAN scan ran after mDNS found the phone' }
$result = @(Find-WirelessDevices 'old-address' 'TEST_DEVICE' '')
Assert ($script:testConnects.Count -eq 1 -and $script:testConnects[0] -eq '192.168.50.8:41000') 'Pairing port was treated as a connection port'
Assert ($result.Count -eq 1) 'mDNS discovery failed'

# Automatic discovery must NOT run a LAN port scan when mDNS finds nothing.
$script:testConnected = $false
function Get-LocalWirelessCandidates { throw 'LAN scan ran automatically without user request' }
function Find-OpenWirelessEndpoints { param($Endpoints, $TimeoutMs) $Endpoints }
function Invoke-DiscoveryAdb { param($Arguments, $TimeoutMs)
    if ($Arguments[0] -eq 'mdns') { return 'List of discovered mdns services' }
    throw 'Unexpected ADB connect during automatic discovery'
}
$result = @(Find-WirelessDevices '' '' '')
Assert ($result.Count -eq 0) 'Automatic discovery should not have connected to LAN hosts'

# Manual LAN scan returns candidates without auto-connecting, and filters known/declined hosts.
function Get-LocalWirelessCandidates { @('192.168.50.8:5555', '192.168.50.9:5555', '192.168.50.10:5555') }
$knownDevices = @((Get-TestDevice '192.168.50.8:5555'))
$lan = @(Find-LanWirelessCandidates $knownDevices @('192.168.50.9:5555'))
Assert ($lan.Count -eq 1 -and $lan[0] -eq '192.168.50.10:5555') 'Manual LAN scan did not filter known/declined endpoints'
Write-Output 'PASS: endpoint validation, device identity, fast path, cached reconnect, mDNS filtering, manual LAN candidates'
