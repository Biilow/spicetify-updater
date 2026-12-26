# Builds dist\Spicetify Updater.exe from main.c, with updater.ps1 inside it.
#
#   powershell -ExecutionPolicy Bypass -File .\windows\build.ps1 [-Zig path\to\zig.exe]
#
# Needs Zig (https://ziglang.org/download), used only as a C compiler: one
# portable folder, no Visual Studio.
param([string]$Zig = 'zig')
Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$dist = Join-Path (Split-Path $PSScriptRoot) 'dist'
$obj = Join-Path $dist 'obj'
$exe = Join-Path $dist 'Spicetify Updater.exe'
$null = New-Item -ItemType Directory -Force -Path $obj

# -nostdlib also hides Zig's Windows headers, so point at them.
$headers = Join-Path (Split-Path (Get-Command $Zig).Source) 'lib\libc\include\any-windows-any'

Push-Location $PSScriptRoot
try {
    & $Zig rc /:auto-includes gnu /fo "$obj\app.res" app.rc
    if ($LASTEXITCODE) { throw "zig rc failed ($LASTEXITCODE)" }
    # No C runtime: Start in main.c is the entry point, and kernel32 the only import.
    & $Zig cc -target x86_64-windows-gnu -Os -s -Wall -Wextra -Werror -Wno-cast-function-type -ffreestanding -fno-stack-protector `
        -nostdlib -isystem $headers '-Wl,--subsystem,windows' '-Wl,-e,Start' main.c "$obj\app.res" -lkernel32 -o $exe
    if ($LASTEXITCODE) { throw "zig cc failed ($LASTEXITCODE)" }
} finally { Pop-Location }
Remove-Item -LiteralPath $obj -Recurse -Force
Get-ChildItem $dist -Filter *.pdb | Remove-Item
Write-Output "Built $exe ($((Get-Item $exe).Length) bytes)"
