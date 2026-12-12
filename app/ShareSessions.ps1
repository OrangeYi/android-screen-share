# Session lifecycle is independent from GUI construction.
#
# Starting a session is split into GUI-thread steps (reading options, asking
# the user) and background steps (all blocking ADB/scrcpy work, see
# BackgroundJobs.ps1):
#   Start-ShareSession (GUI) -> startPrepare job -> Complete-StartPrepare (GUI,
#   may ask to install the companion) -> openSession job -> Register-ShareSession.
# Functions marked "background-safe" must not touch WinForms controls.

# Background-safe. Returns the installed companion versionCode (0 = missing).
function Get-CompanionVersion([string]$serial) {
    $installed = Invoke-Adb $serial @('shell', '--', 'pm', 'path', $script:companionPackage) -allowFailure
    if (($installed -join '') -notmatch '^package:') { return 0 }
    $packageInfo = Invoke-Adb $serial @(
        'shell', '--', 'dumpsys', 'package', $script:companionPackage) -allowFailure
    foreach ($line in $packageInfo) {
        if ($line -match '\bversionCode=(\d+)') { return [int]$Matches[1] }
    }
    return 0
}

# Background-safe. Installs/upgrades the companion when requested, then grants
# the notification permission. Returns $true when the companion is usable.
function Install-Companion([string]$serial, [bool]$install) {
    try {
        if ($install) {
            Add-Log (Get-Text 'installing')
            $result = Invoke-Adb $serial @('install', '-r', $script:companionApk) -allowFailure
            if (($result -join "`n") -match 'INSTALL_FAILED_UPDATE_INCOMPATIBLE') {
                # Version 1 used a one-off signing key. The helper stores no user data,
                # so replace that legacy package once and keep future upgrades seamless.
                Invoke-Adb $serial @('uninstall', $script:companionPackage) -allowFailure | Out-Null
                $result = Invoke-Adb $serial @('install', $script:companionApk) -allowFailure
            }
            if (($result -join "`n") -notmatch 'Success') {
                Add-Log (Get-Text 'companionUnavailable' @(
                    (Get-Text 'installFailed' @(($result -join ' ')))))
                return $false
            }
        }
        Invoke-Adb $serial @(
            'shell', '--', 'pm', 'grant', $script:companionPackage,
            'android.permission.POST_NOTIFICATIONS') -allowFailure | Out-Null
        return $true
    } catch {
        Add-Log (Get-Text 'companionUnavailable' @($_.Exception.Message))
        return $false
    }
}

# GUI thread. Decides what to do with the companion; may prompt the user.
# Returns 'grant' (installed), 'install' (install/upgrade) or 'skip'.
function Resolve-CompanionAction([int]$installedVersionCode) {
    if ($installedVersionCode -lt 0) { return 'skip' }
    if ($installedVersionCode -ge $script:companionVersionCode) { return 'grant' }
    if (-not (Test-Path -LiteralPath $script:companionApk)) {
        Add-Log (Get-Text 'companionUnavailable' @((Get-Text 'companionMissing')))
        return 'skip'
    }
    if ($installedVersionCode -eq 0) {
        $answer = [System.Windows.Forms.MessageBox]::Show(
            (Get-Text 'installPrompt'),
            (Get-Text 'installTitle'),
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question)
        if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) {
            Add-Log (Get-Text 'companionSkipped')
            return 'skip'
        }
    }
    return 'install'
}

# Background-safe.
function Get-VirtualDisplayIds([string]$serial) {
    $ids = @()
    $lines = Invoke-Adb $serial @(
        'shell', '--', 'cmd', 'display', 'get-displays', '-i', '--type', 'virtual') -allowFailure
    foreach ($line in $lines) {
        if ([string]$line -match '^\s*(\d+)\s*$') { $ids += [int]$Matches[1] }
    }

    # Android 12 and some vendor builds do not implement
    # `cmd display get-displays`. Fall back to dumpsys and select only
    # virtual displays created by scrcpy, so physical/DeX display ids are not
    # mistaken for the session we just started.
    if ($ids.Count -eq 0) {
        $dump = Invoke-Adb $serial @('shell', '--', 'dumpsys', 'display') -allowFailure
        $dumpText = $dump -join "`n"
        foreach ($match in [regex]::Matches(
            $dumpText,
            'DisplayInfo\{"scrcpy",\s*displayId\s+(\d+)')) {
            $ids += [int]$match.Groups[1].Value
        }
    }
    return @($ids | Sort-Object -Unique)
}

# Background-safe. Releases everything a session owns on both PC and phone.
function Close-ShareSessionResources([psobject]$session, [bool]$killProcess = $true, [switch]$graceful) {
    Stop-SessionDiagnostics $session
    if ($session.GestureProcess) { $session.GestureProcess.Dispose() }

    if ($killProcess -and -not $session.Process.HasExited) {
        if (-not ($graceful -and $session.Process.CloseMainWindow() -and $session.Process.WaitForExit(1500))) {
            Stop-Process -Id $session.Process.Id -Force -ErrorAction SilentlyContinue
        }
    }
    if ($session.CompanionActive) {
        try { $session.Listener.Stop() } catch {}
        $stopService = @('shell', '--', 'am', 'stopservice', '-n', $session.Component)
        $removeReverse = @('reverse', '--remove', "tcp:$($session.Port)")
        if ($graceful) {
            $device = @('-s', [AndroidScreenShare.CapturedProcess]::Quote($session.Serial))
            Invoke-DiscoveryAdb ($device + $stopService) 1200 | Out-Null
            Invoke-DiscoveryAdb ($device + $removeReverse) 1200 | Out-Null
        } else {
            Invoke-Adb $session.Serial $stopService -allowFailure | Out-Null
            Invoke-Adb $session.Serial $removeReverse -allowFailure | Out-Null
        }
    }
    $session.Capture.Dispose()
}

function Stop-ShareSession([string]$mode, [bool]$killProcess = $true, [switch]$graceful, [bool]$cancelReconnect = $true) {
    if ($cancelReconnect -and $script:reconnects.ContainsKey($mode)) {
        $script:reconnects.Remove($mode)
    }
    if (-not $script:sessions.ContainsKey($mode)) { return }
    $session = $script:sessions[$mode]
    Save-SessionWindow $session
    Update-ShareProcessLog $session
    $script:sessions.Remove($mode)
    Close-ShareSessionResources $session $killProcess -graceful:$graceful
    Update-ShareHotkeys
    Save-Settings
    Add-Log (Get-Text 'sharingStopped' @($mode))
}

function Show-StartFailure([string]$message) {
    Add-Log (Get-Text 'startFailed' @($message))
    [System.Windows.Forms.MessageBox]::Show(
        $message,
        (Get-Text 'startFailedTitle'),
        [System.Windows.Forms.MessageBoxButtons]::OK,
        [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
}

# Background job: resolve the current transport for the selected phone and
# check the app/companion, without blocking the window.
$script:startPrepareJobBody = {
    param($A)
    $device = Select-PreferredAdbDevice @(Get-DiscoveryDevices | Where-Object Identity -ceq $A.Identity) $A.PreferredSerial
    if (-not $device) { throw (Get-Text 'shareDeviceOffline') }
    if ($A.AppPackage) {
        $installed = @(Invoke-Adb $device.Serial @('shell', '--', 'pm', 'path', $A.AppPackage) -allowFailure)
        if (-not ($installed -match '^package:')) { throw (Get-Text 'appNotInstalled' @($A.AppPackage)) }
    }
    $companionVersion = -1
    if ($A.EnableCompanion) {
        if ($A.CompanionCached) {
            $companionVersion = [int]$script:companionVersionCode
        } else {
            try { $companionVersion = Get-CompanionVersion $device.Serial }
            catch { Add-Log (Get-Text 'companionUnavailable' @($_.Exception.Message)) }
        }
    }
    [pscustomobject]@{
        Serial = [string]$device.Serial
        IsUsb = [bool]$device.IsUsb
        CompanionVersion = [int]$companionVersion
        CompanionCached = [bool]($A.EnableCompanion -and $A.CompanionCached)
    }
}

# Background job: install the companion if requested, then start scrcpy and
# wait until the session is usable.
$script:openSessionJobBody = {
    param($A)
    $launch = $A.Launch.Clone()
    $ready = $false
    switch ($A.CompanionAction) {
        'install' { $ready = Install-Companion $A.Serial $true }
        'grant' { $ready = Install-Companion $A.Serial $false }
        'reuse' { $ready = $true }
    }
    $launch.CompanionReady = [bool]$ready
    Open-ShareSessionCore $launch $A.Serial $A.IsUsb $script:jobShared
}

# Background job: recover a disconnected wireless phone and reopen the session.
$script:reconnectJobBody = {
    param($A)
    $devices = @(Find-WirelessDevices $A.LastSerial $A.Identity '')
    $device = Select-PreferredAdbDevice @($devices | Where-Object Identity -ceq $A.Identity) $A.LastSerial
    if (-not $device) { throw (Get-Text 'shareDeviceOffline') }
    $launch = $A.Launch.Clone()
    Open-ShareSessionCore $launch $device.Serial $device.IsUsb $script:jobShared
}

function Start-ShareSession {
    try {
        if (Test-BackgroundJobBusy) { return }
        if (-not (Test-Path -LiteralPath $script:scrcpyPath)) {
            throw (Get-Text 'scrcpyMissing')
        }

        $mode = Get-SelectedShareMode
        if ($script:reconnects.ContainsKey($mode)) { $script:reconnects.Remove($mode) }
        if ($script:sessions.ContainsKey($mode)) {
            Add-Log (Get-Text 'alreadyRunning' @($mode))
            return
        }

        if (($mode -eq 'app' -and $script:sessions.ContainsKey('desktop')) -or
            ($mode -eq 'desktop' -and $script:sessions.ContainsKey('app'))) {
            throw (Get-Text 'appDesktopConflict')
        }

        $preferredSerial = Get-SelectedSerial
        $identity = [string]$script:deviceCombo.SelectedItem.Identity
        Save-Settings

        $appPackage = ''
        $appDisplay = $null
        if ($mode -eq 'app') { $appPackage = Get-SelectedAppPackage }

        $quality = [string]$script:resolutionCombo.SelectedItem
        $videoCodec = if ($script:videoCodecCombo.SelectedIndex -eq 1) { 'h264' } else { 'h265' }
        $audioCodec = if ($script:audioCodecCombo.SelectedIndex -eq 1) { 'aac' } else { 'opus' }
        $fps = [string]$script:fpsCombo.SelectedItem
        $bitrate = [string]$script:bitrateCombo.SelectedItem
        $placement = Get-ShareWindowPlacement $mode $false
        $videoBuffer = 150
        $audioBuffer = 150
        $scrcpyArguments = @(
            '-s', $preferredSerial,
            "--video-codec=$videoCodec",
            "--max-fps=$fps",
            "--video-bit-rate=$bitrate",
            "--video-buffer=$videoBuffer",
            "--audio-buffer=$audioBuffer",
            '--print-fps',
            "--window-x=$($placement.X)",
            "--window-y=$($placement.Y)"
        )
        if ($placement.Width -gt 0) { $scrcpyArguments += "--window-width=$($placement.Width)" }
        if ($placement.Height -gt 0) { $scrcpyArguments += "--window-height=$($placement.Height)" }
        if ($script:uhidKeyboardCheck.Checked) { $scrcpyArguments += '--keyboard=uhid' }
        if ($script:audioCheck.Checked) {
            $scrcpyArguments += @('--audio-source=output', "--audio-codec=$audioCodec")
        } else {
            $scrcpyArguments += '--no-audio'
        }

        if ($mode -ne 'mirror') {
            $desktopDims = switch ($quality) {
                '720p' { @{ Width=1280; Height=720; Spec='1280x720/160' } }
                '1440p' { @{ Width=2560; Height=1440; Spec='2560x1440/213' } }
                default { @{ Width=1920; Height=1080; Spec='1920x1080/160' } }
            }
            $displaySpec = if ($mode -eq 'app') {
                $appDisplay = Get-IndependentAppDisplay $quality ($script:appOrientationCombo.SelectedIndex -eq 1)
                $appDisplay.Spec
            } else {
                $desktopDims.Spec
            }
            $scrcpyArguments += "--new-display=$displaySpec"
            if ($mode -eq 'app') {
                $scrcpyArguments += @("--start-app=$appPackage", '--no-vd-system-decorations',
                    '--no-power-on', '--window-title=AndroidScreenShare-App')
                if ($script:appScreenOffCheck.Checked) { $scrcpyArguments += '--turn-screen-off' }
                Add-Log (Get-Text 'appStarting' @($appPackage))
            } else { $scrcpyArguments += '--window-title=AndroidScreenShare-Desktop' }
            $port = 27284
            $component = 'dev.androidscreenshare.companion/.DesktopShareService'
        } else {
            $maxSize = switch ($quality) { '720p' { '1280' } '1440p' { '2560' } default { '1920' } }
            $scrcpyArguments += @(
                "--max-size=$maxSize",
                '--window-title=AndroidScreenShare-Mirror')
            if ($script:screenOffCheck.Checked) {
                $scrcpyArguments += '--turn-screen-off'
            }
            $port = 27285
            $component = 'dev.androidscreenshare.companion/.MirrorShareService'
        }

        $launch = @{
            Mode = $mode
            Identity = $identity
            Arguments = [string[]]$scrcpyArguments
            AppPackage = $appPackage
            Fps = $fps
            Bitrate = $bitrate
            VideoBuffer = $videoBuffer
            Mini = $false
            Topmost = $false
            InputWidth = $(if ($appDisplay) { $appDisplay.Width } elseif ($mode -eq 'desktop') { $desktopDims.Width } else { 0 })
            InputHeight = $(if ($appDisplay) { $appDisplay.Height } elseif ($mode -eq 'desktop') { $desktopDims.Height } else { 0 })
            Port = $port
            Component = $component
            CompanionReady = $false
        }
        $enableCompanion = -not $script:companionCheck -or $script:companionCheck.Checked
        $companionCached = $enableCompanion -and $script:companionCache.ContainsKey($identity)
        $arguments = @{
            Identity = $identity
            PreferredSerial = $preferredSerial
            AppPackage = $appPackage
            EnableCompanion = $enableCompanion
            CompanionCached = $companionCached
        }
        [void](Start-BackgroundJob 'startPrepare' $script:startPrepareJobBody $arguments `
            { param($result, $state) Complete-StartPrepare $result $state } `
            { param($message, $state) Show-StartFailure $message } `
            @{ Launch = $launch; EnableCompanion = $enableCompanion })
    } catch {
        Show-StartFailure $_.Exception.Message
    }
}

function Complete-StartPrepare($result, $state) {
    $device = @($result | Where-Object { $_ -and $_.PSObject.Properties['CompanionVersion'] }) | Select-Object -Last 1
    if (-not $device) { Show-StartFailure (Get-Text 'shareDeviceOffline'); return }
    $companionAction = if (-not $state.EnableCompanion) { 'skip' }
        elseif ($device.CompanionCached) { 'reuse' }
        else { Resolve-CompanionAction $device.CompanionVersion }
    Open-ShareSession $state.Launch $device.Serial $device.IsUsb $companionAction @{ Kind = 'start' }
}

# GUI thread. Starts the background open; the outcome is handled by
# Complete-OpenShareSession / Fail-OpenShareSession according to $state.Kind
# ('start', 'usbSwitch' or 'usbFallback').
function Open-ShareSession([hashtable]$launch, [string]$serial, [bool]$isUsb, [string]$companionAction, [hashtable]$state) {
    $state.Launch = $launch
    $state.Mode = $launch.Mode
    $arguments = @{ Launch = $launch; Serial = $serial; IsUsb = $isUsb; CompanionAction = $companionAction }
    $started = Start-BackgroundJob 'openSession' $script:openSessionJobBody $arguments `
        { param($result, $s) Complete-OpenShareSession $result $s } `
        { param($message, $s) Fail-OpenShareSession $message $s } `
        $state
    if (-not $started) { Fail-OpenShareSession (Get-Text 'jobBusy') $state }
}

function Complete-OpenShareSession($result, [hashtable]$state) {
    $session = @($result | Where-Object { $_ -and $_.PSObject.Properties['Capture'] }) | Select-Object -Last 1
    if (-not $session) { Fail-OpenShareSession (Get-Text 'startupExit') $state; return }
    try {
        Register-ShareSession $session
    } catch {
        Fail-OpenShareSession $_.Exception.Message $state
        return
    }
    switch ($state.Kind) {
        'usbSwitch' {
            Add-Log (Get-Text 'usbSwitchCompleted' @($state.Mode))
            Refresh-Devices -ListOnly
        }
        'usbFallback' { $session.FailedUsb = $state.UsbSerial }
        'reconnect' {
            if ($script:reconnects.ContainsKey($state.Mode)) { $script:reconnects.Remove($state.Mode) }
            Add-Log (Get-Text 'reconnectSucceeded' @($state.Mode))
            Refresh-Devices -ListOnly
        }
    }
}

function Fail-OpenShareSession([string]$message, [hashtable]$state) {
    switch ($state.Kind) {
        'usbSwitch' {
            Add-Log (Get-Text 'usbSwitchFailed' @($state.Mode, $message))
            $state.Kind = 'usbFallback'
            $companion = if ($state.Launch.CompanionReady) { 'reuse' } else { 'skip' }
            Open-ShareSession $state.Launch $state.WifiSerial $false $companion $state
        }
        'usbFallback' { Add-Log (Get-Text 'startFailed' @($message)) }
        'reconnect' {
            $entry = $script:reconnects[$state.Mode]
            if (-not $entry) { return }
            if ($entry.Attempt -lt $entry.MaxAttempts) {
                $delay = 3 * $entry.Attempt
                $entry.NextTryAt = (Get-Date).AddSeconds($delay)
                Add-Log (Get-Text 'reconnectRetry' @($state.Mode, $entry.Attempt, $entry.MaxAttempts, $delay, $message))
            } else {
                $script:reconnects.Remove($state.Mode)
                Add-Log (Get-Text 'reconnectExhausted' @($state.Mode, $entry.MaxAttempts))
            }
        }
        default { Show-StartFailure $message }
    }
}

function Start-WirelessReconnect([psobject]$session) {
    if ($session.IsUsb -or $session.Process.ExitCode -eq 0) { return $false }
    $mode = $session.Mode
    $launch = $session.Launch.Clone()
    $launch.CompanionReady = $session.CompanionActive
    $script:reconnects[$mode] = [pscustomobject]@{
        Mode = $mode
        Launch = $launch
        LastSerial = $session.Serial
        Identity = $launch.Identity
        Attempt = 0
        MaxAttempts = 3
        NextTryAt = (Get-Date).AddSeconds(2)
    }
    Add-Log (Get-Text 'reconnectScheduled' @($mode, 2, 3))
    return $true
}

function Update-WirelessReconnects {
    if ($script:reconnects.Count -eq 0 -or (Test-BackgroundJobBusy)) { return }
    $now = Get-Date
    foreach ($mode in @($script:reconnects.Keys)) {
        $entry = $script:reconnects[$mode]
        if ($script:sessions.ContainsKey($mode)) { $script:reconnects.Remove($mode); continue }
        if ($entry.NextTryAt -gt $now) { continue }
        $entry.Attempt++
        Add-Log (Get-Text 'reconnectAttempt' @($mode, $entry.Attempt, $entry.MaxAttempts))
        $arguments = @{ Launch = $entry.Launch; LastSerial = $entry.LastSerial; Identity = $entry.Identity }
        $state = @{ Kind = 'reconnect'; Mode = $mode; Launch = $entry.Launch }
        [void](Start-BackgroundJob 'reconnect' $script:reconnectJobBody $arguments `
            { param($result, $s) Complete-OpenShareSession $result $s } `
            { param($message, $s) Fail-OpenShareSession $message $s } `
            $state)
        break
    }
}

# GUI thread. Makes a started session visible to the timer, hotkeys and UI.
function Register-ShareSession([psobject]$session) {
    $mode = $session.Mode
    if ($script:sessions.ContainsKey($mode)) {
        Close-ShareSessionResources $session $true
        throw (Get-Text 'alreadyRunning' @($mode))
    }
    if ($session.Process.HasExited) {
        Update-ShareProcessLog $session
        Close-ShareSessionResources $session $false
        throw (Get-Text 'startupExit')
    }
    $script:sessions[$mode] = $session
    if ($session.Launch.Identity) {
        if ($session.CompanionActive) { $script:companionCache[$session.Launch.Identity] = $true }
        elseif ($session.Launch.CompanionReady) { $script:companionCache.Remove($session.Launch.Identity) }
    }
    Update-ShareProcessLog $session
    Update-ShareHotkeys
    Add-Log (Get-Text 'playbackStarted' @($session.Launch.VideoBuffer, $session.Launch.Mini))
    if ($session.CompanionActive) {
        Add-Log (Get-Text 'sharingActiveWithCompanion' @($mode))
    } else {
        Add-Log (Get-Text 'sharingActive' @($mode))
    }
    if ($script:diagnosticsCheck -and $script:diagnosticsCheck.Checked) {
        Add-Log (Get-Text 'diagnosticEnabled')
    }
}

# Background-safe. Starts scrcpy and waits until the session is usable.
# Returns the session object; on failure releases everything and throws.
function Open-ShareSessionCore([hashtable]$launch, [string]$serial, [bool]$isUsb, [hashtable]$shared) {
    $mode = $launch.Mode
    $port = $launch.Port
    $component = $launch.Component
    $appPackage = $launch.AppPackage
    $beforeIds = @()
    if ($mode -eq 'desktop') { $beforeIds = @(Get-VirtualDisplayIds $serial) }

    $capture = $null
    $listener = $null
    $session = $null
    try {
        $arguments = [string[]]$launch.Arguments.Clone()
        $arguments[1] = $serial
        Add-Log (Get-Text 'starting' @($serial, $mode))
        $capture = [AndroidScreenShare.CapturedProcess]::new($script:scrcpyPath, $arguments, $script:scrcpyDir)
        if ($shared) { $shared.Capture = $capture }
        $process = $capture.Process
        Start-Sleep -Milliseconds 900
        if ($process.HasExited) {
            $line = ''
            while ($capture.TryReadLine([ref]$line)) { Add-Log $line }
            throw (Get-Text 'startupExit')
        }

        $companionActive = $false
        if ($launch.CompanionReady) {
            try {
                $listener = [System.Net.Sockets.TcpListener]::new(
                    [System.Net.IPAddress]::Loopback,
                    $port)
                $listener.Start()
                if ($shared) { $shared.Listener = $listener }
                Invoke-Adb $serial @('reverse', "tcp:$port", "tcp:$port") | Out-Null
                Invoke-Adb $serial @(
                    'shell', '--', 'am', 'start-foreground-service', '-n', $component,
                    '--ei', 'port', [string]$port) | Out-Null
                $companionActive = $true
            } catch {
                try { if ($listener) { $listener.Stop() } } catch {}
                $listener = $null
                Invoke-Adb $serial @(
                    'reverse', '--remove', "tcp:$port") -allowFailure | Out-Null
                Add-Log (Get-Text 'companionUnavailable' @($_.Exception.Message))
            }
        }

        $session = [pscustomobject]@{
            Mode = $mode
            Serial = $serial
            IsUsb = $isUsb
            Launch = $launch
            FailedUsb = ''
            AppPackage = $appPackage
            Fps = $launch.Fps
            Bitrate = $launch.Bitrate
            Diagnostics = (New-SessionDiagnostics)
            Capture = $capture
            Mini = $launch.Mini
            Topmost = $launch.Topmost
            DisplayId = $(if ($mode -eq 'mirror') { 0 } else { $null })
            InputWidth = $launch.InputWidth
            InputHeight = $launch.InputHeight
            Sdk = 0
            TextureWidth = 0
            TextureHeight = 0
            ActualFps = $null
            LastFpsAt = [DateTime]::MinValue
            LastFpsLogAt = [DateTime]::MinValue
            LastWindowSample = [DateTime]::MinValue
            GestureProcess = $null
            GestureStarted = $null
            LastGesture = [DateTime]::MinValue
            Port = $port
            Component = $component
            Process = $process
            Listener = $listener
            CompanionActive = $companionActive
        }

        if ($mode -eq 'app') {
            $timer = [Diagnostics.Stopwatch]::StartNew()
            while ($timer.ElapsedMilliseconds -lt 6000 -and -not $process.HasExited -and $null -eq $session.DisplayId) {
                Update-ShareProcessLog $session
                if ($null -eq $session.DisplayId) { Start-Sleep -Milliseconds 100 }
            }
            if ($process.HasExited -or $null -eq $session.DisplayId) { throw (Get-Text 'appDisplayMissing') }
            # A successful start message does not prove where Android placed the task.
            # Confirm against the activity list without launching on display 0.
            $dump = Invoke-DiscoveryAdb @('-s', ([AndroidScreenShare.CapturedProcess]::Quote($serial)), 'shell', 'dumpsys', 'activity', 'activities') 2500
            if (Test-AppOnDisplay $dump $session.DisplayId $appPackage) {
                Add-Log (Get-Text 'appOnDisplay' @($appPackage, $session.DisplayId))
            } else { Add-Log (Get-Text 'appPlacementUnconfirmed' @($appPackage)) }
        }

        if ($mode -eq 'desktop') {
            $displayId = $null
            $timer = [Diagnostics.Stopwatch]::StartNew()
            while ($timer.ElapsedMilliseconds -lt 6000 -and -not $process.HasExited) {
                Start-Sleep -Milliseconds 250
                $currentIds = @(Get-VirtualDisplayIds $serial)
                $displayId = $currentIds |
                    Where-Object { $beforeIds -notcontains $_ } |
                    Select-Object -First 1
                if ($null -ne $displayId) { break }
            }
            if ($null -ne $displayId) {
                $session.DisplayId = [int]$displayId
                Invoke-Adb $serial @(
                    'shell', '--', 'input', '-d', [string]$displayId,
                    'keyevent', 'KEYCODE_HOME') -allowFailure | Out-Null
            }
        }

        Initialize-SessionInput $session
        Update-ShareProcessLog $session
        if ($process.HasExited) { throw (Get-Text 'startupExit') }
        return $session
    } catch {
        if ($session) { Close-ShareSessionResources $session $true }
        else {
            try { if ($listener) { $listener.Stop() } } catch {}
            if ($capture) { $capture.Dispose() }
        }
        throw
    }
}

function Switch-ShareSessionToUsb([psobject]$session, [string]$usbSerial) {
    if (Test-BackgroundJobBusy) { return }
    $mode = $session.Mode
    $launch = $session.Launch.Clone()
    $launch.Mini = $session.Mini
    $launch.Topmost = $session.Topmost
    $window = [AndroidScreenShare.DesktopWindows]::Find($session.Process.Id)
    $snapshot = [AndroidScreenShare.DesktopWindows]::Snapshot($window)
    $launch.Arguments = @($launch.Arguments | Where-Object { $_ -ne '--always-on-top' })
    if ($launch.Topmost -or $launch.Mini) { $launch.Arguments += '--always-on-top' }
    if ($snapshot -and -not $snapshot.Minimized -and -not $snapshot.Maximized -and -not $snapshot.Fullscreen) {
        $launch.Arguments = @($launch.Arguments | Where-Object { $_ -notmatch '^--window-(x|y|width|height)=' })
        $launch.Arguments += @("--window-x=$($snapshot.X)", "--window-y=$($snapshot.Y)",
            "--window-width=$($snapshot.Width)", "--window-height=$($snapshot.Height)")
    }

    Add-Log (Get-Text 'usbSwitchStarting' @($mode))
    $wifiSerial = $session.Serial
    Stop-ShareSession $mode -graceful
    $companion = if ($launch.CompanionReady) { 'reuse' } else { 'skip' }
    Open-ShareSession $launch $usbSerial $true $companion @{
        Kind = 'usbSwitch'; WifiSerial = $wifiSerial; UsbSerial = $usbSerial
    }
}

function Update-ShareUsbConnections {
    # Never switch transports while another ADB job (e.g. a start) is running.
    if (Test-BackgroundJobBusy) { return }
    $wireless = @($script:sessions.Values | Where-Object { -not $_.IsUsb })
    if ($script:usbPoll) {
        $poll = $script:usbPoll
        if (-not $poll.OutputComplete -or -not $poll.Process.HasExited) {
            if (((Get-Date) - $script:usbPollAt).TotalSeconds -ge 3) {
                $poll.Dispose()
                $script:usbPoll = $null
            }
            return
        }
        $lines = @()
        $line = ''
        $exitCode = $poll.Process.ExitCode
        while ($poll.TryReadLine([ref]$line)) { $lines += $line }
        $poll.Dispose()
        $script:usbPoll = $null
        if ($exitCode -ne 0 -or -not $wireless.Count) { return }

        $usbDevices = @(ConvertFrom-AdbDeviceList $lines | Where-Object IsUsb)
        $usbSerials = @($usbDevices | ForEach-Object Serial)
        foreach ($serial in @($script:usbDeviceIdentities.Keys)) {
            if ($serial -cnotin $usbSerials) { $script:usbDeviceIdentities.Remove($serial) }
        }
        foreach ($device in $usbDevices) {
            if (-not $script:usbDeviceIdentities.ContainsKey($device.Serial)) {
                $identity = Get-AdbDeviceIdentity $device.Serial
                if ($identity) { $script:usbDeviceIdentities[$device.Serial] = $identity }
            }
        }
        foreach ($session in $wireless) {
            if ($session.FailedUsb -cnotin $usbSerials) { $session.FailedUsb = '' }
            $usb = $usbDevices | Where-Object {
                $_.Serial -cne $session.FailedUsb -and
                $script:usbDeviceIdentities[$_.Serial] -ceq $session.Launch.Identity
            } | Select-Object -First 1
            # One switch at a time: the switch runs as a background job.
            if ($usb) { Switch-ShareSessionToUsb $session $usb.Serial; break }
        }
        return
    }
    if (-not $wireless.Count) { $script:usbDeviceIdentities.Clear(); return }
    if (((Get-Date) - $script:usbPollAt).TotalSeconds -lt 2) { return }
    $script:usbPollAt = Get-Date
    $script:usbPoll = [AndroidScreenShare.CapturedProcess]::new($script:adbPath, [string[]]@('devices','-l'), $script:scrcpyDir)
}
