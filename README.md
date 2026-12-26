# Spicetify Updater

Puts Spicetify back after Spotify updates itself, checks it actually works,
and puts Spotify back to normal if it doesn't. For macOS, and for Windows as a
beta ([Windows](#windows-beta)).

Spotify updates wipe Spicetify, so after every update your theme and
extensions vanish until you run `spicetify apply` again. This does that for
you, in the background, without ever leaving Spotify broken.

No telemetry: the only network request is to GitHub's public releases page
for Spicetify.

Everything from here down to [Windows](#windows-beta) is about the Mac version.

## Requirements

- macOS 13 or later, with Spotify installed in `/Applications`.
- Spicetify installed the usual way, in `~/.spicetify`
  ([spicetify.app](https://spicetify.app/docs/getting-started)), and applied
  once by hand.
- Apple's Command Line Tools, for `swiftc` and `python3`. If you don't have
  them, run `xcode-select --install`.

## What happens when Spotify updates

1. A LaunchAgent watches `/Applications/Spotify.app/Contents/Info.plist`. An
   update replaces that file, and Spicetify never touches it. It waits 15 s so
   Spotify's own installer can finish.
2. If Spotify has been open for more than 3 minutes, you might be listening. It
   sends a notification and waits for you to quit Spotify. The wait is a kernel
   exit event, not a polling loop. If Spotify only just opened (the usual case
   right after an update), it quits Spotify straight away.
3. Installs a newer Spicetify from its GitHub release if one exists, checking
   the release's SHA-256. It doesn't use `spicetify upgrade`, because that
   re-applies and restarts Spotify on its own.
4. Reads the "Spotify for macOS: a -> b" tested range from the release notes.
   An out-of-range Spotify is still tried, but the result is double-checked.
5. Runs `spicetify backup apply -n`.
6. **Health check.** Opens Spotify hidden with a one-off debug port on
   127.0.0.1 and asks the page whether Spicetify loaded, hooked into Spotify, and
   the UI rendered (`<main>` plus the now-playing bar). This catches the
   black-window failure that `spicetify apply` reports as a success. Spotify is
   then quit so the port doesn't stay open.
7. Pass: reopens Spotify if it was open before and sends a notification.
   Fail: `spicetify restore`, checks Spotify is stock again, reopens it, sends a
   notification, and waits until a newer Spicetify comes out before trying
   again.

## Install

```bash
git clone https://github.com/Biilow/spicetify-updater.git
cd spicetify-updater
./install.sh
```

Then turn on **Spicetify Updater** in System Settings > Privacy & Security >
App Management. macOS blocks background jobs from writing inside Spotify.app,
which is why a small app (`~/Applications/Spicetify Updater.app`) runs the
script instead of python directly. The app is ad-hoc signed, so rebuilding it
makes macOS forget the grant. `install.sh` only rebuilds it when
`launcher/` changes. Editing `updater.py` and re-running `install.sh` keeps the
grant.

Like granting Terminal App Management, anything that can edit `updater.py` or
`~/.spicetify/spicetify` (both owned by your user) runs with this permission.

## Commands

```bash
P="$HOME/Library/Application Support/Spicetify Updater/updater.py"
/usr/bin/python3 -I "$P" status      # JSON: versions, app files, last result
/usr/bin/python3 -I "$P" pause       # stop automatic re-applying
/usr/bin/python3 -I "$P" resume
launchctl kickstart "gui/$(id -u)/io.github.biilow.spicetify-updater"   # run the agent now
```

`apply-now` re-applies immediately, quitting and reopening Spotify. Run it
through the agent's app, or from a terminal that has App Management itself.

## Triggers

- **Info.plist changes**: a Spotify update.
- **Login**: catches updates that landed while you were logged out.
- **Daily at 12:00**: only does anything while waiting for Spicetify to
  support a new Spotify. GitHub can't notify a Mac, so this is the one check on
  a timer. Otherwise it exits without touching the network.

If Spotify is stock at a version that had Spicetify before, it assumes you ran
`spicetify restore` on purpose and leaves it alone.

## Files

| Path | What |
|---|---|
| `~/Applications/Spicetify Updater.app` | launcher, holds the App Management grant |
| `~/Library/Application Support/Spicetify Updater/` | installed `updater.py`, `state.json`, `paused` flag |
| `~/Library/LaunchAgents/io.github.biilow.spicetify-updater.plist` | the agent |
| `~/Library/Logs/Spicetify Updater.log` | log, trimmed at 2 MB |

Notifications go through `osascript`, so they show Script Editor's icon.
Native ones would need a paid Apple developer certificate, because
Notification Center won't register ad-hoc-signed apps.

`./uninstall.sh` removes everything above except the log and leaves Spotify
and Spicetify as they are.

## Windows (beta)

The same job and the same safety net, in one 50 KB exe. While nothing happens it
sits at about 0.5 MB of memory and no CPU.

Every change runs end to end on a GitHub Windows runner
([CI](https://github.com/Biilow/spicetify-updater/actions/workflows/windows.yml)),
as a normal non-admin user. CI can't sign in to Spotify, so the passing health
check was tested by hand: Windows 10, signed in, on the files a real Spotify
1.3.0 to 1.3.14 update left behind. Treat it as a beta, and open an issue if
anything looks off.

### Requirements

- Windows 10 or 11, with the regular Spotify from
  [spotify.com/download](https://www.spotify.com/download), which installs to
  `%APPDATA%\Spotify`. The Microsoft Store version isn't supported: Windows
  keeps its files read-only, so Spicetify can't stay applied.
- Spicetify installed the usual way, in `%LOCALAPPDATA%\spicetify`
  ([spicetify.app](https://spicetify.app/docs/getting-started)), and applied
  once by hand.
- 64-bit Windows, and no admin rights. It uses the Windows PowerShell 5.1 that
  comes with Windows.

### Install

Download `Spicetify Updater.exe` from
[Releases](https://github.com/Biilow/spicetify-updater/releases) and double-click
it. It copies itself into your AppData, starts, and starts again whenever you sign
in. If Spicetify isn't applied yet, it applies it straight away.

The exe isn't signed (certificates cost money), so Windows may say it protected
your PC: More info > Run anyway. Or build it yourself with
[Zig](https://ziglang.org/download), used only as a C compiler:

```powershell
git clone https://github.com/Biilow/spicetify-updater.git
cd spicetify-updater
powershell -ExecutionPolicy Bypass -File .\windows\build.ps1   # makes dist\Spicetify Updater.exe
```

**Update:** double-click a newer exe and pick Update.
**Uninstall:** Settings > Apps, or double-click the exe and pick Uninstall. It
leaves Spotify and Spicetify as they are.

For scripts: `--install` and `--uninstall`, with `--quiet` for no message boxes.

### How it differs from the Mac version

The steps are the same as in
[What happens when Spotify updates](#what-happens-when-spotify-updates). The
differences:

- The trigger is the watcher seeing `Spotify.exe` change, which is what a
  Spotify update does. It waits for 5 s of quiet, then the updater waits
  another 15 s for the rest of the files.
- Spotify is quit by closing its window. If it's in the tray, or hasn't closed
  after 15 s, its processes are ended.
- Spotify is opened minimized for the version step and the health check.
- Notifications are Windows notifications, shown under Windows PowerShell's
  name.

### Commands

```powershell
$P = "$env:LOCALAPPDATA\Spicetify Updater\updater.ps1"
powershell -ExecutionPolicy Bypass -File $P status      # JSON: versions, app files, last result
powershell -ExecutionPolicy Bypass -File $P pause       # stop automatic re-applying
powershell -ExecutionPolicy Bypass -File $P resume
powershell -ExecutionPolicy Bypass -File $P apply-now   # re-apply now, quitting and reopening Spotify
```

### Triggers

The exe sleeps until Windows wakes it. It starts PowerShell only when:

- **Spotify.exe changes**: a Spotify update. A file system event, not a timer.
- **You sign in and Spicetify isn't applied**, or Spotify.exe changed since the
  last run: an update landed while you were signed out.
- **It's 12:00 and it's waiting for Spicetify to support a new Spotify.** The timer
  doesn't exist otherwise.

### Files

| Path | What |
|---|---|
| `%LOCALAPPDATA%\Spicetify Updater\Spicetify Updater.exe` | the app: installer, watcher and uninstaller |
| `%LOCALAPPDATA%\Spicetify Updater\updater.ps1` | the updater |
| `%LOCALAPPDATA%\Spicetify Updater\state.json`, `paused` | last result, pause flag |
| `%LOCALAPPDATA%\Spicetify Updater\updater.log` | log, trimmed at 2 MB |
| `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, value `Spicetify Updater` | starts it at sign-in |
| `HKCU\Software\Microsoft\Windows\CurrentVersion\Uninstall\Spicetify Updater` | its entry in Settings > Apps |

Uninstalling removes all of the above, log included.

Anything that can edit `updater.ps1` or `spicetify.exe` (both owned by your
user) runs as you, as on the Mac. Nothing extra is granted, because Spotify
lives in your own AppData. If your organisation sets PowerShell's execution
policy through Group Policy, that overrides `-ExecutionPolicy Bypass` and the
watcher can't run the updater.

## License

MIT
