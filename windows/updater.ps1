<#
Spicetify Updater for Windows: puts Spicetify back after Spotify updates itself.

"Spicetify Updater.exe" (main.c, which carries this script inside it) sleeps until
Spotify.exe changes, then runs this. It also runs it at sign-in if Spicetify isn't
applied, and at noon while waiting for a new Spicetify. This script does the
actual work.

Commands:
  run         what the watcher calls: fixes things only if they need fixing
  apply-now   re-apply right away (quits and reopens Spotify if it's open)
  status      print the current state as JSON
  pause       stop re-applying automatically (apply-now still works)
  resume      undo pause

Windows PowerShell 5.1, which comes with Windows 10 and 11. No modules.
Kept to plain ASCII: PowerShell 5.1 reads BOM-less files as ANSI.
#>
# Its helpers change things (quit Spotify, write state) but are internal, not cmdlets.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
    Justification = 'internal helpers, not cmdlets')]
param([string]$Command = 'run')

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'  # the progress bar makes downloads many times slower in 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$Support = Join-Path $env:LOCALAPPDATA 'Spicetify Updater'
$StateFile = Join-Path $Support 'state.json'
$PauseFile = Join-Path $Support 'paused'
$LogFile = Join-Path $Support 'updater.log'
$SpotifyDir = Join-Path $env:APPDATA 'Spotify'
$SpotifyExe = Join-Path $SpotifyDir 'Spotify.exe'
$AppsDir = Join-Path $SpotifyDir 'Apps'
$Prefs = Join-Path $SpotifyDir 'prefs'
$SpicetifyDir = Join-Path $env:LOCALAPPDATA 'spicetify'
$Spicetify = Join-Path $SpicetifyDir 'spicetify.exe'
$ReleasesUrl = 'https://api.github.com/repos/spicetify/cli/releases/latest'
$Machine = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$Arch = switch ($Machine) { 'ARM64' { 'arm64' } 'x86' { 'x32' } default { 'x64' } }
# Notifications show under Windows PowerShell's name and icon. Our own would need
# an installed Start menu shortcut carrying an app id, which is more to clean up.
$ToastAppId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'

$SettleSeconds = 15   # give Spotify's own updater time to finish swapping files
$BusyUptime = 180     # Spotify open longer than this means you may be listening: don't yank it
$ReadyTimeout = 90    # how long Spotify gets to show a working, spiced UI
$RecordTimeout = 60   # how long a fresh Spotify gets to write its new version into prefs

# ---------------------------------------------------------------- log and state

function Write-Log([string]$Message) {
    [IO.File]::AppendAllText($LogFile, (Get-Date -Format 'yyyy-MM-dd HH:mm:ss ') + $Message + "`r`n")
}

function Get-Now { (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz') }

function Limit-Log {
    # Keep the log under ~2 MB.
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 2000000) {
        $bytes = [IO.File]::ReadAllBytes($LogFile)
        $tail = [Text.Encoding]::UTF8.GetString($bytes, $bytes.Length - 500000, 500000)
        [IO.File]::WriteAllText($LogFile, $tail.Substring($tail.IndexOf("`n") + 1))
    }
}

function Get-Field($Object, [string]$Name) {
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return $null
}

function Set-Field($Object, [string]$Name, $Value) {
    $Object | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}

function Read-State {
    if (Test-Path $StateFile) { return Get-Content -Raw -LiteralPath $StateFile | ConvertFrom-Json }
    return New-Object PSObject
}

function Save-State($State) {
    $tmp = $StateFile + '.tmp'
    [IO.File]::WriteAllText($tmp, ($State | ConvertTo-Json -Depth 5))
    Move-Item -LiteralPath $tmp -Destination $StateFile -Force
}

function Save-Result($State, [string]$Result, [string]$Spotify, $Cli = $null, $Detail = $null) {
    Set-Field $State 'last' ([pscustomobject]@{ result = $Result; spotify = $Spotify; spicetify = $Cli; detail = $Detail; at = (Get-Now) })
    Save-State $State
}

# ---------------------------------------------------------------- Spotify

function Get-SpotifyVersion { ((Get-Item -LiteralPath $SpotifyExe).VersionInfo.FileVersion -replace '\s', '') }

function Get-AppsStatus {
    # Same rule Spicetify uses: .spa files only = stock, folders only = applied.
    if (-not (Test-Path $AppsDir)) { return 'invalid' }
    $entries = @(Get-ChildItem -LiteralPath $AppsDir -Force)
    $spa = @($entries | Where-Object { -not $_.PSIsContainer -and $_.Name -like '*.spa' }).Count
    $dirs = @($entries | Where-Object { $_.PSIsContainer }).Count
    if ($spa -and $dirs) { return 'mixed' }
    if ($spa) { return 'stock' }
    if ($dirs) { return 'applied' }
    return 'invalid'
}

function Remove-PatchedApp {
    # In a 'mixed' Apps folder Spotify's own new .spa files are all there, and only
    # Spicetify's folders beside them are left over. Without those it's stock again.
    foreach ($app in Get-ChildItem -LiteralPath $AppsDir -Directory -Force) {
        if (Test-Path -LiteralPath ($app.FullName + '.spa')) {
            Write-Log "Removing the old patched files in $($app.FullName)"
            Remove-Item -LiteralPath $app.FullName -Recurse -Force
        }
    }
}

function Get-SpotifyProcess {
    @(Get-Process -Name Spotify -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and ($_.Path -eq $SpotifyExe) } catch { $false }
    })
}

function Get-SpotifyMain {
    # The process with the window, else the oldest (the others are its helpers).
    $procs = Get-SpotifyProcess
    if (-not $procs) { return $null }
    $windowed = @($procs | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero })
    if ($windowed) { return $windowed[0] }
    return ($procs | Sort-Object StartTime | Select-Object -First 1)
}

function Get-Uptime($Process) { [int]((Get-Date) - $Process.StartTime).TotalSeconds }

function Stop-Spotify {
    $main = Get-SpotifyMain
    if (-not $main) { return }
    Write-Log "Quitting Spotify (pid $($main.Id))"
    # Ask the window to close; if there is no window (hidden, or in the tray) or it
    # doesn't close, end every Spotify process. WaitForExit is a kernel wait.
    if (-not ($main.CloseMainWindow() -and $main.WaitForExit(15000))) {
        $left = Get-SpotifyProcess
        if ($left) {
            Write-Log 'Spotify ignored the quit; forcing it'
            $left | Stop-Process -Force -ErrorAction SilentlyContinue
            foreach ($p in $left) { $null = $p.WaitForExit(10000) }
        }
    }
    Start-Sleep -Seconds 1  # its helper processes exit right after the main one
}

function Start-Spotify([string[]]$Arguments = @(), [switch]$Hidden) {
    $all = @($Arguments)
    if ($Hidden) { $all += '--minimized' }
    if ($all.Count) { Start-Process -FilePath $SpotifyExe -ArgumentList $all }
    else { Start-Process -FilePath $SpotifyExe }
}

function Get-LaunchedVersion {
    # The version Spicetify goes by: app.last-launched-version in Spotify's prefs.
    # Opened with full sharing: Spotify may have prefs open for writing, and a plain
    # read would fail with a sharing violation. A read that still fails counts as
    # "not recorded yet"; the next change event checks again.
    if (-not (Test-Path $Prefs)) { return $null }
    try {
        $stream = [IO.FileStream]::new($Prefs, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete')
        $reader = [IO.StreamReader]::new($stream)
        try { $text = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } catch {
        return $null  # .NET errors arrive wrapped, so this catches the sharing violation too
    }
    foreach ($line in $text -split "`r?`n") {
        if ($line.StartsWith('app.last-launched-version=')) { return $line.Split('=', 2)[1].Trim().Trim('"') }
    }
    return $null
}

function Test-Recorded([string]$Spotify) {
    # True when prefs names this Spotify (prefs adds a build hash: 1.2.53.440.g1234abcd).
    $v = Get-LaunchedVersion
    return [bool]$v -and ($v -eq $Spotify -or $v.StartsWith($Spotify + '.'))
}

function Wait-Recorded([string]$Spotify, [int]$Timeout) {
    # Block until prefs names this Spotify. File system events, not a polling loop;
    # the event queue keeps a write that lands between the check and the wait.
    $deadline = (Get-Date).AddSeconds($Timeout)
    $watcher = New-Object IO.FileSystemWatcher $SpotifyDir, 'prefs'
    $ids = foreach ($e in 'Changed', 'Created', 'Renamed') {
        $id = "spicetify-updater-prefs-$e"
        $null = Register-ObjectEvent -InputObject $watcher -EventName $e -SourceIdentifier $id
        $id
    }
    $watcher.EnableRaisingEvents = $true
    try {
        while ($true) {
            if (Test-Recorded $Spotify) { return $true }
            $left = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
            if ($left -le 0) { return $false }
            $hit = Wait-Event -Timeout $left
            if (-not $hit) { return (Test-Recorded $Spotify) }
            Get-Event | Remove-Event
        }
    } finally {
        foreach ($id in $ids) { Unregister-Event -SourceIdentifier $id -ErrorAction SilentlyContinue }
        Get-Event -ErrorAction SilentlyContinue | Remove-Event
        $watcher.Dispose()
    }
}

function Confirm-Recorded([string]$Spotify) {
    # Spicetify labels its backup, and picks which patches to use, by the version in
    # prefs. Spotify only writes that once the new version has run, and right after an
    # update it often hasn't. A backup labelled with the old version makes every later
    # apply, refresh and restore refuse ("Spotify version and backup version are
    # mismatched"), so a rollback couldn't undo Spicetify. Opening Spotify once,
    # minimized, makes it record the version.
    if (Test-Recorded $Spotify) { return $true }
    Write-Log "Spotify's prefs still say $(Get-LaunchedVersion); opening Spotify $Spotify once so it records its version"
    Start-Spotify -Hidden
    try { return (Wait-Recorded $Spotify $RecordTimeout) }
    finally { Stop-Spotify }
}

# ---------------------------------------------------------------- Spicetify CLI

function Invoke-Spicetify([string[]]$Arguments) {
    Write-Log ('$ spicetify ' + ($Arguments -join ' '))
    $psi = New-Object Diagnostics.ProcessStartInfo $Spicetify
    $psi.Arguments = $Arguments -join ' '  # plain words only
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    # stdin is closed so any prompt takes its default instead of hanging
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $p = [Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $stdout = $p.StandardOutput.ReadToEndAsync()
    $stderr = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(600000)) {
        $p.Kill()
        throw 'spicetify took more than 10 minutes'
    }
    $out = ($stdout.Result + $stderr.Result) -replace "\x1b\[[0-9;?]*[A-Za-z]", '' -replace "`r", "`n"
    # the spinner rewrites its line, so a finished step arrives glued after its frames
    $out = $out -replace '\s{3,}(success|warning|error|info|note)\b', "`n`$1"
    foreach ($line in $out -split "`n") {
        $line = $line.Trim()
        if ($line -and $line -notmatch '^(Patching files \[|[-\\|/] )') { Write-Log "  $line" }
    }
    return @($p.ExitCode, $out)
}

function Get-CliVersion { (& $Spicetify -v | Select-Object -Last 1).Trim() }

function ConvertTo-VersionTuple([string]$Version) {
    $parts = @(($Version -split '\.')[0..2] | ForEach-Object { [int]$_ })
    while ($parts.Count -lt 3) { $parts += 0 }
    return New-Object Version $parts[0], $parts[1], $parts[2]
}

function Get-LatestRelease {
    # Latest Spicetify release, its Windows download, and the Spotify range it was tested on.
    $rel = Invoke-RestMethod -Uri $ReleasesUrl -UseBasicParsing -TimeoutSec 30 -Headers @{
        'User-Agent' = 'spicetify-updater'; 'Accept' = 'application/vnd.github+json' }
    $version = $rel.tag_name.TrimStart('v')
    $body = [string](Get-Field $rel 'body')
    $tested = [regex]::Match($body, 'Spotify for \*\*Windows[^*]*\*\*:\s*`([\d.]+)`\s*->\s*`([\d.]+)`')
    $name = "spicetify-$version-windows-$Arch.zip"
    $asset = @($rel.assets | Where-Object { $_.name -eq $name }) | Select-Object -First 1
    return [pscustomobject]@{
        version = $version; asset = $asset
        min = if ($tested.Success) { $tested.Groups[1].Value } else { $null }
        max = if ($tested.Success) { $tested.Groups[2].Value } else { $null }
    }
}

function Test-Tested($Release, [string]$Spotify) {
    # $true/$false when the release notes list a range, $null when unknown.
    if (-not $Release -or -not $Release.min) { return $null }
    $v = ConvertTo-VersionTuple $Spotify
    return ((ConvertTo-VersionTuple $Release.min) -le $v) -and ($v -le (ConvertTo-VersionTuple $Release.max))
}

function Update-Cli($Release) {
    # Install a newer Spicetify from its GitHub release, checksum-verified. Not
    # `spicetify upgrade`: when that installs a new version it also re-applies and
    # restarts Spotify on its own, which would skip the health check below.
    $current = Get-CliVersion
    if ((ConvertTo-VersionTuple $Release.version) -le (ConvertTo-VersionTuple $current)) {
        Write-Log "Spicetify $current is the latest"
        return
    }
    $digest = [string](Get-Field $Release.asset 'digest')
    if (-not $digest.StartsWith('sha256:')) {
        Write-Log "Spicetify $($Release.version) has no checksummed Windows download; staying on $current"
        return
    }
    $zip = Join-Path $env:TEMP ("spicetify-updater-" + [guid]::NewGuid() + '.zip')
    try {
        Invoke-WebRequest -Uri $Release.asset.browser_download_url -OutFile $zip -UseBasicParsing -TimeoutSec 120 -Headers @{ 'User-Agent' = 'spicetify-updater' }
        if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLower() -ne $digest.Substring(7).ToLower()) {
            Write-Log "Checksum mismatch on the Spicetify $($Release.version) download; staying on $current"
            return
        }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $root = [IO.Path]::GetFullPath($SpicetifyDir).TrimEnd('\') + '\'
        $archive = [IO.Compression.ZipFile]::OpenRead($zip)
        try {
            foreach ($entry in $archive.Entries) {
                $dest = [IO.Path]::GetFullPath((Join-Path $root $entry.FullName))
                if (-not $dest.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "unsafe path in Spicetify download: $($entry.FullName)"
                }
            }
            foreach ($entry in $archive.Entries) {
                $dest = [IO.Path]::GetFullPath((Join-Path $root $entry.FullName))
                if (-not $entry.Name) { $null = New-Item -ItemType Directory -Force -Path $dest; continue }
                $null = New-Item -ItemType Directory -Force -Path (Split-Path $dest)
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)
            }
        } finally { $archive.Dispose() }
        Write-Log "Upgraded Spicetify $current -> $(Get-CliVersion)"
    } finally {
        Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------- health check
#
# Spotify is started once with a debug port, and the page itself is asked
# whether Spicetify loaded and the UI rendered. That catches the black-window
# failure, which `spicetify apply` happily reports as a success. Spotify is
# quit again afterwards so the debug port never stays open.

$ReadyJs = @'
new Promise((resolve) => {
  const started = Date.now();
  const probe = () => {
    const S = window.Spicetify;
    // <main> and data-testid hooks, not class names: Spotify renames classes between versions
    const main = document.querySelector("main");
    return {
      wrapper: !!S,
      platform: !!(S && S.Platform && S.Platform.version),
      player: !!(S && S.Player && typeof S.Player.togglePlay === "function"),
      ui: !!main && main.getElementsByTagName("*").length > 40 &&
          !!document.querySelector('[data-testid="now-playing-bar"]'),
    };
  };
  const tick = () => {
    const s = probe();
    const ok = s.wrapper && s.platform && s.player && s.ui;
    if (ok || Date.now() - started > TIMEOUT_MS) {
      resolve(Object.assign({ ok, ms: Date.now() - started,
        spotify: (window.Spicetify && Spicetify.Platform && Spicetify.Platform.version) || null }, s));
    } else {
      setTimeout(tick, 500);  // bounded: ends at TIMEOUT_MS
    }
  };
  tick();
})
'@

function Get-FreePort {
    $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}

function Find-XpuiPage([int]$Port, [datetime]$Deadline) {
    # Wait for Spotify to open its debug port and main page (startup, so bounded).
    # Returns @(websocket url or $null, what was last seen).
    $seen = 'nothing yet'
    while ((Get-Date) -lt $Deadline) {
        try {
            # Not wrapped in @(): PowerShell 5.1 emits a JSON array as one object,
            # so @() would make a one-item list holding the whole array.
            $targets = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/list" -UseBasicParsing -TimeoutSec 2
            foreach ($t in $targets) {
                if ($t.type -eq 'page' -and [string]$t.url -like '*xpui*' -and (Get-Field $t 'webSocketDebuggerUrl')) {
                    return @($t.webSocketDebuggerUrl, 'page found')
                }
            }
            $seen = 'targets: ' + (($targets | ForEach-Object { "$($_.type) $(([string]$_.url).Substring(0, [Math]::Min(50, ([string]$_.url).Length)))" }) -join ', ')
        } catch {
            $seen = $_.Exception.Message  # usually: port not open yet
        }
        Start-Sleep -Milliseconds 500
    }
    return @($null, $seen)
}

function Invoke-PageScript([string]$WsUrl, [string]$Expression, [datetime]$Deadline) {
    $seconds = [Math]::Max(1, ($Deadline - (Get-Date)).TotalSeconds) + 5
    $cts = New-Object Threading.CancellationTokenSource ([TimeSpan]::FromSeconds($seconds))
    $ws = New-Object Net.WebSockets.ClientWebSocket
    try {
        # $null = : these Tasks are really Task<VoidTaskResult>, so GetResult() returns an
        # empty struct that would otherwise end up in this function's output.
        $null = $ws.ConnectAsync([Uri]$WsUrl, $cts.Token).GetAwaiter().GetResult()
        $request = @{ id = 1; method = 'Runtime.evaluate'
            params = @{ expression = $Expression; awaitPromise = $true; returnByValue = $true } } | ConvertTo-Json -Depth 5 -Compress
        $bytes = [Text.Encoding]::UTF8.GetBytes($request)
        $null = $ws.SendAsync([ArraySegment[byte]]::new($bytes), [Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token).GetAwaiter().GetResult()
        $buffer = New-Object byte[] 65536
        while ($true) {
            $message = New-Object IO.MemoryStream
            do {
                $r = $ws.ReceiveAsync([ArraySegment[byte]]::new($buffer), $cts.Token).GetAwaiter().GetResult()
                if ($r.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Close) { throw 'DevTools closed the connection' }
                $message.Write($buffer, 0, $r.Count)
            } until ($r.EndOfMessage)
            $reply = [Text.Encoding]::UTF8.GetString($message.ToArray()) | ConvertFrom-Json
            if ((Get-Field $reply 'id') -ne 1) { continue }
            $err = Get-Field $reply 'error'
            if ($err) { throw "page not ready: $($err.message)" }  # e.g. the page reloaded mid-check
            $exception = Get-Field $reply.result 'exceptionDetails'
            if ($exception) { throw "page not ready: $($exception.text)" }
            return $reply.result.result.value
        }
    } finally {
        $ws.Dispose()
        $cts.Dispose()
    }
}

function Test-Health {
    $port = Get-FreePort
    Start-Spotify -Arguments "--remote-debugging-port=$port" -Hidden
    $deadline = (Get-Date).AddSeconds($ReadyTimeout)
    $seen = 'nothing yet'
    try {
        while ((Get-Date) -lt $deadline) {
            $found = Find-XpuiPage $port $deadline
            $wsUrl = $found[0]
            $seen = $found[1]
            if (-not $wsUrl) { break }
            $remainingMs = [int]([Math]::Max(1, ($deadline - (Get-Date)).TotalSeconds) * 1000)
            try {
                $result = Invoke-PageScript $wsUrl ($ReadyJs.Replace('TIMEOUT_MS', [string]$remainingMs)) $deadline
            } catch {
                Write-Log "  page not ready yet ($($_.Exception.Message)); checking again"
                Start-Sleep -Seconds 1
                continue
            }
            return @([bool](Get-Field $result 'ok'), $result)
        }
        $main = Get-SpotifyMain
        $state = if ($main) { "running (pid $($main.Id))" } else { 'not running' }
        Write-Log "  no page to check. Last seen: $seen. Spotify: $state"
        return @($false, [pscustomobject]@{ error = 'Spotify never opened its page for checking'; seen = $seen; process = $state })
    } finally {
        Stop-Spotify
    }
}

function Get-Description($Detail) {
    $err = Get-Field $Detail 'error'
    if ($err) { return $err }
    $problems = @()
    if (-not (Get-Field $Detail 'wrapper')) { $problems += "Spicetify didn't load" }
    if (-not (Get-Field $Detail 'platform')) { $problems += "Spicetify couldn't hook into Spotify" }
    if (-not (Get-Field $Detail 'player')) { $problems += 'the player controls were missing' }
    if (-not (Get-Field $Detail 'ui')) { $problems += "Spotify's window stayed blank" }
    if ($problems) { return $problems -join '; ' }
    return 'the check failed'
}

function Get-LastError([string]$Out) {
    $lines = @($Out -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $errors = @($lines | Where-Object { $_ -match 'error' })
    if ($errors) { return $errors[-1] }
    if ($lines) { return $lines[-1] }
    return 'no output'
}

# ---------------------------------------------------------------- the flow

function Send-Notification([string]$Title, [string]$Body) {
    Write-Log "Notify: $Title / $Body"
    try {
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
        # title and body are escaped, never pasted into the XML as markup
        $xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>$([Security.SecurityElement]::Escape($Title))</text>" +
            "<text>$([Security.SecurityElement]::Escape($Body))</text><text placement='attribution'>Spicetify Updater</text></binding></visual></toast>")
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($ToastAppId).Show(
            [Windows.UI.Notifications.ToastNotification]::new($xml))
    } catch {
        Write-Log "  notification failed: $($_.Exception.Message)"
    }
}

function Invoke-Rollback($State, [string]$Spotify, $Cli, $Tested, [bool]$Relaunch, [string]$Reason) {
    Write-Log "Rolling back: $Reason"
    Stop-Spotify
    if ((Get-AppsStatus) -eq 'applied') { $null = Invoke-Spicetify @('restore', '-n') }
    if ((Get-AppsStatus) -eq 'mixed') { Remove-PatchedApp }
    if ((Get-AppsStatus) -ne 'stock') {
        Save-Result $State 'broken' $Spotify $Cli $Reason
        Send-Notification 'Spotify needs reinstalling' ("Spicetify couldn't be undone cleanly. Download Spotify again from spotify.com/download. " +
            "Details are in $LogFile")
        return 1
    }
    if ($Relaunch) { Start-Spotify }
    Set-Field $State 'waiting' ([pscustomobject]@{ spotify = $Spotify; spicetify = $Cli; reason = $Reason; at = (Get-Now) })
    Save-Result $State 'rolled-back' $Spotify $Cli $Reason
    $title = if ($Tested -eq $false) { "Spicetify doesn't support Spotify $Spotify yet" } else { "Spicetify didn't work on Spotify $Spotify" }
    Send-Notification $title "Spotify is back to normal without it ($Reason). It'll try again when a new Spicetify comes out."
    return 1
}

function Invoke-Apply($State, [bool]$Manual) {
    $spotify = Get-SpotifyVersion
    $main = Get-SpotifyMain
    if ($main -and -not $Manual -and (Get-Uptime $main) -gt $BusyUptime) {
        Send-Notification "Spotify updated to $spotify" 'Spicetify will be re-applied when you next quit Spotify.'
        Write-Log 'Spotify has been open a while, so you may be listening. Waiting for you to quit it.'
        $main.WaitForExit()
        Start-Sleep -Seconds 5  # Spotify's own updater sometimes relaunches it straight away
        return (Invoke-Decide (Read-State) $false $false)
    }
    $relaunch = [bool]$main
    if ($main) { Stop-Spotify }

    $cli = Get-CliVersion
    $tested = $null
    try {
        $rel = $null
        try { $rel = Get-LatestRelease }
        catch { Write-Log "Couldn't reach GitHub ($($_.Exception.Message)); using the installed Spicetify" }
        if ($rel) { Update-Cli $rel }
        $cli = Get-CliVersion
        $tested = Test-Tested $rel $spotify
        $note = 'of unknown support'
        if ($tested -eq $true) { $note = "on Spicetify's tested list" }
        if ($tested -eq $false) { $note = "newer than Spicetify's tested list ($($rel.min) to $($rel.max))" }
        Write-Log "Spotify $spotify is $note"

        if (-not (Confirm-Recorded $spotify)) {
            return (Invoke-Rollback $State $spotify $cli $tested $relaunch "Spotify didn't record its new version (prefs still say $(Get-LaunchedVersion))")
        }

        # A Spotify update leaves its new .spa files next to the old Spicetify folders
        # ('mixed'). Those .spa files are what to back up. Restoring first would put the
        # old Spotify's files back, and Spicetify refuses to (its backup is outdated).
        $steps = if ((Get-AppsStatus) -eq 'applied') { @('restore', 'backup', 'apply') } else { @('backup', 'apply') }
        $run = Invoke-Spicetify ($steps + '-n')
        if ($run[0] -ne 0) {
            return (Invoke-Rollback $State $spotify $cli $tested $relaunch (Get-LastError $run[1]))
        }

        $check = Test-Health
        Write-Log ('Health check: ' + ($check[1] | ConvertTo-Json -Compress))
        if (-not $check[0]) {
            return (Invoke-Rollback $State $spotify $cli $tested $relaunch (Get-Description $check[1]))
        }
    } catch {
        Write-Log ($_ | Out-String)
        return (Invoke-Rollback $State $spotify $cli $tested $relaunch "unexpected error: $($_.Exception.Message)")
    }

    if ($relaunch) { Start-Spotify }
    Set-Field $State 'good' ([pscustomobject]@{ spotify = $spotify; spicetify = $cli; at = (Get-Now) })
    if (Get-Field $State 'waiting') { $State.PSObject.Properties.Remove('waiting') }
    Save-Result $State 'applied' $spotify $cli
    $extra = if ($tested -eq $false) { " Spotify is newer than Spicetify's tested list, but it loaded fine." } else { '' }
    Send-Notification 'Spicetify is back' "Spotify $spotify with Spicetify $cli.$extra"
    return 0
}

function Invoke-Decide($State, [bool]$Manual, [bool]$Settle = $true) {
    if (-not (Test-Path $SpotifyExe)) {
        Write-Log "Spotify isn't installed"
        return 0
    }
    if ($Settle -and ((Get-Date) - (Get-Item -LiteralPath $SpotifyExe).LastWriteTime).TotalSeconds -lt 120) {
        Write-Log "Spotify was just updated; giving its installer a moment"
        Start-Sleep -Seconds $SettleSeconds
    }

    $spotify = Get-SpotifyVersion
    $apps = Get-AppsStatus
    $suffix = if ($Manual) { ' (apply-now)' } else { '' }
    Write-Log "Spotify $spotify, app files $apps, Spicetify $(Get-CliVersion)$suffix"
    if (-not $Manual -and (Test-Path $PauseFile)) {
        Write-Log 'Paused, so not touching anything'
        return 0
    }
    if ($Manual) { return (Invoke-Apply $State $true) }

    $good = Get-Field $State 'good'
    if ($apps -eq 'applied') {
        if ((Get-Field $good 'spotify') -ne $spotify) {  # e.g. applied by hand
            Set-Field $State 'good' ([pscustomobject]@{ spotify = $spotify; spicetify = (Get-CliVersion); at = (Get-Now) })
            if (Get-Field $State 'waiting') { $State.PSObject.Properties.Remove('waiting') }
            Save-State $State
        }
        Write-Log 'Spicetify is already applied'
        return 0
    }
    if ($apps -eq 'invalid') {
        Save-Result $State 'broken' $spotify
        Send-Notification 'Spotify looks broken' 'Its app files are missing. Download Spotify again from spotify.com/download.'
        return 1
    }
    if ($apps -eq 'stock' -and (Get-Field $good 'spotify') -eq $spotify) {
        Write-Log ("Spotify $spotify had Spicetify before and is stock now, so it was probably restored on purpose. " +
            'Run apply-now to put it back.')
        return 0
    }

    $waiting = Get-Field $State 'waiting'
    if ($waiting -and (Get-Field $waiting 'spotify') -eq $spotify) {
        try { $rel = Get-LatestRelease }
        catch {
            Write-Log "Couldn't check for a new Spicetify ($($_.Exception.Message))"
            return 0
        }
        if ($rel.version -eq (Get-Field $waiting 'spicetify')) {
            Write-Log "Still waiting for a Spicetify newer than $($rel.version) for Spotify $spotify"
            return 0
        }
        Write-Log "Spicetify $($rel.version) is out; trying again"
    }
    return (Invoke-Apply $State $false)
}

function Show-Status {
    $installed = Test-Path $SpotifyExe
    $out = [ordered]@{
        spotify = if ($installed) { Get-SpotifyVersion } else { $null }
        app_files = if ($installed) { Get-AppsStatus } else { $null }
        spicetify = if (Test-Path $Spicetify) { Get-CliVersion } else { $null }
        paused = Test-Path $PauseFile
    }
    $state = Read-State
    foreach ($p in $state.PSObject.Properties) { $out[$p.Name] = $p.Value }
    [pscustomobject]$out | ConvertTo-Json -Depth 5
}

# ---------------------------------------------------------------- main

# Dot-sourcing (`. .\updater.ps1`) only defines the functions above. CI uses that
# to check the DevTools code against a real Spotify page.
if ($MyInvocation.InvocationName -eq '.') { return }

$null = New-Item -ItemType Directory -Force -Path $Support
switch ($Command) {
    'status' { Show-Status; exit 0 }
    'pause' {
        $null = New-Item -ItemType File -Force -Path $PauseFile
        Write-Output "Paused. Spicetify won't be re-applied automatically until you run: resume"
        exit 0
    }
    'resume' {
        Remove-Item -LiteralPath $PauseFile -Force -ErrorAction SilentlyContinue
        Write-Output 'Resumed.'
        exit 0
    }
    { $_ -in 'run', 'apply-now' } { break }
    default {
        Write-Output 'Usage: updater.ps1 run | apply-now | status | pause | resume'
        exit 2
    }
}

Limit-Log
$lock = New-Object Threading.Mutex($false, 'Local\SpicetifyUpdater')
$owned = $false
try {
    try { $owned = $lock.WaitOne(0) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) {
        Write-Log 'Another run is already going'
        exit 0
    }
    exit (Invoke-Decide (Read-State) ($Command -eq 'apply-now'))
} catch {
    Write-Log ($_ | Out-String)
    Send-Notification 'Spicetify Updater hit an error' "Details are in $LogFile"
    exit 1
} finally {
    if ($owned) { $lock.ReleaseMutex() }
    $lock.Dispose()
}
