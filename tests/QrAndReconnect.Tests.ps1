$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms
$appDir = Join-Path $PSScriptRoot '..\app'
if (-not ('AndroidScreenShare.QrCode' -as [type])) {
    Add-Type -Path (Join-Path $appDir 'DesktopIntegration.cs') -ReferencedAssemblies @(
        'System.dll', 'System.Core.dll', 'System.Windows.Forms.dll', 'System.Drawing.dll')
}
. (Join-Path $appDir 'IndependentApps.ps1')
. (Join-Path $appDir 'WirelessQrPair.ps1')
. (Join-Path $appDir 'ShareSessions.ps1')

function Assert($condition, [string]$message) { if (-not $condition) { throw $message } }
function Get-Text([string]$key, [object[]]$values = @()) { $key }
$script:logs = New-Object Collections.ArrayList
function Add-Log([string]$message) { [void]$script:logs.Add($message) }

# 1. 720p independent app display geometry
$p720 = Get-IndependentAppDisplay '720p' $false
$l720 = Get-IndependentAppDisplay '720p' $true
Assert ($p720.Spec -eq '720x1280/240' -and $l720.Spec -eq '1280x720/240') '720p independent app display spec was wrong'

# 2. QR pairing session & mDNS pairing filter
$qr = New-WirelessQrPairSession
Assert ($qr.Payload -cmatch '^WIFI:T:ADB;S:ass-[0-9a-f]{8};P:[a-z0-9]{6};;$') "Unexpected QR payload: $($qr.Payload)"
Assert ([Text.Encoding]::UTF8.GetByteCount($qr.Payload) -le 42) 'QR payload exceeded Version 3-M capacity'
$mdnsSample = "other-1234`t_adb-tls-pairing._tcp`t192.168.1.9:37000`n" +
    "$($qr.ServiceName)`t_adb-tls-connect._tcp`t192.168.1.10:38000`n" +
    "$($qr.ServiceName)`t_adb-tls-pairing._tcp`t192.168.1.10:39000"
Assert ((Find-QrPairingEndpoint $mdnsSample $qr.ServiceName) -eq '192.168.1.10:39000') 'mDNS pairing endpoint was not matched accurately'
Assert ($null -eq (Find-QrPairingEndpoint $mdnsSample 'ass-00000000')) 'Unrelated service name matched'

# 3. Mathematical verification of QR matrix: format info, byte-mode decode, and RS syndrome = 0
$grid = [AndroidScreenShare.QrCode]::Encode($qr.Payload)
Assert ($grid.GetLength(0) -eq 29 -and $grid.GetLength(1) -eq 29) 'QR matrix is not Version 3 (29x29)'
Assert ($grid[21, 8] -eq $true) 'QR dark module at (21,8) missing'
Assert ($grid[22, 22] -eq $true -and $grid[21, 22] -eq $false -and $grid[20, 22] -eq $true) 'Version 3 alignment pattern invalid'

# Read format info from TL copy and verify BCH(15,5) + mask extraction
$tlRow = @(8,8,8,8,8,8,8,8,7,5,4,3,2,1,0)
$tlCol = @(0,1,2,3,4,5,7,8,8,8,8,8,8,8,8)
$fmt = 0
for ($i = 0; $i -lt 15; $i++) {
    $b1 = [int]$grid[$tlRow[$i], $tlCol[$i]]
    $b2 = if ($i -lt 7) { [int]$grid[(28 - $i), 8] } else { [int]$grid[8, (14 + $i)] }
    Assert ($b1 -eq $b2) "Format info copy mismatch at bit $i"
    $fmt = ($fmt -shl 1) -bor $b1
}
$rawFmt = $fmt -bxor 0x5412
$eccBits = ($rawFmt -shr 13) -band 3
$mask = ($rawFmt -shr 10) -band 7
Assert ($eccBits -eq 0) "Expected ECC level M (0), got $eccBits"

# Reconstruct function mask and read back all 70 codewords (unmasked)
$isFunc = New-Object 'bool[,]' 29, 29
foreach ($orig in @(@(0,0), @(0,22), @(22,0))) {
    for ($dr = -1; $dr -le 7; $dr++) {
        for ($dc = -1; $dc -le 7; $dc++) {
            $r = $orig[0] + $dr; $c = $orig[1] + $dc
            if ($r -ge 0 -and $r -lt 29 -and $c -ge 0 -and $c -lt 29) { $isFunc[$r, $c] = $true }
        }
    }
}
for ($i = 8; $i -lt 21; $i++) { $isFunc[6, $i] = $true; $isFunc[$i, 6] = $true }
for ($dr = -2; $dr -le 2; $dr++) { for ($dc = -2; $dc -le 2; $dc++) { $isFunc[(22 + $dr), (22 + $dc)] = $true } }
for ($i = 0; $i -le 8; $i++) { $isFunc[8, $i] = $true; $isFunc[$i, 8] = $true }
for ($i = 21; $i -lt 29; $i++) { $isFunc[8, $i] = $true; $isFunc[$i, 8] = $true }

$bits = New-Object 'Collections.Generic.List[int]'
$upward = $true
for ($right = 28; $right -ge 1; $right -= 2) {
    if ($right -eq 6) { $right = 5 }
    for ($step = 0; $step -lt 29; $step++) {
        $r = if ($upward) { 28 - $step } else { $step }
        for ($dx = 0; $dx -lt 2; $dx++) {
            $c = $right - $dx
            if ($isFunc[$r, $c]) { continue }
            $inv = switch ($mask) {
                0 { (($r + $c) % 2) -eq 0 }
                1 { ($r % 2) -eq 0 }
                2 { ($c % 3) -eq 0 }
                3 { (($r + $c) % 3) -eq 0 }
                4 { (([Math]::Floor($r / 2) + [Math]::Floor($c / 3)) % 2) -eq 0 }
                5 { ((($r * $c) % 2) + (($r * $c) % 3)) -eq 0 }
                6 { (((($r * $c) % 2) + (($r * $c) % 3)) % 2) -eq 0 }
                7 { (((($r + $c) % 2) + (($r * $c) % 3)) % 2) -eq 0 }
            }
            $v = [bool]$grid[$r, $c]
            if ($inv) { $v = -not $v }
            $bits.Add([int]$v)
        }
    }
    $upward = -not $upward
}
Assert ($bits.Count -eq 567) "Expected 567 data+EC+remainder bits, got $($bits.Count)"
$codewords = New-Object byte[] 70
for ($i = 0; $i -lt 70; $i++) {
    $b = 0
    for ($k = 0; $k -lt 8; $k++) { $b = ($b -shl 1) -bor $bits[$i * 8 + $k] }
    $codewords[$i] = [byte]$b
}
# Decode Byte-mode header + payload
$mode = ($codewords[0] -shr 4) -band 0xF
$len = (($codewords[0] -band 0xF) -shl 4) -bor (($codewords[1] -shr 4) -band 0xF)
Assert ($mode -eq 4) "Expected Byte mode (4), got $mode"
$decodedBytes = New-Object byte[] $len
for ($i = 0; $i -lt $len; $i++) {
    $decodedBytes[$i] = [byte]((($codewords[$i + 1] -band 0xF) -shl 4) -bor (($codewords[$i + 2] -shr 4) -band 0xF))
}
$decoded = [Text.Encoding]::UTF8.GetString($decodedBytes)
Assert ($decoded -eq $qr.Payload) "Decoded QR text mismatch: '$decoded' vs '$($qr.Payload)'"

# Verify Reed-Solomon syndrome = 0 for all 26 roots alpha^0 .. alpha^25 in GF(256)
function GfMul([int]$a, [int]$b) {
    $res = 0
    for ($i = 0; $i -lt 8; $i++) {
        if (($b -band 1) -ne 0) { $res = $res -bxor $a }
        $hi = ($a -band 0x80) -ne 0
        $a = ($a -shl 1) -band 0xFF
        if ($hi) { $a = $a -bxor 0x1D }
        $b = $b -shr 1
    }
    return $res
}
$root = 1
for ($r = 0; $r -lt 26; $r++) {
    $acc = 0
    foreach ($cw in $codewords) { $acc = (GfMul $acc $root) -bxor [int]$cw }
    Assert ($acc -eq 0) "Reed-Solomon syndrome non-zero at root $r ($acc)"
    $root = GfMul $root 2
}

$bmp = [AndroidScreenShare.QrCode]::RenderBitmap($qr.Payload, 8, 4)
try {
    Assert ($bmp.Width -eq 296 -and $bmp.Height -eq 296) 'Rendered QR bitmap had wrong dimensions'
    Assert ($bmp.GetPixel(0, 0).R -eq 255) 'QR quiet zone was not white'
} finally { $bmp.Dispose() }

# 4. Wireless auto-reconnect scheduling and bounded retry exhaustion
$script:reconnects = @{}
$usbSession = [pscustomobject]@{ Mode='mirror'; IsUsb=$true; Serial='USB1'; CompanionActive=$false; Launch=@{ Identity='ID1' }; Process=[pscustomobject]@{ ExitCode=1 } }
Assert (-not (Start-WirelessReconnect $usbSession)) 'USB session should not schedule wireless reconnect'

$cleanExit = [pscustomobject]@{ Mode='mirror'; IsUsb=$false; Serial='192.168.1.2:5555'; CompanionActive=$false; Launch=@{ Identity='ID1' }; Process=[pscustomobject]@{ ExitCode=0 } }
Assert (-not (Start-WirelessReconnect $cleanExit)) 'Clean user exit (ExitCode=0) should not schedule reconnect'

$dropped = [pscustomobject]@{ Mode='app'; IsUsb=$false; Serial='192.168.1.2:5555'; CompanionActive=$true; Launch=@{ Identity='ID1' }; Process=[pscustomobject]@{ ExitCode=2 } }
Assert (Start-WirelessReconnect $dropped) 'Dropped wireless session did not schedule reconnect'
Assert ($script:reconnects.ContainsKey('app') -and $script:reconnects.app.MaxAttempts -eq 3) 'Reconnect state missing'

$script:reconnects.app.Attempt = 1
Fail-OpenShareSession 'offline' @{ Kind='reconnect'; Mode='app' }
Assert ($script:reconnects.ContainsKey('app')) 'Reconnect gave up too early after attempt 1'
$script:reconnects.app.Attempt = 3
Fail-OpenShareSession 'offline' @{ Kind='reconnect'; Mode='app' }
Assert (-not $script:reconnects.ContainsKey('app')) 'Reconnect did not stop after max attempts'

Write-Output 'PASS: 720p app display, QR ISO-18004 roundtrip + RS syndrome, mDNS pairing filter, wireless auto-reconnect'
