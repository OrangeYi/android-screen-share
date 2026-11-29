# Android 11+ wireless debugging QR code pairing.
# Generates a WIFI:T:ADB QR payload, polls `adb mdns services` asynchronously
# for the matching _adb-tls-pairing._tcp instance, and runs `adb pair`.

function New-WirelessQrPairSession {
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 10
        $rng.GetBytes($bytes)
        $hex = -join ($bytes[0..3] | ForEach-Object { $_.ToString('x2') })
        $alphabet = 'abcdefghjkmnpqrstuvwxyz23456789'
        $passChars = for ($i = 4; $i -lt 10; $i++) { $alphabet[$bytes[$i] % $alphabet.Length] }
        $serviceName = "ass-$hex"
        $password = -join $passChars
        [pscustomobject]@{
            ServiceName = $serviceName
            Password = $password
            Payload = "WIFI:T:ADB;S:$serviceName;P:$password;;"
        }
    } finally { $rng.Dispose() }
}

function Find-QrPairingEndpoint([string]$mdnsOutput, [string]$serviceName) {
    if (-not $mdnsOutput -or -not $serviceName) { return $null }
    $pattern = '^\s*' + [regex]::Escape($serviceName) + '\s+_adb-tls-pairing\._tcp\.?\s+(\d{1,3}(?:\.\d{1,3}){3}:\d+)\b'
    foreach ($line in ($mdnsOutput -split '\r?\n')) {
        if ($line -match $pattern) { return $Matches[1] }
    }
    return $null
}

function Show-WirelessQrPairDialog {
    $session = New-WirelessQrPairSession
    $bitmap = [AndroidScreenShare.QrCode]::RenderBitmap($session.Payload, 8, 4)

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Text = Get-Text 'qrPairTitle'
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.AutoSize = $true
    $dialog.AutoSizeMode = 'GrowAndShrink'
    $dialog.Font = New-Object Drawing.Font('Segoe UI', 9)

    $layout = New-Object System.Windows.Forms.TableLayoutPanel
    $layout.Dock = 'Fill'
    $layout.AutoSize = $true
    $layout.AutoSizeMode = 'GrowAndShrink'
    $layout.Padding = New-Object System.Windows.Forms.Padding(20, 14, 20, 14)
    $layout.ColumnCount = 1
    $layout.RowCount = 4
    [void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    for ($r = 0; $r -lt 4; $r++) {
        [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
    }
    $dialog.Controls.Add($layout)

    $guide = New-Object System.Windows.Forms.Label
    $guide.Text = Get-Text 'qrPairGuide'
    $guide.AutoSize = $true
    $guide.MaximumSize = New-Object Drawing.Size(340, 0)
    $guide.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
    $layout.Controls.Add($guide, 0, 0)

    $picture = New-Object System.Windows.Forms.PictureBox
    $picture.Size = New-Object Drawing.Size(296, 296)
    $picture.SizeMode = 'CenterImage'
    $picture.Anchor = 'None'
    $picture.Image = $bitmap
    $layout.Controls.Add($picture, 0, 1)

    $status = New-Object System.Windows.Forms.Label
    $status.Text = Get-Text 'qrPairWaiting'
    $status.AutoSize = $true
    $status.Anchor = 'None'
    $status.Margin = New-Object System.Windows.Forms.Padding(0, 10, 0, 10)
    $status.ForeColor = [Drawing.Color]::DimGray
    $layout.Controls.Add($status, 0, 2)

    $closeButton = New-Object System.Windows.Forms.Button
    $closeButton.Text = Get-Text 'cancel'
    $closeButton.AutoSize = $true
    $closeButton.AutoSizeMode = 'GrowAndShrink'
    $closeButton.MinimumSize = New-Object Drawing.Size(100, 32)
    $closeButton.Anchor = 'None'
    $closeButton.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $layout.Controls.Add($closeButton, 0, 3)
    $dialog.CancelButton = $closeButton

    $state = [pscustomobject]@{
        Phase = 'scan'
        Probe = $null
        StartedAt = [DateTime]::MinValue
        Paired = $false
    }

    $timer = New-Object System.Windows.Forms.Timer
    $timer.Interval = 500
    $timer.Add_Tick({
        if ($state.Probe) {
            $probe = $state.Probe
            $done = $probe.Process.HasExited -and $probe.OutputComplete
            $timeout = if ($state.Phase -eq 'pair') { 8 } else { 3 }
            if (-not $done) {
                if (((Get-Date) - $state.StartedAt).TotalSeconds -ge $timeout) {
                    $probe.Dispose()
                    $state.Probe = $null
                    if ($state.Phase -eq 'pair') {
                        $state.Phase = 'scan'
                        $status.Text = Get-Text 'qrPairWaiting'
                    }
                }
                return
            }
            $lines = @()
            $line = ''
            while ($probe.TryReadLine([ref]$line)) { $lines += $line }
            $probe.Dispose()
            $state.Probe = $null
            $text = ($lines -join "`n").Trim()

            if ($state.Phase -eq 'scan') {
                $endpoint = Find-QrPairingEndpoint $text $session.ServiceName
                if ($endpoint) {
                    $state.Phase = 'pair'
                    $status.Text = Get-Text 'qrPairPairing' @($endpoint)
                    Add-Log (Get-Text 'qrPairPairing' @($endpoint))
                    $state.StartedAt = Get-Date
                    $state.Probe = [AndroidScreenShare.CapturedProcess]::new(
                        $script:adbPath, [string[]]@('pair', $endpoint, $session.Password), $script:scrcpyDir)
                }
            } elseif ($state.Phase -eq 'pair') {
                if ($text) { Add-Log $text }
                if ($text -match 'Successfully paired') {
                    $state.Paired = $true
                    $timer.Stop()
                    $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
                    $dialog.Close()
                } else {
                    $state.Phase = 'scan'
                    $status.Text = Get-Text 'qrPairRetry'
                }
            }
            return
        }
        if ($state.Phase -eq 'scan' -and ((Get-Date) - $state.StartedAt).TotalMilliseconds -ge 900) {
            $state.StartedAt = Get-Date
            $state.Probe = [AndroidScreenShare.CapturedProcess]::new(
                $script:adbPath, [string[]]@('mdns', 'services'), $script:scrcpyDir)
        }
    })

    $dialog.Add_Shown({ $timer.Start() })
    $dialog.Add_FormClosed({
        $timer.Stop()
        $timer.Dispose()
        if ($state.Probe) { $state.Probe.Dispose(); $state.Probe = $null }
        $picture.Image = $null
        $bitmap.Dispose()
    })

    try {
        [void]$dialog.ShowDialog($form)
        if ($state.Paired) {
            Refresh-Devices -ForceSearch
        }
    } finally {
        $dialog.Dispose()
    }
}
