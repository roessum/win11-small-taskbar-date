// clockwise.exe - the ClockWise control tool. Injects clockwise.dll into the shell explorer so the
// taskbar clock shows the date, and can re-hook or unload it again.
//
// GUI subsystem: launching it shows NO console window. It is silent by default (that is what the
// scheduled task runs); pass -v to get the result in a pop-up, which also pauses so you can read it.
//
//   clockwise.exe          inject, or re-hook if already loaded   (silent, no window)
//   clockwise.exe -v       same, and show the result in a pop-up
//   clockwise.exe -u       unload the hook                        (-u -v for a pop-up)
//   clockwise.exe -? | -h  show usage in a pop-up
//
// The DLL is looked up next to this exe, so it works from any working directory (logon task,
// event-triggered task, double-click, terminal). Exit code: 0 = ok, 1 = error.

#include <windows.h>
#include <tlhelp32.h>

static const wchar_t* DLL_NAME = L"clockwise.dll";
static const wchar_t* APP_NAME = L"ClockWise";

static bool g_verbose = false;

// ---- feedback -------------------------------------------------------------
static void popup(const wchar_t* text, UINT icon) {
    MessageBoxW(nullptr, text, APP_NAME, MB_OK | icon | MB_SETFOREGROUND | MB_TOPMOST);
}
static void ok(const wchar_t* text)  { if (g_verbose) popup(text, MB_ICONINFORMATION); }
static void err(const wchar_t* text) { if (g_verbose) popup(text, MB_ICONERROR); }

// ---- command-line flag scanning (no CRT argv needed) ----------------------
static bool hasFlag(const wchar_t* cmd, wchar_t f) {
    for (const wchar_t* c = cmd; *c; ++c)
        if ((*c == L'-' || *c == L'/') &&
            (c[1] == f || c[1] == (wchar_t)(f ^ 0x20)))      // match either case
            return true;
    return false;
}

// ---- shell explorer helpers ----------------------------------------------
static DWORD shellPid() {
    DWORD pid = 0;
    GetWindowThreadProcessId(GetShellWindow(), &pid); // shell explorer = the one with the taskbar/tray
    return pid;
}

static HMODULE remoteModule(DWORD pid, const wchar_t* name) {
    HANDLE s = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, pid);
    if (s == INVALID_HANDLE_VALUE) return nullptr;
    MODULEENTRY32W me; me.dwSize = sizeof(me);
    HMODULE r = nullptr;
    if (Module32FirstW(s, &me))
        do { if (lstrcmpiW(me.szModule, name) == 0) { r = me.hModule; break; } }
        while (Module32NextW(s, &me));
    CloseHandle(s);
    return r;
}

// Offset of an export inside clockwise.dll, found by mapping the file without running DllMain.
static SIZE_T exportRva(const wchar_t* dll, const char* fn) {
    HMODULE m = LoadLibraryExW(dll, nullptr, DONT_RESOLVE_DLL_REFERENCES);
    if (!m) return 0;
    FARPROC f = GetProcAddress(m, fn);
    SIZE_T rva = f ? reinterpret_cast<BYTE*>(f) - reinterpret_cast<BYTE*>(m) : 0;
    FreeLibrary(m);
    return rva;
}

// Runs fn(arg) in the target process and returns the thread's exit code (or -1 on failure).
static DWORD runRemote(HANDLE p, void* fn, void* arg) {
    HANDLE t = CreateRemoteThread(p, nullptr, 0, reinterpret_cast<LPTHREAD_START_ROUTINE>(fn), arg, 0, nullptr);
    if (!t) return static_cast<DWORD>(-1);
    WaitForSingleObject(t, 15000);
    DWORD code = static_cast<DWORD>(-1);
    GetExitCodeThread(t, &code);
    CloseHandle(t);
    return code;
}

// ---- the actual work ------------------------------------------------------
static int run(bool unload) {
    wchar_t dll[MAX_PATH];
    // Resolve clockwise.dll next to this exe.
    DWORD n = GetModuleFileNameW(nullptr, dll, MAX_PATH);
    if (n == 0 || n >= MAX_PATH) { err(L"Could not determine my own path."); return 1; }
    wchar_t* slash = nullptr;
    for (wchar_t* p = dll; *p; ++p) if (*p == L'\\' || *p == L'/') slash = p;
    if (!slash) { err(L"Could not determine my own folder."); return 1; }
    slash[1] = 0;
    if (lstrlenW(dll) + lstrlenW(DLL_NAME) >= MAX_PATH) { err(L"Path too long."); return 1; }
    lstrcatW(dll, DLL_NAME);

    if (GetFileAttributesW(dll) == INVALID_FILE_ATTRIBUTES) {
        err(L"clockwise.dll was not found next to clockwise.exe. Run build.ps1 first."); return 1;
    }

    DWORD pid = shellPid();
    if (!pid) { err(L"Could not find the shell explorer (the taskbar owner)."); return 1; }

    HANDLE p = OpenProcess(PROCESS_ALL_ACCESS, FALSE, pid);
    if (!p) { err(L"OpenProcess on explorer failed - try running as administrator."); return 1; }

    HMODULE k32 = GetModuleHandleW(L"kernel32.dll");
    HMODULE rm  = remoteModule(pid, DLL_NAME);

    if (unload) {
        if (!rm) { CloseHandle(p); ok(L"Nothing to do - the hook was not loaded."); return 0; }
        if (SIZE_T rva = exportRva(dll, "Shutdown"))
            runRemote(p, reinterpret_cast<BYTE*>(rm) + rva, nullptr);
        void* fl = reinterpret_cast<void*>(GetProcAddress(k32, "FreeLibrary"));
        for (int i = 0; i < 32 && rm; ++i) {
            runRemote(p, fl, rm);
            rm = remoteModule(pid, DLL_NAME);
            for (int w = 0; w < 20 && rm; ++w) { Sleep(100); rm = remoteModule(pid, DLL_NAME); }
        }
        CloseHandle(p);
        if (rm) { err(L"Tried to unload, but the hook is still loaded."); return 1; }
        ok(L"The date hook was unloaded. The clock is back to time only.");
        return 0;
    }

    if (rm) {
        // Already loaded: LoadLibrary again would only bump the refcount without re-running DllMain,
        // so call the DLL's Rehook export to re-apply the hook to any freshly loaded modules.
        SIZE_T rva = exportRva(dll, "Rehook");
        if (!rva) { CloseHandle(p); err(L"An old build is loaded (no Rehook). Run clockwise.exe -u first."); return 1; }
        DWORD got = runRemote(p, reinterpret_cast<BYTE*>(rm) + rva, nullptr);
        CloseHandle(p);
        if (got == static_cast<DWORD>(-1)) { err(L"Re-hook failed."); return 1; }
        wchar_t msg[96];
        wsprintfW(msg, L"Already running - re-hooked (%lu new slot%s).", got, got == 1 ? L"" : L"s");
        ok(msg);
        return 0;
    }

    // Fresh inject.
    SIZE_T bytes = (lstrlenW(dll) + 1) * sizeof(wchar_t);
    void* mem = VirtualAllocEx(p, nullptr, bytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (!mem) { CloseHandle(p); err(L"VirtualAllocEx failed."); return 1; }
    WriteProcessMemory(p, mem, dll, bytes, nullptr);
    void* ll = reinterpret_cast<void*>(GetProcAddress(k32, "LoadLibraryW"));
    runRemote(p, ll, mem);
    VirtualFreeEx(p, mem, 0, MEM_RELEASE);
    bool loaded = remoteModule(pid, DLL_NAME) != nullptr;
    CloseHandle(p);
    if (!loaded) { err(L"Injection failed - the DLL did not load in explorer."); return 1; }
    ok(L"The date is now on the taskbar clock.");
    return 0;
}

int WINAPI wWinMain(HINSTANCE, HINSTANCE, LPWSTR, int) {
    const wchar_t* cmd = GetCommandLineW();
    g_verbose = hasFlag(cmd, L'v');

    if (hasFlag(cmd, L'?') || hasFlag(cmd, L'h')) {
        popup(L"ClockWise - date on the Windows 11 taskbar clock.\n\n"
              L"clockwise.exe        inject / re-hook (silent)\n"
              L"clockwise.exe -v     same, with a pop-up result\n"
              L"clockwise.exe -u     unload the hook\n"
              L"clockwise.exe -? -h  this help",
              MB_ICONINFORMATION);
        return 0;
    }
    return run(hasFlag(cmd, L'u'));
}
