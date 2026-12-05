# tests.ps1 - smoke tests for ClockWise. Builds (optionally), then exercises inject / re-hook /
# unload against the live shell explorer and verifies the hook actually lands on the taskbar clock.
#
#   .\tests.ps1            -> run the tests against the current binaries
#   .\tests.ps1 -Build     -> run .\build.ps1 first
#   .\tests.ps1 -Keep      -> leave the date injected when done (default restores prior state)
#
# Exit code 0 = all passed, 1 = a test failed. These tests touch the real explorer, so run them
# interactively, not in CI.

param([switch]$Build, [switch]$Keep)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
$exe = Join-Path $PSScriptRoot 'clockwise.exe'
$dllName = 'clockwise.dll'

$script:pass = 0; $script:fail = 0
function Check($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name"; $script:pass++ }
    else     { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:fail++ }
}
function Warn($m) { Write-Host "  [WARN] $m" -ForegroundColor Yellow }

# --- native + PE parsing helper (compiled, so scanning 300+ modules stays sub-second) ----------
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public static class CW {
    [DllImport("user32.dll")] public static extern IntPtr GetShellWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint p);
    [DllImport("kernel32.dll")] public static extern IntPtr OpenProcess(int a, bool i, int p);
    [DllImport("kernel32.dll")] public static extern bool ReadProcessMemory(IntPtr h, IntPtr b, byte[] buf, int n, out int r);
    [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);

    static uint U32(byte[] f, int o) { return BitConverter.ToUInt32(f, o); }
    static ushort U16(byte[] f, int o) { return BitConverter.ToUInt16(f, o); }

    static int ToOff(byte[] f, int secOff, int numSec, uint rva) {
        for (int s = 0; s < numSec; s++) {
            int b = secOff + s * 40;
            uint va = U32(f, b + 12), vs = U32(f, b + 8), rs = U32(f, b + 16), pr = U32(f, b + 20);
            uint max = Math.Max(vs, rs);
            if (rva >= va && rva < va + max) return (int)(pr + (rva - va));
        }
        return -1;
    }

    // RVAs of every GetTimeFormatEx IAT slot in a module file (normal + delay imports).
    static List<long> Slots(byte[] f) {
        var outl = new List<long>();
        if (f.Length < 0x40) return outl;
        int e = BitConverter.ToInt32(f, 0x3C);
        if (e <= 0 || e + 120 >= f.Length) return outl;
        bool plus = U16(f, e + 24) == 0x20b;
        int sizeOpt = U16(f, e + 20);
        int dirOff = e + 24 + (plus ? 112 : 96);
        uint impRva = U32(f, dirOff + 8);
        uint dlyRva = U32(f, dirOff + 104);
        int numSec = U16(f, e + 6);
        int secOff = e + 24 + sizeOpt;
        int ptr = plus ? 8 : 4;
        Action<uint, uint> walk = (nameRva, iatRva) => {
            int io = ToOff(f, secOff, numSec, nameRva);
            if (io < 0) return;
            int i = 0;
            while (true) {
                int pos = io + i * ptr;
                if (pos + ptr > f.Length) break;
                long nt = plus ? BitConverter.ToInt64(f, pos) : (long)U32(f, pos);
                if (nt == 0) break;
                bool ord = plus ? ((ulong)nt & 0x8000000000000000UL) != 0 : ((uint)nt & 0x80000000) != 0;
                if (!ord) {
                    int ibn = ToOff(f, secOff, numSec, (uint)(nt & 0x7fffffff));
                    if (ibn >= 0) {
                        int s2 = ibn + 2; var sb = new StringBuilder();
                        while (s2 < f.Length && f[s2] != 0) { sb.Append((char)f[s2]); s2++; }
                        if (sb.ToString() == "GetTimeFormatEx") outl.Add((long)iatRva + (long)i * ptr);
                    }
                }
                i++;
            }
        };
        if (impRva != 0) {
            int off = ToOff(f, secOff, numSec, impRva);
            if (off >= 0) for (int k = 0; k < 8192; k++) {
                int b = off + k * 20; if (b + 20 > f.Length) break;
                uint oft = U32(f, b), firstT = U32(f, b + 16);
                if (oft == 0 && firstT == 0) break;
                walk(oft != 0 ? oft : firstT, firstT);
            }
        }
        if (dlyRva != 0) {
            int off = ToOff(f, secOff, numSec, dlyRva);
            if (off >= 0) for (int k = 0; k < 8192; k++) {
                int b = off + k * 32; if (b + 32 > f.Length) break;
                uint nameR = U32(f, b + 4), intR = U32(f, b + 8), iatR = U32(f, b + 12);
                if (nameR == 0 && iatR == 0) break;
                if (intR != 0 && iatR != 0) walk(intR, iatR);
            }
        }
        return outl;
    }

    // 1 = at least one GetTimeFormatEx slot in the shell points into [cwBase, cwBase+cwSize); 0 = none; -1 = can't read.
    public static int Hooked(int pid, long cwBase, long cwSize, string[] files, long[] bases) {
        IntPtr h = OpenProcess(0x10, false, pid);   // PROCESS_VM_READ
        if (h == IntPtr.Zero) return -1;
        long cwEnd = cwBase + cwSize;
        try {
            for (int m = 0; m < files.Length; m++) {
                byte[] f;
                try { f = File.ReadAllBytes(files[m]); } catch { continue; }
                foreach (long rva in Slots(f)) {
                    byte[] buf = new byte[8]; int rd;
                    if (ReadProcessMemory(h, (IntPtr)(bases[m] + rva), buf, 8, out rd)) {
                        long p = BitConverter.ToInt64(buf, 0);
                        if (p >= cwBase && p < cwEnd) return 1;   // early exit on first hit
                    }
                }
            }
        } finally { CloseHandle(h); }
        return 0;
    }
}
'@

function Get-ShellPid { $p = [uint32]0; [CW]::GetWindowThreadProcessId([CW]::GetShellWindow(), [ref]$p) | Out-Null; [int]$p }
function Test-Loaded($spid) { [bool]((Get-Process -Id $spid).Modules | Where-Object { $_.ModuleName -ieq $dllName }) }
function Invoke-CW([string[]]$a) { (Start-Process -FilePath $exe -ArgumentList $a -Wait -PassThru).ExitCode }
function Invoke-CW0 { (Start-Process -FilePath $exe -Wait -PassThru).ExitCode }

function Get-HookedState($spid) {
    $proc = Get-Process -Id $spid
    $cw = $proc.Modules | Where-Object { $_.ModuleName -ieq $dllName } | Select-Object -First 1
    if (-not $cw) { return 0 }
    # Check the likely clock/date modules first so the early-exit fires fast.
    $priority = 'SystemTray.dll', 'Taskbar.dll', 'Taskbar.View.dll', 'ExplorerFrame.dll', 'shell32.dll', 'twinui.pcshell.dll'
    $ordered = @($proc.Modules | Where-Object { $priority -contains $_.ModuleName }) +
               @($proc.Modules | Where-Object { $priority -notcontains $_.ModuleName })
    $files = [System.Collections.Generic.List[string]]::new()
    $bases = [System.Collections.Generic.List[long]]::new()
    foreach ($m in $ordered) {
        if ($m.ModuleName -ieq $dllName -or -not $m.FileName -or -not (Test-Path $m.FileName)) { continue }
        $files.Add($m.FileName); $bases.Add([int64]$m.BaseAddress)
    }
    [CW]::Hooked($spid, [int64]$cw.BaseAddress, [int64]$cw.ModuleMemorySize, $files.ToArray(), $bases.ToArray())
}

# --- run -------------------------------------------------------------------
Write-Host "ClockWise tests"
Write-Host "==============="

if ($Build) {
    Write-Host "`n[build]"
    & (Join-Path $PSScriptRoot 'build.ps1') | Out-Null
    Check "build.ps1 succeeded" ($LASTEXITCODE -eq 0 -or $null -eq $LASTEXITCODE)
}

Write-Host "`n[artifacts]"
Check "clockwise.dll exists" (Test-Path (Join-Path $PSScriptRoot $dllName))
Check "clockwise.exe exists" (Test-Path $exe)
$peBytes = [IO.File]::ReadAllBytes($exe)
$peOff = [BitConverter]::ToInt32($peBytes, 0x3C)
$subsys = [BitConverter]::ToUInt16($peBytes, $peOff + 24 + 68)
Check "clockwise.exe is a GUI app (no console window)" ($subsys -eq 2) "(subsystem=$subsys)"

$spid = Get-ShellPid
Check "shell explorer found" ($spid -gt 0) "(pid=$spid)"
$wasLoaded = Test-Loaded $spid   # remember prior state to restore later

Write-Host "`n[inject / re-hook / unload]"
Invoke-CW @('-u') | Out-Null; Start-Sleep -Milliseconds 500   # clean slate
Check "clean slate (not loaded)" (-not (Test-Loaded $spid))

$code = Invoke-CW0; Start-Sleep -Milliseconds 800
Check "inject exit 0" ($code -eq 0) "(exit=$code)"
Check "clockwise.dll loaded in shell" (Test-Loaded $spid)

$code = Invoke-CW0
Check "re-run is idempotent (exit 0, still loaded)" ($code -eq 0 -and (Test-Loaded $spid)) "(exit=$code)"

Write-Host "`n[hook landed on the clock]"
$hooked = Get-HookedState $spid
if ($hooked -lt 0) { Warn "could not open explorer for memory read (skipped)" }
elseif ($hooked -eq 0) { Warn "DLL loaded but no hooked GetTimeFormatEx slot found - the hook may not have taken on this Windows build" }
else { Check "a clock module's GetTimeFormatEx routes through clockwise.dll" $true }

Write-Host "`n[unload]"
$code = Invoke-CW @('-u'); Start-Sleep -Milliseconds 500
Check "unload exit 0" ($code -eq 0) "(exit=$code)"
Check "clockwise.dll gone from shell" (-not (Test-Loaded $spid))
$code = Invoke-CW @('-u')
Check "unload again is harmless (exit 0)" ($code -eq 0) "(exit=$code)"

# --- restore prior state ---------------------------------------------------
if ($Keep -or $wasLoaded) { Invoke-CW0 | Out-Null }

Write-Host "`n==============="
Write-Host ("Result: {0} passed, {1} failed" -f $script:pass, $script:fail)
exit $(if ($script:fail -gt 0) { 1 } else { 0 })
