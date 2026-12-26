// Spicetify Updater for Windows: installer, uninstaller and background watcher
// in one small native exe. build.ps1 compiles it, with updater.ps1 inside.
//
//   double-click   installs, or offers Update / Uninstall if already installed
//   --watch        the background part, started at sign-in
//   --install      install without asking     (add --quiet for no message boxes)
//   --uninstall    uninstall without asking   (same)
//
// The watcher sleeps in WaitForMultipleObjects and does nothing until Windows
// wakes it. It starts updater.ps1 only when:
//
//   - Spotify.exe changed, which is what a Spotify update does (Spicetify never
//     touches that file)
//   - it starts at sign-in and Spicetify isn't applied, or Spotify.exe is newer
//     than the last recorded result: an update landed while you were signed out
//   - it's noon and updater.ps1 is waiting for a new Spicetify release. GitHub
//     can't notify a PC, so that is the one check on a timer, and the timer only
//     exists while something is waiting.
//
// No C runtime, and the watcher only needs kernel32: everything the installer
// uses (dialogs, registry) is loaded on demand, so it never costs the watcher.
#define WIN32_LEAN_AND_MEAN
#define UNICODE
#define _UNICODE
#include <windows.h>
#include <commctrl.h>
#include <tlhelp32.h>

#define NAME L"Spicetify Updater"
#define RUN_KEY L"Software\\Microsoft\\Windows\\CurrentVersion\\Run"
#define ARP_KEY L"Software\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\" NAME
#define PATH_MAX_W 1024
#define QUIET_MS 5000  // Spotify.exe must be left alone this long; updater.ps1 then waits another 15 s

static WCHAR gSupport[PATH_MAX_W], gExe[PATH_MAX_W], gScript[PATH_MAX_W], gState[PATH_MAX_W];
static WCHAR gRoaming[PATH_MAX_W], gSpotifyDir[PATH_MAX_W], gSpotifyExe[PATH_MAX_W], gSpicetify[PATH_MAX_W];
static BOOL gQuiet;

// Path buffers are static, not on the stack: everything here runs on one thread,
// and large stack frames would need a helper from the C runtime.

// The compiler may turn loops into calls to these, and there is no C runtime.
void *memset(void *d, int c, size_t n) { volatile BYTE *p = d; while (n--) *p++ = (BYTE)c; return d; }
void *memcpy(void *d, const void *s, size_t n) { volatile BYTE *p = d; const BYTE *q = s; while (n--) *p++ = *q++; return d; }

// ---------------------------------------------------------------- helpers

static BOOL Join(WCHAR *out, const WCHAR *a, const WCHAR *b) {
    if (lstrlenW(a) + lstrlenW(b) >= PATH_MAX_W) return FALSE;
    lstrcpyW(out, a);
    lstrcatW(out, b);
    return TRUE;
}

static BOOL Exists(const WCHAR *path) { return GetFileAttributesW(path) != INVALID_FILE_ATTRIBUTES; }

static BOOL InitPaths(void) {
    static WCHAR local[PATH_MAX_W];
    DWORD a = GetEnvironmentVariableW(L"LOCALAPPDATA", local, PATH_MAX_W);
    DWORD b = GetEnvironmentVariableW(L"APPDATA", gRoaming, PATH_MAX_W);
    return a && a < PATH_MAX_W && b && b < PATH_MAX_W
        && Join(gSupport, local, L"\\" NAME)
        && Join(gExe, gSupport, L"\\" NAME L".exe")
        && Join(gScript, gSupport, L"\\updater.ps1")
        && Join(gState, gSupport, L"\\state.json")
        && Join(gSpicetify, local, L"\\spicetify\\spicetify.exe")
        && Join(gSpotifyDir, gRoaming, L"\\Spotify")
        && Join(gSpotifyExe, gSpotifyDir, L"\\Spotify.exe");
}

// When a file was last written; 0 if it isn't there.
static ULONGLONG Written(const WCHAR *path) {
    WIN32_FILE_ATTRIBUTE_DATA d;
    if (!GetFileAttributesExW(path, GetFileExInfoStandard, &d)) return 0;
    return ((ULONGLONG)d.ftLastWriteTime.dwHighDateTime << 32) | d.ftLastWriteTime.dwLowDateTime;
}

static void Log(const WCHAR *message) {
    static WCHAR path[PATH_MAX_W], line[512];
    static char utf8[1536];
    SYSTEMTIME t;
    DWORD n;
    if (!Join(path, gSupport, L"\\updater.log")) return;
    GetLocalTime(&t);
    WCHAR *p = line;
    GetDateFormatW(LOCALE_INVARIANT, 0, &t, L"yyyy-MM-dd ", p, 16);
    p += lstrlenW(p);
    GetTimeFormatW(LOCALE_INVARIANT, 0, &t, L"HH:mm:ss ", p, 16);
    p += lstrlenW(p);
    lstrcpynW(p, message, 400);
    lstrcatW(p, L"\r\n");
    int len = WideCharToMultiByte(CP_UTF8, 0, line, -1, utf8, sizeof utf8, NULL, NULL) - 1;
    HANDLE f = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (f == INVALID_HANDLE_VALUE) return;
    if (len > 0) WriteFile(f, utf8, (DWORD)len, &n, NULL);
    CloseHandle(f);
}

// Starts a hidden program. Returns its process handle, or NULL. The priority is
// set explicitly because Spotify, started by updater.ps1, inherits a lowered one.
static HANDLE Spawn(const WCHAR *exe, WCHAR *commandLine, const WCHAR *directory) {
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof si);
    si.cb = sizeof si;
    if (!CreateProcessW(exe, commandLine, NULL, NULL, FALSE, CREATE_NO_WINDOW | NORMAL_PRIORITY_CLASS, NULL, directory, &si, &pi)) return NULL;
    CloseHandle(pi.hThread);
    return pi.hProcess;
}

// ---------------------------------------------------------------- watcher

// Same rule as Spicetify and updater.ps1: only folders in Apps means applied.
static BOOL Applied(void) {
    static WCHAR pattern[PATH_MAX_W];
    WIN32_FIND_DATAW f;
    BOOL folder = FALSE, spa = FALSE;
    if (!Join(pattern, gSpotifyDir, L"\\Apps\\*")) return FALSE;
    HANDLE h = FindFirstFileW(pattern, &f);
    if (h == INVALID_HANDLE_VALUE) return FALSE;
    do {
        int n = lstrlenW(f.cFileName);
        if (f.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            if (lstrcmpW(f.cFileName, L".") && lstrcmpW(f.cFileName, L"..")) folder = TRUE;
        } else if (n > 4 && !lstrcmpiW(f.cFileName + n - 4, L".spa")) spa = TRUE;
    } while (FindNextFileW(h, &f));
    FindClose(h);
    return folder && !spa;
}

// True while updater.ps1 is waiting for a new Spicetify release: state.json then
// has a "waiting" key. Quotes inside JSON values are escaped, so "waiting": can
// only be the key.
static BOOL WaitingForRelease(void) {
    static const char key[] = "\"waiting\":";
    static char text[16384];
    DWORD n = 0;
    HANDLE f = CreateFileW(gState, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, 0, NULL);
    if (f == INVALID_HANDLE_VALUE) return FALSE;
    if (!ReadFile(f, text, sizeof text, &n, NULL)) n = 0;
    CloseHandle(f);
    for (DWORD i = 0; i + sizeof key - 1 <= n; i++) {
        DWORD k = 0;
        while (k < sizeof key - 1 && text[i + k] == key[k]) k++;
        if (k == sizeof key - 1) return TRUE;
    }
    return FALSE;
}

// Runs updater.ps1 and waits for it.
static void RunUpdater(void) {
    static WCHAR shell[PATH_MAX_W], line[PATH_MAX_W + 128];
    if (!Exists(gScript)) return;
    UINT n = GetSystemDirectoryW(shell, PATH_MAX_W - 64);
    if (!n || n >= PATH_MAX_W - 64) return;
    lstrcatW(shell, L"\\WindowsPowerShell\\v1.0\\powershell.exe");
    lstrcpyW(line, L"powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"");
    lstrcatW(line, gScript);
    lstrcatW(line, L"\" run");
    HANDLE p = Spawn(shell, line, gSupport);
    if (!p) {
        Log(L"Watcher couldn't start updater.ps1");
        return;
    }
    WaitForSingleObject(p, INFINITE);
    CloseHandle(p);
}

// Watches Spotify's folder, or while Spotify isn't installed, its parent.
static HANDLE WatchSpotify(void) {
    HANDLE h = FindFirstChangeNotificationW(gSpotifyDir, FALSE,
        FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_SIZE | FILE_NOTIFY_CHANGE_LAST_WRITE);
    if (h == INVALID_HANDLE_VALUE) h = FindFirstChangeNotificationW(gRoaming, FALSE, FILE_NOTIFY_CHANGE_DIR_NAME);
    return h;
}

// Sets the timer for the next 12:00 local time. An absolute time, so sleep and
// clock changes don't shift it; one missed while asleep fires on waking.
static void SetNoon(HANDLE timer) {
    SYSTEMTIME local, utc;
    FILETIME ft;
    ULARGE_INTEGER t;
    LARGE_INTEGER due;
    GetLocalTime(&local);
    BOOL tomorrow = local.wHour >= 12;
    local.wHour = 12;
    local.wMinute = local.wSecond = local.wMilliseconds = 0;
    if (tomorrow) {
        SystemTimeToFileTime(&local, &ft);
        t.LowPart = ft.dwLowDateTime;
        t.HighPart = ft.dwHighDateTime;
        t.QuadPart += 24ULL * 60 * 60 * 10000000;
        ft.dwLowDateTime = t.LowPart;
        ft.dwHighDateTime = t.HighPart;
        FileTimeToSystemTime(&ft, &local);
    }
    TzSpecificLocalTimeToSystemTime(NULL, &local, &utc);
    SystemTimeToFileTime(&utc, &ft);
    due.LowPart = ft.dwLowDateTime;
    due.HighPart = (LONG)ft.dwHighDateTime;
    SetWaitableTimer(timer, &due, 0, NULL, NULL, FALSE);
}

static int Watch(void) {
    HANDLE single = CreateMutexW(NULL, TRUE, L"Local\\SpicetifyUpdaterWatcher");
    if (!single || GetLastError() == ERROR_ALREADY_EXISTS) return 0;  // already running

    enum { SPOTIFY, STATE, NOON };
    HANDLE on[3];
    on[SPOTIFY] = WatchSpotify();
    on[STATE] = FindFirstChangeNotificationW(gSupport, FALSE, FILE_NOTIFY_CHANGE_FILE_NAME);  // state.json is replaced by a rename
    on[NOON] = CreateWaitableTimerW(NULL, FALSE, NULL);
    if (on[SPOTIFY] == INVALID_HANDLE_VALUE || on[STATE] == INVALID_HANDLE_VALUE || !on[NOON]) {
        Log(L"Watcher couldn't watch Spotify's folder");
        return 1;
    }

    ULONGLONG seen = Written(gSpotifyExe);
    BOOL run = seen && (!Applied() || Written(gState) < seen);
    BOOL settling = FALSE, waiting = FALSE;
    for (;;) {
        if (run) {
            run = FALSE;
            RunUpdater();
        }
        BOOL now = WaitingForRelease();
        if (now && !waiting) SetNoon(on[NOON]);
        if (!now && waiting) CancelWaitableTimer(on[NOON]);
        waiting = now;

        DWORD woke = WaitForMultipleObjects(3, on, FALSE, settling ? QUIET_MS : INFINITE);
        if (woke == WAIT_OBJECT_0 + SPOTIFY) {
            // Anything in the folder wakes this, so check whether it was Spotify.exe.
            // If the folder itself came or went, watch again from scratch.
            if (!Exists(gSpotifyDir) || !Exists(gSpotifyExe) || !seen || !FindNextChangeNotification(on[SPOTIFY])) {
                FindCloseChangeNotification(on[SPOTIFY]);
                on[SPOTIFY] = WatchSpotify();
                if (on[SPOTIFY] == INVALID_HANDLE_VALUE) return 1;
            }
            ULONGLONG t = Written(gSpotifyExe);
            if (t != seen) {
                seen = t;
                settling = TRUE;  // and start the quiet period again
            }
        } else if (woke == WAIT_OBJECT_0 + STATE) {
            if (!FindNextChangeNotification(on[STATE])) return 1;
        } else if (woke == WAIT_OBJECT_0 + NOON) {
            SetNoon(on[NOON]);
            run = TRUE;
        } else if (woke == WAIT_TIMEOUT) {
            settling = FALSE;
            run = seen != 0;  // 0: Spotify was uninstalled, or its installer isn't done
        } else {
            return 1;
        }
    }
}

// ---------------------------------------------------------------- dialogs and registry, loaded on demand

static FARPROC Load(const WCHAR *dll, const char *function) {
    HMODULE m = LoadLibraryExW(dll, NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    return m ? GetProcAddress(m, function) : NULL;
}

static void Say(const WCHAR *text, UINT icon) {
    int (WINAPI *box)(HWND, LPCWSTR, LPCWSTR, UINT) = (void *)Load(L"user32.dll", "MessageBoxW");
    if (!gQuiet && box) box(NULL, text, NAME, MB_OK | MB_SETFOREGROUND | icon);
}

static int Fail(const WCHAR *text) {
    Log(text);
    Say(text, MB_ICONERROR);
    return 1;
}

static BOOL SetText(const WCHAR *key, const WCHAR *name, const WCHAR *value) {
    LSTATUS (WINAPI *set)(HKEY, LPCWSTR, LPCWSTR, DWORD, LPCVOID, DWORD) = (void *)Load(L"advapi32.dll", "RegSetKeyValueW");
    return set && !set(HKEY_CURRENT_USER, key, name, REG_SZ, value, (DWORD)(lstrlenW(value) + 1) * sizeof(WCHAR));
}

static void SetNumber(const WCHAR *key, const WCHAR *name, DWORD value) {
    LSTATUS (WINAPI *set)(HKEY, LPCWSTR, LPCWSTR, DWORD, LPCVOID, DWORD) = (void *)Load(L"advapi32.dll", "RegSetKeyValueW");
    if (set) set(HKEY_CURRENT_USER, key, name, REG_DWORD, &value, sizeof value);
}

// Member of an active Administrators group, i.e. "Run as administrator".
static BOOL Elevated(void) {
    BOOL (WINAPI *member)(HANDLE, PSID, PBOOL) = (void *)Load(L"advapi32.dll", "CheckTokenMembership");
    struct { BYTE revision, count, authority[6]; DWORD sub[2]; } administrators = { 1, 2, { 0, 0, 0, 0, 0, 5 }, { 32, 544 } };  // S-1-5-32-544
    BOOL yes = FALSE;
    return member && member(NULL, &administrators, &yes) && yes;
}

// ---------------------------------------------------------------- install and uninstall

// Ends any copy running from the install folder (never this process).
static void StopWatcher(void) {
    PROCESSENTRY32W e;
    e.dwSize = sizeof e;
    HANDLE all = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (all == INVALID_HANDLE_VALUE) return;
    for (BOOL more = Process32FirstW(all, &e); more; more = Process32NextW(all, &e)) {
        if (lstrcmpiW(e.szExeFile, NAME L".exe") || e.th32ProcessID == GetCurrentProcessId()) continue;
        HANDLE p = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE | SYNCHRONIZE, FALSE, e.th32ProcessID);
        if (!p) continue;
        static WCHAR path[PATH_MAX_W];
        DWORD n = PATH_MAX_W;
        if (QueryFullProcessImageNameW(p, 0, path, &n) && !lstrcmpiW(path, gExe) && TerminateProcess(p, 0)) WaitForSingleObject(p, 10000);
        CloseHandle(p);
    }
    CloseHandle(all);
}

static BOOL WriteScript(void) {
    HRSRC r = FindResourceW(NULL, MAKEINTRESOURCEW(1), RT_RCDATA);
    HGLOBAL g = r ? LoadResource(NULL, r) : NULL;
    DWORD size = r ? SizeofResource(NULL, r) : 0, n = 0;
    if (!g || !size) return FALSE;
    HANDLE f = CreateFileW(gScript, GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (f == INVALID_HANDLE_VALUE) return FALSE;
    BOOL ok = WriteFile(f, LockResource(g), size, &n, NULL) && n == size;
    CloseHandle(f);
    return ok;
}

static int Install(const WCHAR *self) {
    static WCHAR text[PATH_MAX_W], line[PATH_MAX_W + 32];
    if (Elevated()) return Fail(L"Please run this without administrator rights. Spicetify refuses to work as administrator.");
    if (!Exists(gSpotifyExe))
        return Fail(L"The regular Spotify app isn't installed.\n\nGet it from spotify.com/download. The Microsoft Store version "
                    L"doesn't work with Spicetify, so uninstall that one first if you have it.");
    if (!Exists(gSpicetify)) return Fail(L"Spicetify isn't installed.\n\nGet it from spicetify.app, then run this again.");

    CreateDirectoryW(gSupport, NULL);
    if (lstrcmpiW(self, gExe)) {
        StopWatcher();
        if (!CopyFileW(self, gExe, FALSE)) return Fail(L"Couldn't copy the app into your AppData folder.");
        // The copy keeps the "downloaded from the internet" mark, which would make
        // Windows question it at every sign-in. You already chose to run it.
        if (Join(text, gExe, L":Zone.Identifier")) DeleteFileW(text);
    }
    if (!WriteScript()) return Fail(L"Couldn't write updater.ps1 into your AppData folder.");

    lstrcpyW(line, L"\"");
    lstrcatW(line, gExe);
    lstrcatW(line, L"\" --watch");
    if (!SetText(RUN_KEY, NAME, line)) return Fail(L"Couldn't set it to start when you sign in.");
    HANDLE p = Spawn(gExe, line, gSupport);
    if (!p) return Fail(L"Installed, but it couldn't be started. It will start when you next sign in.");
    CloseHandle(p);

    // Listed in Settings > Apps, so it can be removed like any other app.
    SetText(ARP_KEY, L"DisplayName", NAME);
    SetText(ARP_KEY, L"Publisher", L"Biilow");
    SetText(ARP_KEY, L"DisplayIcon", gExe);
    SetText(ARP_KEY, L"URLInfoAbout", L"https://github.com/Biilow/spicetify-updater");
    lstrcpyW(line, L"\"");
    lstrcatW(line, gExe);
    lstrcatW(line, L"\" --uninstall");
    SetText(ARP_KEY, L"UninstallString", line);
    lstrcatW(line, L" --quiet");
    SetText(ARP_KEY, L"QuietUninstallString", line);
    SetNumber(ARP_KEY, L"NoModify", 1);
    SetNumber(ARP_KEY, L"NoRepair", 1);

    Say(L"Installed. Spicetify will be put back whenever Spotify updates.\n\nTo remove it, open this file again or go to Settings > Apps.",
        MB_ICONINFORMATION);
    return 0;
}

// True while updater.ps1 is working. Its log and state live in the folder an
// uninstall deletes, so pulling that away could leave Spotify half re-applied.
static BOOL UpdaterBusy(void) {
    HANDLE m = OpenMutexW(SYNCHRONIZE, FALSE, L"Local\\SpicetifyUpdater");
    if (!m) return FALSE;
    BOOL busy = WaitForSingleObject(m, 0) == WAIT_TIMEOUT;
    if (!busy) ReleaseMutex(m);
    CloseHandle(m);
    return busy;
}

static void DeleteSupport(void) {
    static WCHAR path[PATH_MAX_W];
    WIN32_FIND_DATAW f;
    // Flat folder: only the files this app and updater.ps1 put there.
    if (Join(path, gSupport, L"\\*")) {
        HANDLE h = FindFirstFileW(path, &f);
        if (h != INVALID_HANDLE_VALUE) {
            do {
                if (f.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) continue;
                if (Join(path, gSupport, L"\\") && lstrlenW(path) + lstrlenW(f.cFileName) < PATH_MAX_W) {
                    lstrcatW(path, f.cFileName);
                    DeleteFileW(path);
                }
            } while (FindNextFileW(h, &f));
            FindClose(h);
        }
    }
    RemoveDirectoryW(gSupport);
}

static int Uninstall(const WCHAR *self) {
    if (UpdaterBusy())
        return Fail(L"It's putting Spicetify back right now, or waiting for you to quit Spotify.\n\nQuit Spotify, give it a minute, then try again.");
    StopWatcher();
    LSTATUS (WINAPI *deleteValue)(HKEY, LPCWSTR, LPCWSTR) = (void *)Load(L"advapi32.dll", "RegDeleteKeyValueW");
    LSTATUS (WINAPI *deleteKey)(HKEY, LPCWSTR) = (void *)Load(L"advapi32.dll", "RegDeleteTreeW");
    if (deleteValue) deleteValue(HKEY_CURRENT_USER, RUN_KEY, NAME);
    if (deleteKey) deleteKey(HKEY_CURRENT_USER, ARP_KEY);

    // A running exe can't delete itself, but it can be moved out of the way. A
    // hidden cmd deletes it from the temp folder once this process has ended.
    static WCHAR temp[PATH_MAX_W], shell[PATH_MAX_W], line[PATH_MAX_W + 96];
    BOOL moved = FALSE;
    if (!lstrcmpiW(self, gExe)) {
        DWORD n = GetTempPathW(PATH_MAX_W - 64, temp);
        if (n && n < PATH_MAX_W - 64) {
            lstrcatW(temp, L"spicetify-updater-removed.exe");
            moved = MoveFileExW(gExe, temp, MOVEFILE_REPLACE_EXISTING | MOVEFILE_COPY_ALLOWED);
        }
    }
    SetCurrentDirectoryW(gRoaming);  // started from the folder: don't hold it open
    DeleteSupport();
    BOOL gone = !Exists(gSupport);
    if (gone) Say(L"Removed. Spotify and Spicetify are left as they are.", MB_ICONINFORMATION);
    if (moved && GetSystemDirectoryW(shell, PATH_MAX_W - 16)) {
        lstrcatW(shell, L"\\cmd.exe");
        lstrcpyW(line, L"cmd.exe /d /c ping -n 3 127.0.0.1 >nul & del /f /q \"");
        lstrcatW(line, temp);
        lstrcatW(line, L"\"");
        HANDLE p = Spawn(shell, line, NULL);
        if (p) CloseHandle(p);
    }
    if (!gone) return Fail(L"It won't start any more, but some files couldn't be deleted from %LOCALAPPDATA%\\Spicetify Updater.");
    return 0;
}

// Double-clicked while installed: ask what to do.
static int Menu(const WCHAR *self) {
    HRESULT (WINAPI *ask)(const TASKDIALOGCONFIG *, int *, int *, BOOL *) = (void *)Load(L"comctl32.dll", "TaskDialogIndirect");
    TASKDIALOG_BUTTON buttons[] = { { 100, L"Update or repair" }, { 101, L"Uninstall" } };
    TASKDIALOGCONFIG c;
    int choice = IDCANCEL;
    if (!ask) return Fail(L"Already installed. To remove it, go to Settings > Apps.");
    memset(&c, 0, sizeof c);
    c.cbSize = sizeof c;
    c.dwFlags = TDF_ALLOW_DIALOG_CANCELLATION;
    c.dwCommonButtons = TDCBF_CANCEL_BUTTON;
    c.pszWindowTitle = NAME;
    c.pszMainInstruction = L"Spicetify Updater is installed";
    c.pszContent = L"It puts Spicetify back whenever Spotify updates.";
    c.cButtons = 2;
    c.pButtons = buttons;
    c.nDefaultButton = IDCANCEL;
    ask(&c, &choice, NULL, NULL);
    if (choice == 100) return Install(self);
    if (choice == 101) return Uninstall(self);
    return 0;
}

// ---------------------------------------------------------------- entry

static BOOL Has(const WCHAR *line, const WCHAR *option) {
    int n = lstrlenW(option);
    for (; *line; line++) {
        int k = 0;
        while (k < n && line[k] == option[k]) k++;
        if (k == n && (line[n] == 0 || line[n] == L' ')) return TRUE;
    }
    return FALSE;
}

void Start(void) {
    static WCHAR self[PATH_MAX_W];
    // Only what follows the program's own, possibly quoted, path.
    const WCHAR *line = GetCommandLineW();
    if (*line == L'"') { for (line++; *line && *line != L'"'; line++) { } if (*line) line++; }
    else while (*line && *line != L' ') line++;

    DWORD n = GetModuleFileNameW(NULL, self, PATH_MAX_W);
    int code = 1;
    gQuiet = Has(line, L" --quiet");
    if (n && n < PATH_MAX_W && InitPaths()) {
        if (Has(line, L" --watch")) code = Watch();
        else if (Has(line, L" --uninstall")) code = Uninstall(self);
        else if (Has(line, L" --install") || !Exists(gExe)) code = Install(self);
        else code = Menu(self);
    }
    ExitProcess((UINT)code);
}
