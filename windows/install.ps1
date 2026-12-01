# Installs Spicetify Updater on Windows: copies updater.ps1, builds the small
# background watcher ("Spicetify Updater.exe"), sets it to start when you sign
# in, and starts it. No admin rights needed. Safe to re-run after editing.
#
#   powershell -ExecutionPolicy Bypass -File .\windows\install.ps1

# The watcher is built with Windows PowerShell's compiler (.NET Framework). Built
# from PowerShell 7 it would need a separate .NET runtime, so hand over to 5.1.
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    & (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath
    exit $LASTEXITCODE
}

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$Support = Join-Path $env:LOCALAPPDATA 'Spicetify Updater'
$Exe = Join-Path $Support 'Spicetify Updater.exe'
$SpotifyExe = Join-Path $env:APPDATA 'Spotify\Spotify.exe'
$Spicetify = Join-Path $env:LOCALAPPDATA 'spicetify\spicetify.exe'
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$Name = 'Spicetify Updater'

if (-not (Test-Path $SpotifyExe)) {
    $store = $null
    try { $store = Get-AppxPackage -Name 'SpotifyAB.SpotifyMusic' -ErrorAction SilentlyContinue } catch { $store = $null }  # no Appx module
    if ($store) {
        throw ("This is the Microsoft Store version of Spotify, which Spicetify Updater doesn't support " +
            '(Windows keeps its files read-only). Uninstall it and install Spotify from https://www.spotify.com/download')
    }
    throw "Spotify isn't installed at $SpotifyExe. Install it from https://www.spotify.com/download first."
}
if (-not (Test-Path $Spicetify)) {
    throw "Spicetify isn't installed at $Spicetify. Install it from https://spicetify.app and run 'spicetify apply' once first."
}

# A running watcher locks its exe, so stop it before replacing it.
$running = @(Get-Process -Name $Name -ErrorAction SilentlyContinue)
if ($running) {
    $running | Stop-Process -Force
    foreach ($p in $running) { $null = $p.WaitForExit(10000) }
}

$null = New-Item -ItemType Directory -Force -Path $Support
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'updater.ps1') -Destination $Support -Force
Unblock-File -LiteralPath (Join-Path $Support 'updater.ps1')

Write-Output 'Building Spicetify Updater.exe'
$source = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'Watcher.cs')
$built = Join-Path $Support 'Spicetify Updater.new.exe'
Remove-Item -LiteralPath $built -Force -ErrorAction SilentlyContinue
Add-Type -TypeDefinition $source -Language CSharp -OutputAssembly $built -OutputType WindowsApplication -IgnoreWarnings
Move-Item -LiteralPath $built -Destination $Exe -Force

if (-not (Test-Path $RunKey)) { $null = New-Item -Path $RunKey -Force }  # missing on some fresh profiles
Set-ItemProperty -Path $RunKey -Name $Name -Value ('"' + $Exe + '"')
Start-Process -FilePath $Exe

Write-Output "Installed. It runs now and whenever you sign in. Log: $(Join-Path $Support 'updater.log')"
