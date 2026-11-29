$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
Add-Type -AssemblyName System.Windows.Forms
$appDir = Join-Path $PSScriptRoot '..\app'
if (-not ('AndroidScreenShare.CapturedProcess' -as [type])) {
    Add-Type -Path (Join-Path $appDir 'DesktopIntegration.cs') -ReferencedAssemblies @(
        'System.dll', 'System.Core.dll', 'System.Windows.Forms.dll', 'System.Drawing.dll')
}
$script:root = Split-Path $appDir -Parent
$script:adbPath = Join-Path $script:root 'tools\scrcpy\adb.exe'
$script:scrcpyDir = Join-Path $script:root 'tools\scrcpy'
$script:scrcpyPath = Join-Path $script:scrcpyDir 'scrcpy.exe'
$script:T = ([IO.File]::ReadAllText((Join-Path $script:root 'locales\zh-CN.json'), [Text.Encoding]::UTF8) | ConvertFrom-Json)
$script:companionApk = ''
$script:companionPackage = 'dev.androidscreenshare.companion'
$script:companionVersionCode = 2
$script:pendingRefresh = $null

$script:uiLogs = New-Object Collections.ArrayList
$script:fileLogs = New-Object Collections.ArrayList
$script:busyStates = New-Object Collections.ArrayList
function Assert($condition, [string]$message) { if (-not $condition) { throw $message } }
function Add-Log([string]$message) { [void]$script:uiLogs.Add($message) }
function Write-RunLog([string]$message) { [void]$script:fileLogs.Add($message) }
function Update-BusyControls { [void]$script:busyStates.Add((Test-BackgroundJobBusy)) }

. (Join-Path $appDir 'BackgroundJobs.ps1')

function Wait-TestJob {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ((Test-BackgroundJobBusy) -and $sw.ElapsedMilliseconds -lt 15000) {
        Start-Sleep -Milliseconds 30
        Update-BackgroundJob
    }
    Assert (-not (Test-BackgroundJobBusy)) 'Background job timed out'
}

# Completion callback, log replay, run-log-only replay, and single-job guard.
$script:completedValue = $null
$started = Start-BackgroundJob 'compute' {
    param($A)
    Add-Log 'ui-line'
    Write-RunLog 'file-only-line'
    Start-Sleep -Milliseconds 120
    [pscustomobject]@{ Answer = $A.Input * 2 }
} @{ Input = 21 } {
    param($result, $state)
    $script:completedValue = "$($result[0].Answer)-$($state.Tag)"
} {
    param($message, $state)
    throw "Unexpected error: $message"
} @{ Tag = 'ok' }

Assert $started 'First background job did not start'
Assert (Test-BackgroundJobBusy) 'Busy state was not set'
$second = Start-BackgroundJob 'blocked' { param($A) 1 } @{} $null $null
Assert (-not $second) 'Concurrent second job was not rejected'

Wait-TestJob
Assert ($script:completedValue -eq '42-ok') "Unexpected completion result: $($script:completedValue)"
Assert ($script:uiLogs -contains 'ui-line') 'UI log was not replayed'
Assert ($script:fileLogs -contains 'file-only-line') 'Run-log-only line was not replayed'
Assert ($script:uiLogs -notcontains 'file-only-line') 'Run-log-only line leaked into UI log'
Assert ($script:busyStates[0] -eq $true -and $script:busyStates[$script:busyStates.Count - 1] -eq $false) 'Busy controls did not toggle'

# Error callback receives the thrown message.
$script:caughtError = ''
$started = Start-BackgroundJob 'fail' {
    param($A)
    throw 'boom-from-job'
} @{} {
    param($result, $state)
    throw 'Completion callback ran on failure'
} {
    param($message, $state)
    $script:caughtError = "$message-$($state.Tag)"
} @{ Tag = 'err' }

Assert $started 'Error test job did not start'
Wait-TestJob
Assert ($script:caughtError -eq 'boom-from-job-err') "Unexpected error callback message: $($script:caughtError)"

Write-Output 'PASS: background job busy guard, log replay, completion and error callbacks'
