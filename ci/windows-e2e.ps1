# CI only: an end-to-end run of the Windows updater on a GitHub runner.
#
# The workflow starts this with `runas /trustlevel:0x20000`, a "basic user" token
# with the Administrators group switched off, because Spotify's installer and
# Spicetify both refuse to run elevated. It installs Spotify and an older
# Spicetify, makes Spotify's prefs name an older Spotify (as right after an
# update), installs the updater, lets the watcher's own sign-in run do the work,
# and saves everything to $Out for the workflow to check.
param([string]$Repo, [string]$Out)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Start-Transcript -Path (Join-Path $Out 'transcript.txt') | Out-Null

$Support = Join-Path $env:LOCALAPPDATA 'Spicetify Updater'
$SpotifyDir = Join-Path $env:APPDATA 'Spotify'
$SpotifyExe = Join-Path $SpotifyDir 'Spotify.exe'
$Prefs = Join-Path $SpotifyDir 'prefs'
$SpicetifyDir = Join-Path $env:LOCALAPPDATA 'spicetify'
$OldSpicetify = '2.46.5'
$OldDigest = '34db1d8fbbdc0d130782891b7c530d4e69f0c426a9361e8a65925cf4f54e056e'
$Listed = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Spicetify Updater'
$PowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

function Wait-Until([scriptblock]$Condition, [int]$Seconds, [string]$What) {
    # CI harness only: a bounded wait for something the test can't subscribe to.
    $deadline = (Get-Date).AddSeconds($Seconds)
    while (-not (& $Condition)) {
        if ((Get-Date) -gt $deadline) { throw "timed out after $Seconds s waiting for $What" }
        Start-Sleep -Seconds 2
    }
}

function Invoke-Script([string]$Name, [string[]]$Arguments) {
    # Runs a script in Windows PowerShell with its output and errors saved, and
    # shown here. Not Start-Process -Wait: in 5.1 that also waits for children,
    # and the updater can leave Spotify running.
    $o = Join-Path $Out "$Name.out.txt"
    $e = Join-Path $Out "$Name.err.txt"
    $quoted = $Arguments | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
    $p = Start-Process -FilePath $PowerShell -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File') + $quoted) `
        -RedirectStandardOutput $o -RedirectStandardError $e -NoNewWindow -PassThru
    $null = $p.Handle  # without this, ExitCode can come back empty
    $p.WaitForExit()
    Get-Content $o, $e | Write-Output
    Write-Output "[$Name exit code $($p.ExitCode)]"
    $script:LastCode = $p.ExitCode
}

function Save-Json([string]$Name, $Value) {
    [IO.File]::WriteAllText((Join-Path $Out $Name), ($Value | ConvertTo-Json -Depth 6))
}

try {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $admin = (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Write-Output "Running as $($id.Name); administrator: $admin"
    if ($admin) { throw 'still elevated, so Spotify and Spicetify would refuse to run' }

    Write-Output '== Spotify'
    $setup = Join-Path $env:TEMP 'SpotifyFullSetup.exe'
    Invoke-WebRequest -Uri 'https://download.scdn.co/SpotifyFullSetup.exe' -OutFile $setup -UseBasicParsing
    $installer = Start-Process -FilePath $setup -ArgumentList '/silent' -PassThru
    if (-not $installer.WaitForExit(600000)) { throw 'Spotify installer took more than 10 minutes' }
    Write-Output "installer exit code: $($installer.ExitCode)"
    Wait-Until { Test-Path $SpotifyExe } 120 'Spotify.exe'
    Write-Output "Spotify $((Get-Item $SpotifyExe).VersionInfo.FileVersion)"
    # The first launch writes prefs, which Spicetify needs to find Spotify.
    if (-not (Test-Path $Prefs)) { Start-Process -FilePath $SpotifyExe }
    Wait-Until { Test-Path $Prefs } 120 'Spotify prefs'
    Start-Sleep -Seconds 5
    Get-Process -Name Spotify -ErrorAction SilentlyContinue | Stop-Process -Force
    Start-Sleep -Seconds 3
    Write-Output ("Apps: " + ((Get-ChildItem (Join-Path $SpotifyDir 'Apps')).Name -join ', '))

    Write-Output "== Spicetify $OldSpicetify (older on purpose, so the updater upgrades it)"
    $zip = Join-Path $env:TEMP 'spicetify-old.zip'
    Invoke-WebRequest -Uri "https://github.com/spicetify/cli/releases/download/v$OldSpicetify/spicetify-$OldSpicetify-windows-x64.zip" -OutFile $zip -UseBasicParsing
    if ((Get-FileHash $zip -Algorithm SHA256).Hash.ToLower() -ne $OldDigest) { throw 'old Spicetify checksum mismatch' }
    Expand-Archive -Path $zip -DestinationPath $SpicetifyDir -Force
    $spicetify = Join-Path $SpicetifyDir 'spicetify.exe'
    & $spicetify -v
    & $spicetify config 2>&1 | Out-String | Write-Output  # first run writes config-xpui.ini

    Write-Output '== Make prefs name an older Spotify, as right after an update'
    $text = [IO.File]::ReadAllText($Prefs)
    $text = [regex]::Replace($text, '(?m)^app\.last-launched-version=.*$', 'app.last-launched-version="1.0.0.0.gci"')
    [IO.File]::WriteAllText($Prefs, $text, (New-Object Text.UTF8Encoding $false))
    Select-String -Path $Prefs -Pattern 'last-launched-version' | ForEach-Object { $_.Line }

    Write-Output '== Install the updater (its watcher runs the updater straight away)'
    $installer = Start-Process -FilePath (Join-Path $Repo 'dist\Spicetify Updater.exe') -ArgumentList '--install', '--quiet' -PassThru
    $null = $installer.Handle
    $installer.WaitForExit()
    if ($installer.ExitCode) { throw "install failed ($($installer.ExitCode))" }
    Save-Json 'after-install.json' @{
        watcher = [bool](Get-Process -Name 'Spicetify Updater' -ErrorAction SilentlyContinue)
        run_key = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Spicetify Updater' -ErrorAction SilentlyContinue).'Spicetify Updater'
        listed = Test-Path $Listed
        files = @(Get-ChildItem $Support | ForEach-Object Name)
    }

    $state = Join-Path $Support 'state.json'
    Wait-Until { (Test-Path $state) -and ((Get-Content -Raw $state) -match '"result"') } 900 'the watcher''s run to finish'
    Start-Sleep -Seconds 5

    Write-Output '== Spotify.exe changes, as in an update: the watcher should run the updater again'
    (Get-Item $SpotifyExe).LastWriteTime = Get-Date
    $log = Join-Path $Support 'updater.log'
    Wait-Until { (Get-Content -Raw $log) -match 'Still waiting for a Spicetify newer than|Spicetify is already applied|is out; trying again' } 180 'a second run after Spotify.exe changed'
    Start-Sleep -Seconds 3

    Write-Output '== The files a real update leaves: new .spa files beside the old patched folders, and an outdated backup'
    Wait-Until { -not (Get-Process -Name powershell -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $PID }) } 60 'the last run to end'
    foreach ($spa in Get-ChildItem (Join-Path $SpotifyDir 'Apps') -Filter *.spa) {
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $spa.DirectoryName $spa.BaseName)
    }
    $null = & $spicetify backup -n 2>&1
    $ini = Join-Path $env:APPDATA 'spicetify\config-xpui.ini'
    [IO.File]::WriteAllText($ini, ([IO.File]::ReadAllText($ini) -replace '(?m)^(version\s*=).*$', '$1 1.0.0.0.gci'))
    Remove-Item -LiteralPath $state -Force
    (Get-Item $SpotifyExe).LastWriteTime = Get-Date
    Wait-Until { (Test-Path $state) -and ((Get-Content -Raw $state) -match '"result"') } 600 'the post-update run to finish'
    Start-Sleep -Seconds 5

    Write-Output '== Commands'
    $updater = Join-Path $Support 'updater.ps1'
    Invoke-Script 'status' @($updater, 'status')
    Copy-Item (Join-Path $Out 'status.out.txt') (Join-Path $Out 'status.json')
    Invoke-Script 'pause' @($updater, 'pause')
    $pausedRun = Test-Path (Join-Path $Support 'paused')
    Invoke-Script 'resume' @($updater, 'resume')
    Save-Json 'commands.json' @{ paused_flag_written = $pausedRun; paused_flag_cleared = -not (Test-Path (Join-Path $Support 'paused')) }
    Save-Json 'spicetify.json' @{ version = ((& $spicetify -v) | Select-Object -Last 1); prefs = (Select-String -Path $Prefs -Pattern 'last-launched-version').Line }

    Write-Output '== DevTools code against a real Spotify page'
    # Signed out, Spotify only shows its login page, so the health check above never
    # got to evaluate anything. Run the same functions on that page directly.
    . $updater  # defines the functions only
    $port = Get-FreePort
    Start-Spotify -Arguments "--remote-debugging-port=$port" -Hidden
    $deadline = (Get-Date).AddSeconds(60)
    $page = $null
    Wait-Until {
        try {
            $script:page = Invoke-RestMethod -Uri "http://127.0.0.1:$port/json/list" -UseBasicParsing -TimeoutSec 2 |
                ForEach-Object { $_ } | Where-Object { $_.type -eq 'page' -and $_.webSocketDebuggerUrl } | Select-Object -First 1
        } catch { $script:page = $null }
        [bool]$script:page
    } 60 'a Spotify page on the debug port'
    $value = Invoke-PageScript $page.webSocketDebuggerUrl 'new Promise((r) => setTimeout(() => r({ sum: 1 + 1, href: location.href }), 200))' $deadline
    $ready = Invoke-PageScript $page.webSocketDebuggerUrl ($ReadyJs.Replace('TIMEOUT_MS', '1000')) $deadline
    Stop-Spotify
    Save-Json 'devtools.json' @{ value = $value; ready = $ready }
    Write-Output ($value | ConvertTo-Json -Compress)
    Write-Output ($ready | ConvertTo-Json -Compress)

    Copy-Item (Join-Path $Support 'updater.log') $Out

    Write-Output '== Uninstall'
    $uninstaller = Start-Process -FilePath (Join-Path $Support 'Spicetify Updater.exe') -ArgumentList '--uninstall', '--quiet' -PassThru
    $null = $uninstaller.Handle
    $uninstaller.WaitForExit()
    Write-Output "uninstall exit code: $($uninstaller.ExitCode)"
    Save-Json 'after-uninstall.json' @{
        watcher = [bool](Get-Process -Name 'Spicetify Updater' -ErrorAction SilentlyContinue)
        run_key = [bool](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name 'Spicetify Updater' -ErrorAction SilentlyContinue)
        listed = Test-Path $Listed
        folder = Test-Path $Support
        spotify_kept = Test-Path $SpotifyExe
        spicetify_kept = Test-Path $spicetify
    }
    Write-Output 'E2E COMPLETED'
} catch {
    Write-Output ($_ | Out-String)
    Write-Output 'E2E FAILED'
    if (Test-Path (Join-Path $Support 'updater.log')) { Copy-Item (Join-Path $Support 'updater.log') $Out -Force }
} finally {
    Get-Process -Name Spotify -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Stop-Transcript | Out-Null
    New-Item -ItemType File -Path (Join-Path $Out 'done') -Force | Out-Null
}
