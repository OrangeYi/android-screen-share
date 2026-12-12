param(
    [switch]$Silent
)

$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$localePath = Join-Path $root 'locales\zh-CN.json'
$text = ([IO.File]::ReadAllText($localePath, [Text.Encoding]::UTF8) | ConvertFrom-Json)
$toolsDir = Join-Path $root 'tools'
$scrcpyDir = Join-Path $toolsDir 'scrcpy'
$launcher = Join-Path $root 'Start-AndroidScreenShare.vbs'
$wscriptPath = Join-Path $env:SystemRoot 'System32\wscript.exe'
$scrcpyVersion = 'v4.1'
$scrcpyZipName = 'scrcpy-win64-v4.1.zip'
$scrcpyDownloadUrl = "https://github.com/Genymobile/scrcpy/releases/download/$scrcpyVersion/$scrcpyZipName"
$scrcpyExpectedSha256 = '5b12172b3264b2889f4583ee64752ce832e29bc8b1089dca81093459697165db'
$requiredScrcpyFiles = @(
    'scrcpy.exe',
    'scrcpy-server',
    'adb.exe',
    'AdbWinApi.dll',
    'AdbWinUsbApi.dll'
)

Add-Type -AssemblyName System.Windows.Forms

function Show-SetupMessage([string]$message, [string]$title = '') {
    if (-not $title) { $title = [string]$text.appTitle }
    [System.Windows.Forms.MessageBox]::Show($message, $title) | Out-Null
}

function Test-ScrcpyInstall {
    foreach ($name in $requiredScrcpyFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $scrcpyDir $name) -PathType Leaf)) {
            return $false
        }
    }
    return $true
}

function Update-DesktopShortcut([switch]$CreateIfMissing) {
    $desktop = [Environment]::GetFolderPath('Desktop')
    $shortcutPath = Join-Path $desktop 'Android Screen Share.lnk'
    $shortcutExists = Test-Path -LiteralPath $shortcutPath -PathType Leaf
    if (-not $shortcutExists -and -not $CreateIfMissing) { return }

    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($shortcutPath)
    if ($shortcutExists -and -not $CreateIfMissing) {
        $workingDirectory = [string]$shortcut.WorkingDirectory
        if (-not $workingDirectory) { return }
        $shortcutRoot = [IO.Path]::GetFullPath($workingDirectory).TrimEnd('\')
        if ($shortcutRoot -ne $root.TrimEnd('\')) { return }
    }

    $shortcut.TargetPath = $wscriptPath
    $shortcut.Arguments = '//nologo "' + $launcher + '"'
    $shortcut.WorkingDirectory = $root
    $shortcut.IconLocation = (Join-Path $scrcpyDir 'scrcpy.exe') + ',0'
    $shortcut.Description = [string]$text.appTitle
    $shortcut.Save()
}

try {
    if (-not (Test-ScrcpyInstall)) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $tempRoot = Join-Path ([IO.Path]::GetTempPath()) `
            ('android-screen-share-' + [Guid]::NewGuid().ToString('N'))
        $zipPath = Join-Path $tempRoot $scrcpyZipName
        $extractPath = Join-Path $tempRoot 'extract'
        try {
            New-Item -ItemType Directory -Path $extractPath -Force | Out-Null
            Invoke-WebRequest -UseBasicParsing -Uri $scrcpyDownloadUrl -OutFile $zipPath
            $actualHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
            if ($actualHash -ine $scrcpyExpectedSha256) {
                throw ([string]$text.scrcpyHashMismatch)
            }
            Expand-Archive -LiteralPath $zipPath -DestinationPath $extractPath -Force

            $sourceDir = Get-ChildItem -LiteralPath $extractPath -Directory | Select-Object -First 1
            if (-not $sourceDir) {
                throw ([string]$text.archiveLayout)
            }
            New-Item -ItemType Directory -Path $toolsDir -Force | Out-Null
            if (Test-Path -LiteralPath $scrcpyDir) {
                Remove-Item -LiteralPath $scrcpyDir -Recurse -Force
            }
            Move-Item -LiteralPath $sourceDir.FullName -Destination $scrcpyDir
        } finally {
            if ($tempRoot -and (Test-Path -LiteralPath $tempRoot)) {
                Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if (-not (Test-ScrcpyInstall)) {
        throw ([string]$text.scrcpyIncomplete)
    }

    # Validate the exact bundled ADB that the app will use. This catches files
    # removed by antivirus and unsupported/corrupt executables during setup,
    # instead of failing later in scrcpy with a vague server error.
    $adbPath = Join-Path $scrcpyDir 'adb.exe'
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $adbOutput = @(& $adbPath start-server 2>&1 | ForEach-Object { [string]$_ })
        $adbExitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($adbExitCode -ne 0) {
        $detail = ($adbOutput -join "`r`n").Trim()
        if (-not $detail) { $detail = "exit code $adbExitCode" }
        throw ([string]::Format([string]$text.adbCheckFailed, $adbPath, $detail))
    }

    Update-DesktopShortcut -CreateIfMissing:(-not $Silent)
    if (-not $Silent) {
        Show-SetupMessage ([string]$text.setupComplete)
        Start-Process -FilePath $wscriptPath -ArgumentList @('//nologo', ('"' + $launcher + '"')) -WorkingDirectory $root
    }
} catch {
    if ($Silent) {
        Write-Error $_.Exception.Message
    } else {
        Show-SetupMessage $_.Exception.Message ([string]$text.setupFailed)
    }
    exit 1
}
