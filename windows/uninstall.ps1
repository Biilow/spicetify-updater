# Removes Spicetify Updater from Windows. Leaves Spotify and Spicetify exactly as they are.
#
#   powershell -ExecutionPolicy Bypass -File .\windows\uninstall.ps1
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$Support = Join-Path $env:LOCALAPPDATA 'Spicetify Updater'
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$Name = 'Spicetify Updater'

$running = @(Get-Process -Name $Name -ErrorAction SilentlyContinue)
if ($running) {
    $running | Stop-Process -Force
    foreach ($p in $running) { $null = $p.WaitForExit(10000) }
}
Remove-ItemProperty -Path $RunKey -Name $Name -ErrorAction SilentlyContinue
if (Test-Path $Support) { Remove-Item -LiteralPath $Support -Recurse -Force }

Write-Output 'Removed, log included. Spotify and Spicetify are left as they are.'
