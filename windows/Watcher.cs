// Spicetify Updater's background watcher for Windows.
//
// install.ps1 compiles this into "Spicetify Updater.exe" with the C# compiler
// that ships inside Windows (.NET Framework 4), so nothing needs downloading or
// signing, and registers it to start at sign-in. It is a windowless app that
// sleeps until something happens, then runs updater.ps1 hidden:
//
//   - at sign-in: catches updates that landed while you were signed out
//   - when Spotify.exe changes: what a Spotify update does (Spicetify never
//     touches that file). A file system event, not a polling loop.
//   - daily at 12:00: only does anything while waiting for Spicetify to
//     support a new Spotify. GitHub can't notify a PC, so this is the one
//     check on a timer. Otherwise updater.ps1 exits without touching the network.
//
// Written for C# 5, the version that compiler understands.
using System;
using System.Diagnostics;
using System.IO;
using System.Threading;

static class Watcher
{
    static readonly string Support = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Spicetify Updater");
    static readonly string Script = Path.Combine(Support, "updater.ps1");
    static readonly string SpotifyDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "Spotify");
    static readonly object Gate = new object();
    static Timer settle;
    static Timer daily;
    static FileSystemWatcher spotify;

    static void Main()
    {
        bool first;
        using (var single = new Mutex(true, @"Local\SpicetifyUpdaterWatcher", out first))
        {
            if (!first) return;  // already running
            Watch();
            daily = new Timer(delegate { RunUpdater(); ScheduleDaily(); }, null, Timeout.Infinite, Timeout.Infinite);
            ScheduleDaily();
            RunUpdater();  // sign-in run
            Thread.Sleep(Timeout.Infinite);
        }
    }

    static void Watch()
    {
        if (!Directory.Exists(SpotifyDir)) return;  // no Spotify yet: the sign-in and daily runs still happen
        spotify = new FileSystemWatcher(SpotifyDir, "Spotify.exe");
        spotify.NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.FileName | NotifyFilters.Size;
        spotify.Changed += delegate { Soon(); };
        spotify.Created += delegate { Soon(); };
        spotify.Renamed += delegate { Soon(); };
        spotify.EnableRaisingEvents = true;
    }

    // An update writes Spotify.exe in several steps, so wait until it has been
    // quiet for 5 s. updater.ps1 then waits another 15 s for the rest of the files.
    static void Soon()
    {
        lock (Gate)
        {
            if (settle == null) settle = new Timer(delegate { RunUpdater(); }, null, 5000, Timeout.Infinite);
            else settle.Change(5000, Timeout.Infinite);
        }
    }

    static void ScheduleDaily()
    {
        DateTime now = DateTime.Now;
        DateTime next = now.Date.AddHours(12);
        if (next <= now) next = next.AddDays(1);
        daily.Change((long)(next - now).TotalMilliseconds, Timeout.Infinite);
    }

    // One run at a time; updater.ps1 also holds its own lock.
    static readonly object Running = new object();

    static void RunUpdater()
    {
        lock (Running)
        {
            if (!File.Exists(Script)) return;
            var psi = new ProcessStartInfo(
                Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe"),
                "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + Script + "\" run");
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WorkingDirectory = Support;
            try
            {
                using (var p = Process.Start(psi)) p.WaitForExit();
            }
            catch (Exception e)
            {
                try
                {
                    File.AppendAllText(Path.Combine(Support, "updater.log"),
                        DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + " Watcher couldn't start updater.ps1: " + e.Message + "\r\n");
                }
                catch (IOException) { }
            }
        }
    }
}
