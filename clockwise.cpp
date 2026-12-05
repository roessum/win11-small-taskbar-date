// clockwise.dll - the ClockWise hook, injected into explorer.exe to append the date to the
// taskbar clock live.
// Technique: IAT hook of GetTimeFormatEx across all loaded modules. No inline patching, no disassembler.
// Change DATE_PICTURE if you want a different format.
//
// Self-healing: a worker thread re-scans the loaded modules every few seconds, so modules that
// explorer loads (or reloads) after injection - e.g. when the taskbar is rebuilt after sleep,
// a display change or a settings change - get hooked too. Without this the hook was silently
// lost, and re-running clockwise.exe did nothing because LoadLibrary on an already-loaded DLL
// does not run DllMain again.
//
// Exports (called by clockwise.exe through CreateRemoteThread):
//   Rehook   - scan + patch right now, force a clock redraw. Returns the number of new patches.
//   Shutdown - stop the worker; it restores the IAT and drops its own reference to the DLL.
//
// Built without the C runtime (no STL), so it compiles with clang-cl + the Windows SDK alone.

#include <windows.h>
#include <tlhelp32.h>

// The date appended after the time. '/' is single-quoted to force a real slash
// (da-DK would otherwise use '-'). The first character is a space.
#define DATE_PICTURE L" dd'/'MM'/'yyyy"    // -> "HH:mm:ss 28/09/2026"
#define RESCAN_MS    3000

typedef int (WINAPI *GTF)(LPCWSTR, DWORD, const SYSTEMTIME*, LPCWSTR, LPWSTR, int);

struct Patch { void** slot; void* orig; };

static GTF     pReal    = nullptr;
static Patch   g_patches[256];
static int     g_count  = 0;
static SRWLOCK g_lock   = SRWLOCK_INIT;
static HANDLE  g_stop   = nullptr;
static HMODULE g_self   = nullptr;

// Our replacement: run the real call, then tack the date onto the end.
static int WINAPI Hook(LPCWSTR loc, DWORD flags, const SYSTEMTIME* t,
                       LPCWSTR fmt, LPWSTR out, int cch) {
    if (!pReal) return 0;

    wchar_t date[80];
    int dchars = GetDateFormatEx(loc, 0, t, DATE_PICTURE, date, 80, nullptr); // incl. null, 0 = error
    int slen = (dchars > 0) ? dchars - 1 : 0;                                  // chars without the null

    if (cch == 0) {                                  // the clock first asks for the length
        int base = pReal(loc, flags, t, fmt, nullptr, 0);
        if (base == 0) return 0;
        return base + slen;                          // reserve room for the date as well
    }

    int r = pReal(loc, flags, t, fmt, out, cch);     // r = time incl. null
    if (r == 0) return 0;
    if (slen > 0 && r + slen <= cch) {
        lstrcpynW(out + (r - 1), date, cch - (r - 1)); // overwrite the null, append the date
        return r + slen;
    }
    return r;
}

static bool sameName(const char* a, const char* b) {
    while (*a && *a == *b) { ++a; ++b; }
    return *a == *b;
}

static void remember(void** slot, void* orig) {
    for (int i = 0; i < g_count; ++i)
        if (g_patches[i].slot == slot) { g_patches[i].orig = orig; return; } // module reloaded at same address
    if (g_count < (int)(sizeof(g_patches) / sizeof(g_patches[0])))
        g_patches[g_count++] = { slot, orig };
}

// Patches one import table (normal or delay-load). Returns the number of slots newly hooked.
static int patchThunks(BYTE* base, IMAGE_THUNK_DATA* names, IMAGE_THUNK_DATA* iat) {
    int n = 0;
    for (int i = 0; names[i].u1.AddressOfData; ++i) {
        if (names[i].u1.Ordinal & IMAGE_ORDINAL_FLAG) continue; // imported by ordinal, skip
        auto ibn = reinterpret_cast<IMAGE_IMPORT_BY_NAME*>(base + names[i].u1.AddressOfData);
        if (!sameName(reinterpret_cast<char*>(ibn->Name), "GetTimeFormatEx")) continue;

        void** slot = reinterpret_cast<void**>(&iat[i].u1.Function);
        void*  cur  = *slot;
        if (cur == reinterpret_cast<void*>(Hook)) continue;          // already hooked
        // A delay-load slot that hasn't been resolved yet points into the module itself;
        // leave it - we'll catch it on a later scan once it points at the real function.
        HMODULE owner = nullptr;
        if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                                GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                                reinterpret_cast<LPCWSTR>(cur), &owner) ||
            owner == reinterpret_cast<HMODULE>(base))
            continue;

        DWORD old;
        if (VirtualProtect(slot, sizeof(void*), PAGE_READWRITE, &old)) {
            remember(slot, cur);
            *slot = reinterpret_cast<void*>(Hook);
            VirtualProtect(slot, sizeof(void*), old, &old);
            ++n;
        }
    }
    return n;
}

static int patchModule(HMODULE mod) {
    if (mod == g_self) return 0;
    BYTE* base = reinterpret_cast<BYTE*>(mod);
    auto dos = reinterpret_cast<IMAGE_DOS_HEADER*>(base);
    if (dos->e_magic != IMAGE_DOS_SIGNATURE) return 0;
    auto nt = reinterpret_cast<IMAGE_NT_HEADERS*>(base + dos->e_lfanew);
    if (nt->Signature != IMAGE_NT_SIGNATURE) return 0;
    int n = 0;

    auto& dir = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_IMPORT];
    if (dir.VirtualAddress) {
        auto imp = reinterpret_cast<IMAGE_IMPORT_DESCRIPTOR*>(base + dir.VirtualAddress);
        for (; imp->Name; ++imp) {
            if (!imp->OriginalFirstThunk) continue; // without a name table we can't match safely
            n += patchThunks(base,
                             reinterpret_cast<IMAGE_THUNK_DATA*>(base + imp->OriginalFirstThunk),
                             reinterpret_cast<IMAGE_THUNK_DATA*>(base + imp->FirstThunk));
        }
    }

    auto& ddir = nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_DELAY_IMPORT];
    if (ddir.VirtualAddress) {
        auto d = reinterpret_cast<IMAGE_DELAYLOAD_DESCRIPTOR*>(base + ddir.VirtualAddress);
        for (; d->DllNameRVA; ++d) {
            if (!d->Attributes.RvaBased || !d->ImportNameTableRVA || !d->ImportAddressTableRVA) continue;
            n += patchThunks(base,
                             reinterpret_cast<IMAGE_THUNK_DATA*>(base + d->ImportNameTableRVA),
                             reinterpret_cast<IMAGE_THUNK_DATA*>(base + d->ImportAddressTableRVA));
        }
    }
    return n;
}

// Walks every loaded module and hooks any GetTimeFormatEx slot not hooked yet.
static int scan() {
    if (!pReal) return 0;
    int n = 0;
    AcquireSRWLockExclusive(&g_lock);
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, 0);
    if (snap != INVALID_HANDLE_VALUE) {
        MODULEENTRY32W me; me.dwSize = sizeof(me);
        if (Module32FirstW(snap, &me))
            do { n += patchModule(me.hModule); } while (Module32NextW(snap, &me));
        CloseHandle(snap);
    }
    ReleaseSRWLockExclusive(&g_lock);
    return n;
}

static void restore() {
    AcquireSRWLockExclusive(&g_lock);
    for (int i = 0; i < g_count; ++i) {
        void** slot = g_patches[i].slot;
        // The module may have been unloaded since we patched it: only touch slots that are
        // still mapped image memory and still point at us.
        MEMORY_BASIC_INFORMATION mbi;
        if (!VirtualQuery(slot, &mbi, sizeof(mbi)) || mbi.State != MEM_COMMIT || mbi.Type != MEM_IMAGE)
            continue;
        if (*slot != reinterpret_cast<void*>(Hook)) continue;
        DWORD old;
        if (VirtualProtect(slot, sizeof(void*), PAGE_READWRITE, &old)) {
            *slot = g_patches[i].orig;
            VirtualProtect(slot, sizeof(void*), old, &old);
        }
    }
    g_count = 0;
    ReleaseSRWLockExclusive(&g_lock);
}

static void redraw() {
    // Nudge the clock so it redraws right away
    SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, 0,
                        reinterpret_cast<LPARAM>(L"intl"), SMTO_ABORTIFHUNG, 3000, nullptr);
}

static DWORD WINAPI Worker(LPVOID) {
    pReal = reinterpret_cast<GTF>(GetProcAddress(GetModuleHandleW(L"kernelbase.dll"), "GetTimeFormatEx"));
    if (!pReal)
        pReal = reinterpret_cast<GTF>(GetProcAddress(GetModuleHandleW(L"kernel32.dll"), "GetTimeFormatEx"));

    if (pReal) {
        scan();
        redraw();
        // Keep re-scanning until told to stop.
        while (WaitForSingleObject(g_stop, RESCAN_MS) == WAIT_TIMEOUT)
            if (scan() > 0) redraw();
        restore();
        redraw();
    }
    // Drop the reference this thread holds (taken in DllMain) and exit without returning into
    // code that may be unmapped a moment later.
    FreeLibraryAndExitThread(g_self, 0);
    return 0;
}

extern "C" __declspec(dllexport) DWORD WINAPI Rehook(LPVOID) {
    int n = scan();
    redraw();
    return static_cast<DWORD>(n);
}

extern "C" __declspec(dllexport) DWORD WINAPI Shutdown(LPVOID) {
    if (g_stop) SetEvent(g_stop);
    return 0;
}

extern "C" BOOL WINAPI DllMain(HINSTANCE h, DWORD reason, LPVOID reserved) {
    if (reason == DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(h);
        g_stop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        // The worker owns one reference to the DLL, so a plain FreeLibrary from outside can never
        // unmap the code it is running; it is released via FreeLibraryAndExitThread on Shutdown.
        if (!g_stop || !GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
                                           reinterpret_cast<LPCWSTR>(&DllMain), &g_self))
            return FALSE;
        HANDLE t = CreateThread(nullptr, 0, Worker, nullptr, 0, nullptr); // avoid work under the loader lock
        if (t) CloseHandle(t);
    } else if (reason == DLL_PROCESS_DETACH && reserved == nullptr) {
        restore(); // normally already done by the worker; harmless if so
        if (g_stop) CloseHandle(g_stop);
    }
    return TRUE;
}
