param(
    [string]$AutoStartMode = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
if (-not ('AndroidScreenShare.CapturedProcess' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot 'DesktopIntegration.cs') -ReferencedAssemblies @(
        'System.dll', 'System.Core.dll', 'System.Windows.Forms.dll', 'System.Drawing.dll')
}

$script:root = Split-Path $PSScriptRoot -Parent
$localePath = Join-Path $script:root 'locales\zh-CN.json'
$script:T = ([IO.File]::ReadAllText($localePath, [Text.Encoding]::UTF8) | ConvertFrom-Json)
$script:scrcpyDir = Join-Path $script:root 'tools\scrcpy'
$script:adbPath = Join-Path $script:scrcpyDir 'adb.exe'
$script:scrcpyPath = Join-Path $script:scrcpyDir 'scrcpy.exe'
# scrcpy honors the ADB environment variable before searching PATH/current
# directory. Override stale or malformed system/user values so that both this
# app and scrcpy always use the adb.exe downloaded alongside scrcpy.
$env:ADB = $script:adbPath
$script:versionPath = Join-Path $script:root 'VERSION'
$script:updateScript = Join-Path $script:root 'Update.ps1'
$script:settingsPath = Join-Path $script:root 'data\settings.json'
$script:currentVersion = if (Test-Path -LiteralPath $script:versionPath) {
    ([IO.File]::ReadAllText($script:versionPath, [Text.Encoding]::UTF8)).Trim()
} else {
    '0.0.0'
}
$script:lastDeviceSerial = ''
$script:lastDeviceIdentity = ''
$script:refreshingDevices = $false
. (Join-Path $PSScriptRoot 'WirelessDiscovery.ps1')
$script:companionApk = Join-Path $script:root 'assets\companion.apk'
$script:companionPackage = 'dev.androidscreenshare.companion'
$script:companionVersionCode = 2
$script:sessions = @{}
$script:reconnects = @{}
$script:logBox = $null
$script:deviceCombo = $null
$script:modeCombo = $null
$script:resolutionCombo = $null
$script:videoCodecCombo = $null
$script:fpsCombo = $null
$script:bitrateCombo = $null
$script:audioCheck = $null
$script:audioCodecCombo = $null
$script:uhidKeyboardCheck = $null
$script:screenOffCheck = $null
$script:rememberWindowCheck = $null
$script:addressBox = $null
$script:pairCodeBox = $null
$script:loadingSettings = $true
$script:windowLayouts = @{}
$script:runLogPath = $null
$script:hotkeys = $null
$script:appListProbe = $null
$script:playerHotkeys = $null
$script:spacePlaybackCheck = $null
$script:playbackWorker = $null
$script:playbackInvocation = $null
$script:playbackAction = ''
$script:usbPoll = $null
$script:usbPollAt = [DateTime]::MinValue
$script:usbDeviceIdentities = @{}
$script:keepalive5555Check = $null
$script:keepaliveDone = @{}
$script:companionCheck = $null
$script:companionCache = @{}
$script:statusStripLabel = $null
$script:batteryPoll = $null
$script:batteryPollAt = [DateTime]::MinValue
$script:batterySerial = ''
$script:batteryInfo = $null

function Get-Text([string]$key, [object[]]$values = @()) {
    $value = [string]$script:T.$key
    if ($values.Count -gt 0) {
        return [string]::Format($value, $values)
    }
    return $value
}

function Add-Log([string]$message) {
    Write-RunLog $message
    if (-not $script:logBox) { return }
    if ($script:logBox.TextLength -gt 100000) {
        $script:logBox.Text = $script:logBox.Text.Substring($script:logBox.TextLength - 60000)
    }
    $timestamp = (Get-Date).ToString('HH:mm:ss')
    $script:logBox.AppendText("[$timestamp] $message`r`n")
    $script:logBox.SelectionStart = $script:logBox.TextLength
    $script:logBox.ScrollToCaret()
}

. (Join-Path $PSScriptRoot 'AdbCommon.ps1')
. (Join-Path $PSScriptRoot 'SessionDiagnostics.ps1')
. (Join-Path $PSScriptRoot 'IndependentApps.ps1')
. (Join-Path $PSScriptRoot 'PlaybackControls.ps1')
. (Join-Path $PSScriptRoot 'ShareSessions.ps1')
. (Join-Path $PSScriptRoot 'BackgroundJobs.ps1')
. (Join-Path $PSScriptRoot 'WirelessQrPair.ps1')

$script:pendingRefresh = $null
$script:declinedLanEndpoints = @{}
$script:busyControls = @()
$script:inTimerTick = $false
$script:autoStart = $null

function Get-SelectedSerial {
    $selected = $script:deviceCombo.SelectedItem
    if (-not $selected) {
        throw (Get-Text 'selectDevice')
    }
    return [string]$selected.Serial
}

function Update-BusyControls {
    $busy = Test-BackgroundJobBusy
    foreach ($control in $script:busyControls) { if ($control) { $control.Enabled = -not $busy } }
    if ($script:refreshButton) {
        $script:refreshButton.Text = if ($busy) { Get-Text 'working' } else { Get-Text 'refresh' }
    }
}

# Background job: optional pre-action (connect / pair / USB->Wi-Fi), then device
# discovery. Never connects to LAN scan results; it only reports them.
$script:deviceJobBody = {
    param($A)
    Invoke-Adb '' @('start-server') -allowFailure | Out-Null
    $result = [pscustomobject]@{
        Action = $A.Action; Listed = $false; Paired = $false; Address = ''
        Devices = @(); LanCandidates = @(); KeepaliveIdentities = @()
    }
    switch ($A.Action) {
        'connect' {
            foreach ($endpoint in @($A.Endpoints)) { Add-Log (Invoke-DiscoveryAdb @('connect', $endpoint)) }
            Start-Sleep -Milliseconds 500
        }
        'pair' {
            $output = (Invoke-Adb '' @('pair', $A.PairAddress, $A.PairCode) -allowFailure) -join ' '
            Add-Log $output
            $result.Paired = $output -match 'Successfully paired'
            if (-not $result.Paired) { return $result }
        }
        'usbwifi' {
            $wifiIp = Get-DeviceWifiIpv4Address $A.UsbSerial
            $address = "${wifiIp}:5555"
            Add-Log (Get-Text 'wifiAddressDetected' @($wifiIp))
            Invoke-Adb $A.UsbSerial @('tcpip', '5555') | Out-Null
            Start-Sleep -Milliseconds 1500
            Add-Log ((Invoke-Adb '' @('connect', $address)) -join ' ')
            $result.Address = $address
        }
    }
    if ($A.ListOnly) {
        $result.Devices = @(Get-DiscoveryDevices)
    } else {
        $result.Devices = @(Find-WirelessDevices $A.Previous $A.Identity $A.SavedAddress -ForceSearch:$A.ForceSearch)
        if (-not (Test-DiscoveryTarget $result.Devices $A.Previous $A.Identity)) {
            if ($A.ScanLan) {
                $result.LanCandidates = @(Find-LanWirelessCandidates $result.Devices ([string[]]$A.Declined))
                if ($result.LanCandidates.Count -eq 0) { Add-Log (Get-Text 'wirelessNotFound') }
            } else {
                Add-Log (Get-Text 'wirelessNotFound')
                Add-Log (Get-Text 'lanScanHint')
            }
        }
    }
    if ($A.Keepalive5555 -and $A.CanKeepalive -and $result.Devices.Count -gt 0) {
        $enabledIds = @(Enable-WirelessKeepalive5555 $result.Devices ([string[]]$A.KeepaliveDone))
        $result.KeepaliveIdentities = $enabledIds
        if ($enabledIds.Count -gt 0) {
            $result.Devices = @(Get-DiscoveryDevices)
        }
    }
    $result.Listed = $true
    $result
}

# Starts device discovery in the background. -ScanLan (explicit user search
# only) also looks for open port-5555 hosts, which the user must confirm.
function Refresh-Devices(
    [switch]$ListOnly,
    [switch]$ForceSearch,
    [switch]$ScanLan,
    [string]$Action = '',
    [hashtable]$Extra = @{},
    [scriptblock]$Then = $null,
    [string]$ErrorKey = 'refreshFailed'
) {
    if (Test-BackgroundJobBusy) {
        if (-not $Action) {
            $script:pendingRefresh = @{ ListOnly = [bool]$ListOnly; ForceSearch = [bool]$ForceSearch; Then = $Then }
        }
        return
    }
    $previous = $script:lastDeviceSerial
    if ($script:deviceCombo.SelectedItem) {
        $previous = [string]$script:deviceCombo.SelectedItem.Serial
        $script:lastDeviceIdentity = [string]$script:deviceCombo.SelectedItem.Identity
    }
    $arguments = @{
        Action = $Action
        ListOnly = [bool]$ListOnly
        ForceSearch = [bool]$ForceSearch
        ScanLan = ([bool]$ScanLan -and -not $ListOnly)
        Previous = $previous
        Identity = $script:lastDeviceIdentity
        SavedAddress = $script:addressBox.Text.Trim()
        Declined = [string[]]@($script:declinedLanEndpoints.Keys)
        Keepalive5555 = [bool]($script:keepalive5555Check -and $script:keepalive5555Check.Checked)
        CanKeepalive = ($script:sessions.Count -eq 0)
        KeepaliveDone = [string[]]@($script:keepaliveDone.Keys)
    }
    foreach ($key in $Extra.Keys) { $arguments[$key] = $Extra[$key] }
    [void](Start-BackgroundJob 'devices' $script:deviceJobBody $arguments `
        { param($result, $state) Complete-DeviceRefresh $result $state } `
        { param($message, $state) Add-Log (Get-Text $state.ErrorKey @($message)) } `
        @{ Then = $Then; ErrorKey = $ErrorKey })
}

function Complete-DeviceRefresh($result, $state) {
    $outcome = @($result | Where-Object { $_ -and $_.PSObject.Properties['Listed'] }) | Select-Object -Last 1
    if (-not $outcome) { return }
    if ($outcome.Action -eq 'pair' -and $outcome.Paired) {
        $script:pairCodeBox.Clear()
        $script:addressBox.Clear()
    }
    if ($outcome.Action -eq 'usbwifi' -and $outcome.Address) {
        $script:addressBox.Text = $outcome.Address
        $script:lastDeviceSerial = $outcome.Address
    }
    if (-not $outcome.Listed) { return }
    foreach ($id in @($outcome.KeepaliveIdentities)) {
        if ($id) { $script:keepaliveDone[$id] = $true }
    }
    Update-DeviceList @($outcome.Devices)
    Update-BottomStatusBar
    Save-Settings
    $candidates = [string[]]@($outcome.LanCandidates)
    if ($candidates.Count -gt 0) { Confirm-LanCandidates $candidates }
    if ($state.Then) { & $state.Then }
}

# GUI thread: show discovered devices, keeping the same physical phone selected.
function Update-DeviceList([object[]]$devices) {
    $devices = @($devices | Where-Object { $null -ne $_ })
    $previous = $script:lastDeviceSerial
    if ($script:deviceCombo.SelectedItem) {
        $previous = [string]$script:deviceCombo.SelectedItem.Serial
        $script:lastDeviceIdentity = [string]$script:deviceCombo.SelectedItem.Identity
    }
    $items = @()
    # A phone can have USB, mDNS and IP connections at the same time.
    foreach ($group in @($devices | Group-Object Identity)) {
        $device = Select-PreferredAdbDevice $group.Group $previous
        $serial = $device.Serial
        $details = $device.Details
        $model = Get-Text 'androidDevice'
        if ($details -match '\bmodel:(\S+)') {
            $model = $Matches[1].Replace('_', ' ')
        }
        $transport = if ($device.IsUsb) { Get-Text 'usb' } else { Get-Text 'wifi' }
        $items += [pscustomobject]@{
            Serial = $serial
            Identity = $device.Identity
            Label = "$model  [$transport]  $serial"
        }
    }

    $script:deviceCombo.Items.Clear()
    foreach ($item in $items) {
        [void]$script:deviceCombo.Items.Add($item)
    }
    if ($items.Count -gt 0) {
        $index = -1
        if ($previous) {
            for ($i = 0; $i -lt $items.Count; $i++) {
                if ($items[$i].Serial -eq $previous -or
                    ($script:lastDeviceIdentity -and $items[$i].Identity -eq $script:lastDeviceIdentity)) { $index = $i; break }
            }
        }
        if ($index -lt 0 -and -not $previous) { $index = 0 }
        $script:deviceCombo.SelectedIndex = $index
        if ($index -ge 0) {
            $script:lastDeviceSerial = [string]$items[$index].Serial
            $script:lastDeviceIdentity = [string]$items[$index].Identity
        }
    }
    Add-Log (Get-Text 'foundDevices' @($items.Count))
}

# LAN scan results may be unrelated devices (TV boxes, other phones); never
# adb-connect to them without explicit consent.
function Confirm-LanCandidates([string[]]$endpoints) {
    $answer = [System.Windows.Forms.MessageBox]::Show(
        (Get-Text 'lanConfirmPrompt' @($endpoints.Count, ($endpoints -join "`r`n"))),
        (Get-Text 'lanConfirmTitle'),
        [System.Windows.Forms.MessageBoxButtons]::YesNo,
        [System.Windows.Forms.MessageBoxIcon]::Question)
    if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
        Refresh-Devices -ListOnly -Action 'connect' -Extra @{ Endpoints = $endpoints } -ErrorKey 'connectFailed'
    } else {
        foreach ($endpoint in $endpoints) { $script:declinedLanEndpoints[$endpoint] = $true }
        Add-Log (Get-Text 'lanDeclined')
    }
}


function Connect-WirelessAddress {
    $address = $script:addressBox.Text.Trim()
    if (-not (Test-WirelessEndpoint $address)) {
        Add-Log (Get-Text 'connectFailed' @((Get-Text 'addressExample')))
        return
    }
    Refresh-Devices -ListOnly -Action 'connect' -Extra @{ Endpoints = @($address) } -ErrorKey 'connectFailed'
}

function Pair-WirelessAddress {
    $address = $script:addressBox.Text.Trim()
    $code = $script:pairCodeBox.Text.Trim()
    if (-not $address -or -not $code) {
        Add-Log (Get-Text 'pairFailed' @((Get-Text 'pairRequired')))
        return
    }
    # The pairing port is not a connection port: do not reuse it as the saved
    # address for discovery.
    Refresh-Devices -ForceSearch -Action 'pair' -ErrorKey 'pairFailed' -Extra @{
        PairAddress = $address; PairCode = $code; SavedAddress = ''
    }
}

function Enable-WirelessFromUsb {
    try {
        $serial = Get-SelectedSerial
        if ($serial -match ':|_adb') {
            throw (Get-Text 'selectUsb')
        }
        Refresh-Devices -ListOnly -Action 'usbwifi' -Extra @{ UsbSerial = $serial } -ErrorKey 'usbWifiFailed'
    } catch {
        Add-Log (Get-Text 'usbWifiFailed' @($_.Exception.Message))
    }
}

function Invoke-AutoStart {
    $auto = $script:autoStart
    $script:autoStart = $null
    if (-not $auto -or $auto.Mode -notin @('mirror', 'desktop', 'app')) { return }
    $script:modeCombo.SelectedIndex = [Array]::IndexOf(@('mirror', 'desktop', 'app'), $auto.Mode)
    if ($script:deviceCombo.SelectedItem -and ($auto.HadPreferred -or $script:deviceCombo.Items.Count -eq 1)) {
        Start-ShareSession
    } else {
        Add-Log (Get-Text 'autoStartOneDevice')
    }
}

function Set-ComboSelection($combo, [string]$value) {
    if (-not $value) { return }
    for ($i = 0; $i -lt $combo.Items.Count; $i++) {
        if ([string]$combo.Items[$i] -eq $value) {
            $combo.SelectedIndex = $i
            return
        }
    }
}

function Save-InputDiagnostics {
    try {
        $serial = Get-SelectedSerial
        $directory = Join-Path $script:root 'data\diagnostics'
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
        $path = Join-Path $directory (('input-{0}.txt' -f (Get-Date -Format 'yyyyMMdd-HHmmss-fff')))
        $sections = @("Android Screen Share $($script:currentVersion)", "Captured: $(Get-Date -Format o)")
        foreach ($service in @('input', 'display', 'window', 'desktopmode')) {
            $sections += "`r`n=== dumpsys $service ==="
            $sections += Invoke-DiscoveryAdb @('-s', $serial, 'shell', 'dumpsys', $service) 6000
        }
        [IO.File]::WriteAllText($path, ($sections -join "`r`n"), [Text.UTF8Encoding]::new($false))
        Add-Log (Get-Text 'inputDiagnosticsSaved' @($path))
    } catch { Add-Log (Get-Text 'inputDiagnosticsFailed' @($_.Exception.Message)) }
}

function Load-Settings {
    if (-not (Test-Path -LiteralPath $script:settingsPath -PathType Leaf)) { return }
    try {
        $settings = ([IO.File]::ReadAllText($script:settingsPath, [Text.Encoding]::UTF8) | ConvertFrom-Json)
        $propertyNames = @($settings.PSObject.Properties.Name)
        if ('deviceSerial' -in $propertyNames) { $script:lastDeviceSerial = [string]$settings.deviceSerial }
        if ('deviceIdentity' -in $propertyNames) { $script:lastDeviceIdentity = [string]$settings.deviceIdentity }
        if ('address' -in $propertyNames -and [string]$settings.address -match '^\d{1,3}(?:\.\d{1,3}){3}:\d+$') {
            $script:addressBox.Text = [string]$settings.address
        }
        if ('mode' -in $propertyNames -and $settings.mode -in @('mirror', 'desktop', 'app')) {
            $script:modeCombo.SelectedIndex = [Array]::IndexOf(@('mirror', 'desktop', 'app'), [string]$settings.mode)
        }
        if ('appPackage' -in $propertyNames) { Set-IndependentAppSelection ([string]$settings.appPackage) }
        if ('appLandscape' -in $propertyNames -and $settings.appLandscape -eq $true) { $script:appOrientationCombo.SelectedIndex = 1 }
        if ('appScreenOff' -in $propertyNames) { $script:appScreenOffCheck.Checked = $settings.appScreenOff -eq $true }
        if ('appSpacePlayback' -in $propertyNames) { $script:spacePlaybackCheck.Checked = $settings.appSpacePlayback -eq $true }
        if ('resolution' -in $propertyNames) { Set-ComboSelection $script:resolutionCombo ([string]$settings.resolution) }
        if ('videoCodec' -in $propertyNames -and $settings.videoCodec -in @('h265', 'h264')) {
            $script:videoCodecCombo.SelectedIndex = [Array]::IndexOf(@('h265', 'h264'), [string]$settings.videoCodec)
        }
        if ('fps' -in $propertyNames) { Set-ComboSelection $script:fpsCombo ([string]$settings.fps) }
        if ('bitrate' -in $propertyNames) { Set-ComboSelection $script:bitrateCombo ([string]$settings.bitrate) }
        if ('audio' -in $propertyNames) { $script:audioCheck.Checked = [bool]$settings.audio }
        if ('audioCodec' -in $propertyNames -and $settings.audioCodec -in @('opus', 'aac')) {
            $script:audioCodecCombo.SelectedIndex = [Array]::IndexOf(@('opus', 'aac'), [string]$settings.audioCodec)
        }
        if ('uhidKeyboard' -in $propertyNames) { $script:uhidKeyboardCheck.Checked = [bool]$settings.uhidKeyboard }
        if ('screenOff' -in $propertyNames) { $script:screenOffCheck.Checked = [bool]$settings.screenOff }
        if ('enableDiagnostics' -in $propertyNames) { $script:diagnosticsCheck.Checked = $settings.enableDiagnostics -eq $true }
        if ('wirelessKeepalive5555' -in $propertyNames) { $script:keepalive5555Check.Checked = [bool]$settings.wirelessKeepalive5555 }
        if ('enableCompanion' -in $propertyNames) { $script:companionCheck.Checked = [bool]$settings.enableCompanion }
        $script:audioCodecCombo.Enabled = $script:audioCheck.Checked
    } catch {
        Add-Log (Get-Text 'settingsLoadFailed' @($_.Exception.Message))
    }
}

function Save-Settings {
    if ($script:loadingSettings) { return }
    try {
        if ($script:deviceCombo.SelectedItem) {
            $script:lastDeviceSerial = [string]$script:deviceCombo.SelectedItem.Serial
            $script:lastDeviceIdentity = [string]$script:deviceCombo.SelectedItem.Identity
        }
        $settings = [ordered]@{
            deviceSerial = $script:lastDeviceSerial
            deviceIdentity = $script:lastDeviceIdentity
            address = $script:addressBox.Text.Trim()
            mode = Get-SelectedShareMode
            appPackage = if ($script:appCombo.SelectedItem) { [string]$script:appCombo.SelectedItem.Package } else { '' }
            appLandscape = $script:appOrientationCombo.SelectedIndex -eq 1
            appScreenOff = [bool]$script:appScreenOffCheck.Checked
            appSpacePlayback = [bool]$script:spacePlaybackCheck.Checked
            resolution = [string]$script:resolutionCombo.SelectedItem
            videoCodec = @('h265', 'h264')[$script:videoCodecCombo.SelectedIndex]
            fps = [string]$script:fpsCombo.SelectedItem
            bitrate = [string]$script:bitrateCombo.SelectedItem
            audio = [bool]$script:audioCheck.Checked
            audioCodec = @('opus', 'aac')[$script:audioCodecCombo.SelectedIndex]
            uhidKeyboard = [bool]$script:uhidKeyboardCheck.Checked
            screenOff = [bool]$script:screenOffCheck.Checked
            enableDiagnostics = [bool]$script:diagnosticsCheck.Checked
            wirelessKeepalive5555 = [bool]$script:keepalive5555Check.Checked
            enableCompanion = [bool]$script:companionCheck.Checked
        }
        $json = $settings | ConvertTo-Json -Depth 6
        Write-TextAtomic $script:settingsPath $json
    } catch {
        Add-Log (Get-Text 'settingsSaveFailed' @($_.Exception.Message))
    }
}

function Check-ForUpdate {
    $previousCursor = $form.Cursor
    try {
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        $updateButton.Enabled = $false
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $cacheBuster = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $versionUrl = "https://raw.githubusercontent.com/OrangeYi/android-screen-share/main/VERSION?t=$cacheBuster"
        $versionResponse = Invoke-WebRequest -UseBasicParsing -Uri $versionUrl
        $remoteVersionText = if ($versionResponse.Content -is [byte[]]) {
            [Text.Encoding]::UTF8.GetString($versionResponse.Content).Trim()
        } else {
            ([string]$versionResponse.Content).Trim()
        }
        $currentVersion = [Version]$script:currentVersion
        $remoteVersion = [Version]$remoteVersionText
        if ($remoteVersion -le $currentVersion) {
            [System.Windows.Forms.MessageBox]::Show(
                (Get-Text 'latestVersion' @($script:currentVersion)),
                (Get-Text 'appTitle')) | Out-Null
            return
        }
        if (-not (Test-Path -LiteralPath $script:updateScript -PathType Leaf)) {
            throw (Get-Text 'updaterMissing')
        }
        $answer = [System.Windows.Forms.MessageBox]::Show(
            (Get-Text 'updatePrompt' @($script:currentVersion, $remoteVersionText)),
            (Get-Text 'updateAvailable'),
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Information)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        Save-Settings
        $arguments = '-NoProfile -ExecutionPolicy Bypass -Sta -File "{0}" -InstallRoot "{1}" -NoConfirm -Force -Restart -WaitForProcessId {2}' -f `
            $script:updateScript, $script:root, $PID
        Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -WorkingDirectory $script:root -WindowStyle Hidden
        $form.Close()
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            (Get-Text 'updateFailed' @($_.Exception.Message)),
            (Get-Text 'updateFailedTitle'),
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } finally {
        if (-not $form.IsDisposed) {
            $form.Cursor = $previousCursor
            $updateButton.Enabled = $true
        }
    }
}

function New-FlowLabel([string]$text, [switch]$muted) {
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $text
    $label.AutoSize = $true
    $label.Anchor = 'Left'
    $label.Margin = New-Object System.Windows.Forms.Padding(8, 6, 4, 4)
    if ($muted) { $label.ForeColor = [Drawing.Color]::DimGray }
    return $label
}

function New-FlowButton([string]$text, [scriptblock]$onClick, [int]$minWidth = 84, [int]$height = 30) {
    $button = New-Object System.Windows.Forms.Button
    $button.Text = $text
    $button.AutoSize = $true
    $button.AutoSizeMode = 'GrowAndShrink'
    $button.MinimumSize = New-Object Drawing.Size($minWidth, $height)
    $button.Padding = New-Object System.Windows.Forms.Padding(10, 2, 10, 2)
    $button.Margin = New-Object System.Windows.Forms.Padding(4, 3, 6, 3)
    $button.Anchor = 'Left'
    if ($onClick) { $button.Add_Click($onClick) }
    return $button
}

function New-FlowCheckBox([string]$text, [bool]$checked = $false) {
    $check = New-Object System.Windows.Forms.CheckBox
    $check.Text = $text
    $check.AutoSize = $true
    $check.Checked = $checked
    $check.Anchor = 'Left'
    $check.Margin = New-Object System.Windows.Forms.Padding(10, 6, 6, 4)
    return $check
}

function New-FlowCombo([int]$width, [string[]]$items = @(), [int]$selectedIndex = 0) {
    $combo = New-Object System.Windows.Forms.ComboBox
    $combo.Width = $width
    $combo.DropDownStyle = 'DropDownList'
    $combo.Anchor = 'Left'
    $combo.Margin = New-Object System.Windows.Forms.Padding(2, 4, 8, 4)
    foreach ($item in $items) { [void]$combo.Items.Add($item) }
    if ($combo.Items.Count -gt 0 -and $selectedIndex -ge 0) { $combo.SelectedIndex = $selectedIndex }
    return $combo
}

function New-FlowRow {
    $row = New-Object System.Windows.Forms.FlowLayoutPanel
    $row.Size = New-Object Drawing.Size(0, 0)
    $row.FlowDirection = 'LeftToRight'
    $row.WrapContents = $false
    $row.AutoSize = $true
    $row.AutoSizeMode = 'GrowAndShrink'
    $row.Dock = 'Top'
    $row.Margin = New-Object System.Windows.Forms.Padding(0, 1, 0, 1)
    return $row
}

function New-GroupContainer([string]$title) {
    $group = New-Object System.Windows.Forms.GroupBox
    $group.Size = New-Object Drawing.Size(0, 0)
    $group.Text = $title
    $group.Dock = 'Top'
    $group.AutoSize = $true
    $group.AutoSizeMode = 'GrowAndShrink'
    $group.Padding = New-Object System.Windows.Forms.Padding(10, 4, 10, 8)
    $group.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 4)
    $layout = New-Object System.Windows.Forms.TableLayoutPanel
    $layout.Size = New-Object Drawing.Size(0, 0)
    $layout.Dock = 'Top'
    $layout.AutoSize = $true
    $layout.AutoSizeMode = 'GrowAndShrink'
    $layout.ColumnCount = 1
    [void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
    $group.Controls.Add($layout)
    return [pscustomobject]@{ Group = $group; Layout = $layout }
}

$form = New-Object System.Windows.Forms.Form
$form.Text = "$(Get-Text 'appTitle') v$($script:currentVersion)"
$form.StartPosition = 'CenterScreen'
$form.Size = New-Object Drawing.Size(880, 690)
$form.MinimumSize = New-Object Drawing.Size(780, 540)
$form.Font = New-Object Drawing.Font('Segoe UI', 9)

$rootLayout = New-Object System.Windows.Forms.TableLayoutPanel
$rootLayout.Dock = 'Fill'
$rootLayout.Padding = New-Object System.Windows.Forms.Padding(14, 12, 14, 12)
$rootLayout.ColumnCount = 1
$rootLayout.RowCount = 5
[void]$rootLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$form.Controls.Add($rootLayout)

# Row 0: Device selector bar
$deviceBar = New-Object System.Windows.Forms.TableLayoutPanel
$deviceBar.Size = New-Object Drawing.Size(0, 0)
$deviceBar.Dock = 'Top'
$deviceBar.AutoSize = $true
$deviceBar.AutoSizeMode = 'GrowAndShrink'
$deviceBar.ColumnCount = 3
$deviceBar.RowCount = 1
$deviceBar.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 4)
[void]$deviceBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$deviceBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$deviceBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$deviceBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$deviceLabel = New-FlowLabel (Get-Text 'device')
$deviceLabel.Margin = New-Object System.Windows.Forms.Padding(0, 7, 8, 4)
$deviceBar.Controls.Add($deviceLabel, 0, 0)
$script:deviceCombo = New-Object System.Windows.Forms.ComboBox
$script:deviceCombo.Dock = 'Fill'
$script:deviceCombo.DropDownStyle = 'DropDownList'
$script:deviceCombo.DisplayMember = 'Label'
$script:deviceCombo.Margin = New-Object System.Windows.Forms.Padding(0, 4, 8, 4)
$deviceBar.Controls.Add($script:deviceCombo, 1, 0)
$script:refreshButton = New-FlowButton (Get-Text 'refresh') { Refresh-Devices -ForceSearch -ScanLan } 96 30
$script:refreshButton.Margin = New-Object System.Windows.Forms.Padding(0, 2, 0, 2)
$deviceBar.Controls.Add($script:refreshButton, 2, 0)
$rootLayout.Controls.Add($deviceBar, 0, 0)

# Row 1: Wireless ADB group
$wirelessBox = New-GroupContainer (Get-Text 'wirelessAdb')
$wirelessRow1 = New-FlowRow
$wirelessRow1.Controls.Add((New-FlowLabel (Get-Text 'ipPort')))
$script:addressBox = New-Object System.Windows.Forms.TextBox
$script:addressBox.Width = 220
$script:addressBox.Anchor = 'Left'
$script:addressBox.Margin = New-Object System.Windows.Forms.Padding(2, 5, 8, 4)
$wirelessRow1.Controls.Add($script:addressBox)
$wirelessRow1.Controls.Add((New-FlowLabel (Get-Text 'pairCode')))
$script:pairCodeBox = New-Object System.Windows.Forms.TextBox
$script:pairCodeBox.Width = 105
$script:pairCodeBox.Anchor = 'Left'
$script:pairCodeBox.Margin = New-Object System.Windows.Forms.Padding(2, 5, 8, 4)
$wirelessRow1.Controls.Add($script:pairCodeBox)
$pairButton = New-FlowButton (Get-Text 'pair') { Pair-WirelessAddress } 76 28
$connectButton = New-FlowButton (Get-Text 'connect') { Connect-WirelessAddress } 76 28
$wirelessRow1.Controls.Add($pairButton)
$wirelessRow1.Controls.Add($connectButton)
[void]$wirelessBox.Layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$wirelessBox.Layout.Controls.Add($wirelessRow1, 0, 0)

$wirelessRow2 = New-FlowRow
$usbWifiButton = New-FlowButton (Get-Text 'enableWifiUsb') { Enable-WirelessFromUsb } 180 30
$qrPairButton = New-FlowButton (Get-Text 'qrPairButton') { Show-WirelessQrPairDialog } 108 30
$script:keepalive5555Check = New-FlowCheckBox (Get-Text 'wirelessKeepalive5555') $true
$script:keepalive5555Check.Add_CheckedChanged({
    if (-not $script:loadingSettings) { Save-Settings }
})
$wirelessRow2.Controls.Add($usbWifiButton)
$wirelessRow2.Controls.Add($qrPairButton)
$wirelessRow2.Controls.Add($script:keepalive5555Check)
[void]$wirelessBox.Layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$wirelessBox.Layout.Controls.Add($wirelessRow2, 0, 1)

$wirelessRow3 = New-FlowRow
$hintLabel = New-FlowLabel (Get-Text 'wirelessHint') -muted
$hintLabel.Margin = New-Object System.Windows.Forms.Padding(4, 2, 4, 2)
$wirelessRow3.Controls.Add($hintLabel)
[void]$wirelessBox.Layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$wirelessBox.Layout.Controls.Add($wirelessRow3, 0, 2)
$rootLayout.Controls.Add($wirelessBox.Group, 0, 1)

# Row 2: Sharing settings group
$shareBox = New-GroupContainer (Get-Text 'sharing')

$shareRow1 = New-FlowRow
$shareRow1.Controls.Add((New-FlowLabel (Get-Text 'mode')))
$script:modeCombo = New-FlowCombo 195 @((Get-Text 'phoneMirror'), (Get-Text 'desktopMode'), (Get-Text 'independentAppMode')) 0
$shareRow1.Controls.Add($script:modeCombo)
$shareRow1.Controls.Add((New-FlowLabel (Get-Text 'quality')))
$script:resolutionCombo = New-FlowCombo 82 @('720p', '1080p', '1440p') 1
$shareRow1.Controls.Add($script:resolutionCombo)
$shareRow1.Controls.Add((New-FlowLabel (Get-Text 'videoCodec')))
$script:videoCodecCombo = New-FlowCombo 82 @('H.265', 'H.264') 0
$shareRow1.Controls.Add($script:videoCodecCombo)
$shareRow1.Controls.Add((New-FlowLabel (Get-Text 'fps')))
$script:fpsCombo = New-FlowCombo 68 @('30', '60') 1
$shareRow1.Controls.Add($script:fpsCombo)
[void]$shareBox.Layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$shareBox.Layout.Controls.Add($shareRow1, 0, 0)

$shareRow2 = New-FlowRow
$shareRow2.Controls.Add((New-FlowLabel (Get-Text 'bitrate')))
$script:bitrateCombo = New-FlowCombo 76 @('4M', '8M', '16M', '24M') 2
$shareRow2.Controls.Add($script:bitrateCombo)
$script:audioCheck = New-FlowCheckBox (Get-Text 'forwardAudio') $true
$script:audioCheck.Add_CheckedChanged({
    $script:audioCodecCombo.Enabled = $script:audioCheck.Checked
})
$shareRow2.Controls.Add($script:audioCheck)
$script:audioCodecCombo = New-FlowCombo 78 @('Opus', 'AAC') 0
$shareRow2.Controls.Add($script:audioCodecCombo)
$script:uhidKeyboardCheck = New-FlowCheckBox (Get-Text 'uhidKeyboard') $true
$shareRow2.Controls.Add($script:uhidKeyboardCheck)
$script:appScreenOffCheck = New-FlowCheckBox (Get-Text 'appScreenOff') $true
$shareRow2.Controls.Add($script:appScreenOffCheck)
[void]$shareBox.Layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$shareBox.Layout.Controls.Add($shareRow2, 0, 1)

$shareRow3 = New-FlowRow
$script:screenOffCheck = New-FlowCheckBox (Get-Text 'turnScreenOff') $false
$script:desktopNote = New-FlowLabel (Get-Text 'desktopNote') -muted
$appLabel = New-FlowLabel (Get-Text 'appPickerLabel')
$script:appCombo = New-FlowCombo 220 @() -1
$script:appCombo.DropDownWidth = 450
$script:appCombo.DisplayMember = 'Label'
[void]$script:appCombo.Items.Add([pscustomobject]@{ Package='com.phoenix.read'; Label=(Get-Text 'appHongguo') })
[void]$script:appCombo.Items.Add([pscustomobject]@{ Package='com.android.settings'; Label=(Get-Text 'appAndroidSettings') })
$script:appCombo.SelectedIndex = 0
$script:appListButton = New-FlowButton (Get-Text 'appListButton') { Start-IndependentAppList } 110 28
$script:appOrientationCombo = New-FlowCombo 78 @((Get-Text 'appPortrait'), (Get-Text 'appLandscape')) 0
$script:spacePlaybackCheck = New-FlowCheckBox (Get-Text 'appSpacePlayback') $true
$script:spacePlaybackCheck.Add_CheckedChanged({
    if (-not $script:loadingSettings) { Update-HongguoShortcuts; Save-Settings }
})
$script:appControls = @($appLabel, $script:appCombo, $script:appListButton, $script:appOrientationCombo, $script:appScreenOffCheck, $script:spacePlaybackCheck)
$shareRow3.Controls.Add($script:screenOffCheck)
$shareRow3.Controls.Add($script:desktopNote)
foreach ($control in @($appLabel, $script:appCombo, $script:appListButton, $script:appOrientationCombo, $script:spacePlaybackCheck)) {
    $shareRow3.Controls.Add($control)
}
[void]$shareBox.Layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$shareBox.Layout.Controls.Add($shareRow3, 0, 2)

$shareRow4 = New-FlowRow
$shareRow4.Margin = New-Object System.Windows.Forms.Padding(4, 6, 0, 2)
$startButton = New-FlowButton (Get-Text 'startSharing') { Start-ShareSession } 140 34
$stopButton = New-FlowButton (Get-Text 'stopSelectedMode') { Stop-ShareSession (Get-SelectedShareMode) } 140 34
$diagnosticsButton = New-FlowButton (Get-Text 'inputDiagnostics') { Save-InputDiagnostics } 150 34
$shareRow4.Controls.Add($startButton)
$shareRow4.Controls.Add($stopButton)
$shareRow4.Controls.Add($diagnosticsButton)
[void]$shareBox.Layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$shareBox.Layout.Controls.Add($shareRow4, 0, 3)
$rootLayout.Controls.Add($shareBox.Group, 0, 2)

# Row 3: Status bar
$statusBar = New-Object System.Windows.Forms.TableLayoutPanel
$statusBar.Size = New-Object Drawing.Size(0, 0)
$statusBar.Dock = 'Top'
$statusBar.AutoSize = $true
$statusBar.AutoSizeMode = 'GrowAndShrink'
$statusBar.ColumnCount = 4
$statusBar.RowCount = 1
$statusBar.Margin = New-Object System.Windows.Forms.Padding(0, 4, 0, 4)
[void]$statusBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$statusBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
[void]$statusBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$statusBar.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::AutoSize)))
[void]$statusBar.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
$statusLabel = New-FlowLabel (Get-Text 'status')
$statusLabel.Margin = New-Object System.Windows.Forms.Padding(2, 7, 10, 4)
$statusBar.Controls.Add($statusLabel, 0, 0)
$statusOptionsRow = New-FlowRow
$script:diagnosticsCheck = New-FlowCheckBox (Get-Text 'enableDiagnostics') $false
$script:diagnosticsCheck.Add_CheckedChanged({
    if ($script:loadingSettings) { return }
    if ($script:diagnosticsCheck.Checked) {
        if ($script:sessions.Count -gt 0) { Add-Log (Get-Text 'diagnosticEnabled') }
    } else {
        foreach ($session in @($script:sessions.Values)) { Stop-SessionDiagnostics $session }
        if ($script:sessions.Count -gt 0) { Add-Log (Get-Text 'diagnosticDisabled') }
    }
    Save-Settings
})
$script:companionCheck = New-FlowCheckBox (Get-Text 'enableCompanion') $true
$script:companionCheck.Add_CheckedChanged({
    if (-not $script:loadingSettings) { Save-Settings }
})
$statusOptionsRow.Controls.Add($script:diagnosticsCheck)
$statusOptionsRow.Controls.Add($script:companionCheck)
$statusBar.Controls.Add($statusOptionsRow, 1, 0)
$logDirectoryButton = New-FlowButton (Get-Text 'openRunLogs') {
    $directory = Join-Path $script:root 'data\logs'
    [void](New-Item -ItemType Directory -Path $directory -Force)
    Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $directory + '"')
} 110 30
$updateButton = New-FlowButton (Get-Text 'checkUpdate') { Check-ForUpdate } 100 30
$updateButton.Margin = New-Object System.Windows.Forms.Padding(4, 3, 0, 3)
$statusBar.Controls.Add($logDirectoryButton, 2, 0)
$statusBar.Controls.Add($updateButton, 3, 0)
$rootLayout.Controls.Add($statusBar, 0, 3)

# Row 4: Log box (fills remaining space)
$script:logBox = New-Object System.Windows.Forms.TextBox
$script:logBox.Dock = 'Fill'
$script:logBox.Multiline = $true
$script:logBox.ReadOnly = $true
$script:logBox.ScrollBars = 'Vertical'
$rootLayout.Controls.Add($script:logBox, 0, 4)

$statusStrip = New-Object System.Windows.Forms.StatusStrip
$statusStrip.SizingGrip = $false
$statusStrip.Dock = 'Bottom'
$script:statusStripLabel = New-Object System.Windows.Forms.ToolStripStatusLabel
$script:statusStripLabel.Spring = $true
$script:statusStripLabel.TextAlign = 'MiddleLeft'
$script:statusStripLabel.Text = Get-Text 'statusIdle'
[void]$statusStrip.Items.Add($script:statusStripLabel)
$form.Controls.Add($statusStrip)
# Ensure Fill docks above Bottom StatusStrip rather than overlapping behind it.
$rootLayout.BringToFront()

function Stop-BatteryPoll {
    if ($script:batteryPoll) {
        $script:batteryPoll.Dispose()
        $script:batteryPoll = $null
    }
}

function Update-BatteryPoll {
    $serial = ''
    foreach ($session in @($script:sessions.Values)) {
        if (-not $session.Process.HasExited) { $serial = [string]$session.Serial; break }
    }
    if (-not $serial -and $script:deviceCombo.SelectedItem) {
        $serial = [string]$script:deviceCombo.SelectedItem.Serial
    }
    if (-not $serial) {
        Stop-BatteryPoll
        $script:batterySerial = ''
        $script:batteryInfo = $null
        return
    }
    if ($serial -cne $script:batterySerial) {
        Stop-BatteryPoll
        $script:batterySerial = $serial
        $script:batteryInfo = $null
        $script:batteryPollAt = [DateTime]::MinValue
    }
    if ($script:batteryPoll) {
        $poll = $script:batteryPoll
        if (-not $poll.OutputComplete -or -not $poll.Process.HasExited) {
            if (((Get-Date) - $script:batteryPollAt).TotalSeconds -ge 3) { Stop-BatteryPoll }
            return
        }
        $lines = @()
        $line = ''
        $exitCode = $poll.Process.ExitCode
        while ($poll.TryReadLine([ref]$line)) { $lines += $line }
        Stop-BatteryPoll
        if ($exitCode -eq 0) {
            $parsed = ConvertFrom-BatteryDump ($lines -join "`n")
            if ($parsed) { $script:batteryInfo = $parsed }
        }
        return
    }
    if (((Get-Date) - $script:batteryPollAt).TotalSeconds -lt 30) { return }
    $script:batteryPollAt = Get-Date
    try {
        $script:batteryPoll = [AndroidScreenShare.CapturedProcess]::new(
            $script:adbPath, [string[]]@('-s', $serial, 'shell', 'dumpsys', 'battery'), $script:scrcpyDir)
    } catch { Stop-BatteryPoll }
}

function Update-BottomStatusBar {
    if (-not $script:statusStripLabel) { return }
    $parts = @()
    $activeSessions = @($script:sessions.Values | Where-Object { -not $_.Process.HasExited })
    if ($activeSessions.Count -gt 0) {
        $sessionTexts = foreach ($session in $activeSessions) {
            $modeText = switch ($session.Mode) {
                'desktop' { Get-Text 'desktopMode' }
                'app' { Get-Text 'independentAppMode' }
                default { Get-Text 'phoneMirror' }
            }
            $transport = if ($session.IsUsb) { Get-Text 'usb' } else { Get-Text 'wifi' }
            $fpsText = if ($null -ne $session.ActualFps -and ((Get-Date) - $session.LastFpsAt).TotalSeconds -le 10) {
                "$($session.ActualFps) fps"
            } else { '-- fps' }
            Get-Text 'statusSharing' @($modeText, $transport, $fpsText)
        }
        $parts += ($sessionTexts -join ' | ')
    } elseif ($script:deviceCombo.SelectedItem) {
        $parts += Get-Text 'statusReady' @($script:deviceCombo.SelectedItem.Label)
    } else {
        $parts += Get-Text 'statusIdle'
    }
    if ($script:batteryInfo) {
        $batteryKey = if ($script:batteryInfo.Charging) { 'statusBatteryCharging' } else { 'statusBattery' }
        $parts += Get-Text $batteryKey @($script:batteryInfo.Level)
    }
    $text = $parts -join '  ·  '
    if ($script:statusStripLabel.Text -cne $text) { $script:statusStripLabel.Text = $text }
}

$script:busyControls = @($script:refreshButton, $pairButton, $connectButton, $usbWifiButton, $qrPairButton, $startButton)

Load-Settings
$script:loadingSettings = $false
$script:hotkeys = New-Object AndroidScreenShare.ShareHotkeys
$script:hotkeys.Add_PlayerKeyPressed({
    if (-not $script:playerHotkeys) { return }
    $action = $script:playerHotkeys.TakePress()
    if ($action -in @('toggle', 'next')) { Send-HongguoPlayback $action }
    elseif ($action -and $script:sessions.ContainsKey('app')) { Send-ShareGesture $action $script:sessions.app }
})
Update-IndependentAppControls
$script:modeCombo.Add_SelectedIndexChanged({ Update-IndependentAppControls })
$script:deviceCombo.Add_SelectedIndexChanged({
    $script:batteryPollAt = [DateTime]::MinValue
    Update-BottomStatusBar
})

$pollTimer = New-Object System.Windows.Forms.Timer
$pollTimer.Interval = 200
$pollTimer.Add_Tick({
    if ($script:inTimerTick) { return }
    $script:inTimerTick = $true
    try {
        Update-BackgroundJob
        Complete-IndependentAppList
        Complete-HongguoPlayback
        $command = ''
        while ($script:hotkeys.TryRead([ref]$command)) { Send-ShareGesture $command }
        foreach ($mode in @($script:sessions.Keys)) {
            $session = $script:sessions[$mode]
            Update-ShareProcessLog $session
            if ($session.Process.HasExited) {
                Add-Log (Get-Text 'scrcpyExited' @($mode, $session.Process.ExitCode))
                $reconnecting = Start-WirelessReconnect $session
                Stop-ShareSession $mode $false -cancelReconnect:(-not $reconnecting)
                continue
            }
            if ($script:diagnosticsCheck.Checked) {
                Complete-SessionDiagnostics $session
                Start-SessionDiagnostics $session
            }
            Update-ShareGesture $session
            if (((Get-Date) - $session.LastWindowSample).TotalSeconds -ge 1) {
                Save-SessionWindow $session
                $session.LastWindowSample = Get-Date
            }
            if ($session.CompanionActive -and $session.Listener.Pending()) {
                $client = $session.Listener.AcceptTcpClient()
                try {
                    $client.ReceiveTimeout = 2500
                    $stream = $client.GetStream()
                    $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::ASCII)
                    $command = $reader.ReadLine()
                    if ($command -eq 'STOP') {
                        $writer = New-Object IO.StreamWriter($stream, [Text.Encoding]::ASCII)
                        $writer.AutoFlush = $true
                        $writer.WriteLine('OK')
                        $writer.Dispose()
                        Stop-ShareSession $mode
                    } else {
                        $reader.Dispose()
                    }
                } catch {
                    Add-Log (Get-Text 'stopFailed' @($_.Exception.Message))
                } finally {
                    $client.Dispose()
                }
            }
        }
        Update-WirelessReconnects
        try { Update-ShareUsbConnections }
        catch { Add-Log (Get-Text 'usbPollFailed' @($_.Exception.Message)) }
        Update-BatteryPoll
        Update-BottomStatusBar
    } finally {
        $script:inTimerTick = $false
    }
})

$form.Add_Shown({
    $hadPreferredDevice = [bool]$script:lastDeviceSerial
    if ($AutoStartMode -in @('mirror', 'desktop', 'app')) {
        $script:autoStart = @{ Mode = $AutoStartMode; HadPreferred = $hadPreferredDevice }
        Refresh-Devices -Then { Invoke-AutoStart }
    } else {
        Refresh-Devices
    }
    $pollTimer.Start()
})

$form.Add_FormClosing({
    $pollTimer.Stop()
    $script:reconnects.Clear()
    Stop-BackgroundJob
    Stop-BatteryPoll
    if ($script:usbPoll) { $script:usbPoll.Dispose() }
    Stop-IndependentAppList
    Stop-HongguoShortcuts
    $script:hotkeys.Dispose()
    $script:hotkeys = $null
    foreach ($session in @($script:sessions.Values)) { Save-SessionWindow $session }
    Save-Settings
    foreach ($mode in @($script:sessions.Keys)) {
        Stop-ShareSession $mode
    }
})

[void]$form.ShowDialog()
