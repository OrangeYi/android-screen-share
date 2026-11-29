# ADB helpers shared by the GUI thread and background jobs (BackgroundJobs.ps1).
# Nothing here may touch WinForms controls.

function Invoke-Adb(
    [string]$serial,
    [string[]]$adbArguments,
    [switch]$allowFailure
) {
    $arguments = @()
    if ($serial) {
        $arguments += @('-s', $serial)
    }
    $arguments += $adbArguments

    # Windows PowerShell converts native stderr into ErrorRecord objects. With
    # ErrorActionPreference=Stop, harmless ADB startup messages such as
    # "daemon not running" would otherwise abort pairing before ADB is ready.
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = @(& $script:adbPath @arguments 2>&1 | ForEach-Object {
            [string]$_
        })
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if (-not $allowFailure -and $exitCode -ne 0) {
        throw (($output -join "`r`n").Trim())
    }
    return $output
}

function Get-DeviceWifiIpv4Address([string]$serial) {
    # Do not take the first `src` from `ip route`: cellular (rmnet*) and VPN
    # routes can appear before Wi-Fi. Prefer an address assigned directly to a
    # Wi-Fi interface, then use progressively broader Android fallbacks.
    $addressLines = Invoke-Adb $serial @('shell', '--', 'ip', '-o', '-4', 'addr', 'show') -allowFailure
    foreach ($line in $addressLines) {
        if ($line -match '^\d+:\s+([^\s:@]+)(?:@[^\s:]+)?\s+.*\binet\s+(\d{1,3}(?:\.\d{1,3}){3})/') {
            $interfaceName = $Matches[1]
            $ipAddress = $Matches[2]
            if ($interfaceName -match '^(?:wlan|swlan|wifi)\d+$') {
                return $ipAddress
            }
        }
    }

    $routeLines = Invoke-Adb $serial @('shell', '--', 'ip', '-4', 'route') -allowFailure
    foreach ($line in $routeLines) {
        if ($line -match '\bdev\s+(?:wlan|swlan|wifi)\d+\b' -and
            $line -match '\bsrc\s+(\d{1,3}(?:\.\d{1,3}){3})\b') {
            return $Matches[1]
        }
    }

    $wifiStatus = Invoke-Adb $serial @('shell', '--', 'cmd', 'wifi', 'status') -allowFailure
    foreach ($line in $wifiStatus) {
        if ($line -match '\bIP(?: Address)?:\s*/?(\d{1,3}(?:\.\d{1,3}){3})\b') {
            return $Matches[1]
        }
    }

    throw (Get-Text 'ipNotDetected')
}
