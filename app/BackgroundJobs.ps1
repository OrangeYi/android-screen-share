# Runs blocking ADB work off the GUI thread.
#
# Only one job runs at a time. The job executes in a fresh runspace that loads
# the GUI-independent helper scripts; Add-Log calls are queued and replayed on
# the GUI timer, and completion callbacks also run on the GUI timer so they may
# safely touch WinForms controls. Callbacks receive ($result, $state); do not
# use GetNewClosure() for them, because closures lose access to $script: state.

$script:job = $null
$script:jobScripts = @('AdbCommon.ps1', 'WirelessDiscovery.ps1', 'SessionDiagnostics.ps1',
    'IndependentApps.ps1', 'PlaybackControls.ps1', 'ShareSessions.ps1')

$script:jobBootstrap = {
    param($Context, $Arguments)
    Set-StrictMode -Version 2.0
    $ErrorActionPreference = 'Stop'
    foreach ($name in @($Context.Variables.Keys)) {
        Set-Variable -Name $name -Value $Context.Variables[$name] -Scope Script
    }
    $script:jobLog = $Context.Log
    $script:jobShared = $Context.Shared
    foreach ($file in $Context.Scripts) { . $file }

    # Defined after the helper scripts so these replace any GUI versions.
    function Get-Text([string]$key, [object[]]$values = @()) {
        $value = [string]$script:T.$key
        if ($values.Count -gt 0) { return [string]::Format($value, $values) }
        return $value
    }
    function Add-Log([string]$message) { $script:jobLog.Enqueue([string]$message) }
    # A leading NUL marks run-log-only lines (not shown in the status box).
    function Write-RunLog([string]$message) { $script:jobLog.Enqueue("$([char]0)$message") }

    & ([scriptblock]::Create($Context.Body)) $Arguments
}

function Test-BackgroundJobBusy { return $null -ne $script:job }

function Start-BackgroundJob(
    [string]$name,
    [scriptblock]$body,
    [hashtable]$arguments,
    [scriptblock]$onComplete,
    [scriptblock]$onError,
    $state = $null
) {
    if ($script:job) { return $false }
    $context = @{
        Variables = @{
            root = $script:root
            adbPath = $script:adbPath
            scrcpyDir = $script:scrcpyDir
            scrcpyPath = $script:scrcpyPath
            T = $script:T
            companionApk = $script:companionApk
            companionPackage = $script:companionPackage
            companionVersionCode = $script:companionVersionCode
        }
        Scripts = @($script:jobScripts | ForEach-Object { Join-Path $PSScriptRoot $_ })
        Body = $body.ToString()
        Log = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
        # Resources created by the job (scrcpy process, TCP listener) are
        # published here so they can be released if the window closes mid-job.
        Shared = [hashtable]::Synchronized(@{})
    }
    $powerShell = [PowerShell]::Create()
    [void]$powerShell.AddScript($script:jobBootstrap.ToString()).
        AddParameter('Context', $context).AddParameter('Arguments', $arguments)
    $script:job = [pscustomobject]@{
        Name = $name
        PowerShell = $powerShell
        Context = $context
        OnComplete = $onComplete
        OnError = $onError
        State = $state
        Handle = $powerShell.BeginInvoke()
    }
    Update-BusyControls
    return $true
}

function Receive-BackgroundJobLog($job) {
    $line = ''
    while ($job.Context.Log.TryDequeue([ref]$line)) {
        if ($line.Length -gt 0 -and $line[0] -eq [char]0) { Write-RunLog $line.Substring(1) }
        elseif ($line.Trim()) { Add-Log $line }
    }
}

function Update-BackgroundJob {
    $job = $script:job
    if (-not $job) { return }
    Receive-BackgroundJobLog $job
    if (-not $job.Handle.IsCompleted) { return }

    $script:job = $null
    $result = @()
    $failure = $null
    try {
        $result = @($job.PowerShell.EndInvoke($job.Handle))
    } catch {
        $failure = $_.Exception.GetBaseException().Message
    }
    Receive-BackgroundJobLog $job
    $job.PowerShell.Dispose()
    Update-BusyControls

    try {
        if ($null -ne $failure) {
            if ($job.OnError) { & $job.OnError $failure $job.State } else { Add-Log $failure }
        } elseif ($job.OnComplete) {
            & $job.OnComplete $result $job.State
        }
    } catch {
        Add-Log $_.Exception.Message
    }

    if (-not $script:job -and $script:pendingRefresh) {
        $pending = $script:pendingRefresh
        $script:pendingRefresh = $null
        Refresh-Devices -ListOnly:$pending.ListOnly -ForceSearch:$pending.ForceSearch -Then $pending.Then
    }
}

function Stop-BackgroundJob {
    $job = $script:job
    if (-not $job) { return }
    $script:job = $null
    try { [void]$job.PowerShell.BeginStop($null, $null) } catch {}
    $shared = $job.Context.Shared
    try { if ($shared.ContainsKey('Listener') -and $shared.Listener) { $shared.Listener.Stop() } } catch {}
    try { if ($shared.ContainsKey('Capture') -and $shared.Capture) { $shared.Capture.Dispose() } } catch {}
}
