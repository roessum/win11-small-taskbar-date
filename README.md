# DateIt

**The date, right on your Windows 11 taskbar clock — live.**

```
 14:52:08  05/12/2026
```

Windows 11 drops the date from the system-tray clock when you use the **small taskbar** (the full-size
taskbar still shows it) — the small clock has room for the time only. DateIt puts the date back,
*live* — not a static stamp, but the real date next to the ticking clock, updating by itself.

It works by injecting a tiny DLL into your own `explorer.exe` and hooking the one call the clock uses
to format the time (`GetTimeFormatEx`), appending the date to the result. No registry hacks, no
third-party taskbar replacement, no polling that redraws the clock.

---

## Highlights

- **Live date**, formatted exactly like the clock (`dd/MM/yyyy` by default — one line to change).
- **Self-healing** — the hook re-applies itself when Windows rebuilds the taskbar (after sleep, a
  display change, or a settings change).
- **Survives shell restarts** — a scheduled task re-injects at logon *and* the moment explorer
  crashes/restarts (Windows event `Winlogon 1002`).
- **No console flash** — the tool is a GUI app; it runs silently. Ask for a pop-up with `-v`.
- **No admin** needed for the normal case (it only touches your own explorer).
- **Clean uninstall** — restores the clock and unloads the hook; nothing left behind.

---

## Requirements

- Windows 11 (x64).
- To **build**: [Visual Studio C++ Build Tools](https://visualstudio.microsoft.com/downloads/)
  (the “Desktop development with C++” workload) — `build.ps1` finds `cl` automatically.
  LLVM `clang-cl` is used as a fallback if `cl` isn’t present (it still needs the Build Tools’ CRT).
- To **sign** (optional): the Windows SDK’s `signtool` (installed with the Build Tools) and a
  code-signing certificate.

Running the prebuilt binaries needs none of the above.

---

## Quick start

```powershell
.\build.ps1          # produces dateit.dll + dateit.exe
.\dateit.exe -v   # put the date on the clock now (with a confirmation pop-up)
.\install.ps1        # install autostart so it’s there on every logon / shell restart
```

That’s it. To take it all away again:

```powershell
.\install.ps1        # toggles off if it’s installed (also unloads the hook now)
```

---

## The command-line tool (`dateit.exe`)

A silent GUI app — no window unless you ask for one.

| Command | What it does |
|---|---|
| `dateit.exe` | Inject, or re-hook if already loaded. Silent. |
| `dateit.exe -v` | Same, and show the result in a pop-up (which waits for you). |
| `dateit.exe -u` | Unload the hook (add `-v` for a pop-up). |
| `dateit.exe -?` / `-h` | Show usage. |

The DLL is always loaded from next to the exe, so it works from any folder.

---

## Autostart (`install.ps1`)

The hook lives only in the running shell, so it must be re-applied whenever explorer (re)starts.
`install.ps1` registers **one scheduled task with two triggers**:

- **At logon** (+15 s) — so the date is there every time you sign in.
- **On `Winlogon` event 1002** (“the shell stopped unexpectedly …”, +5 s) — so it comes straight
  back if explorer crashes or is restarted mid-session.

`install.ps1` is a **toggle**: run it and it installs if absent, uninstalls if present.

```powershell
.\install.ps1              # toggle
.\install.ps1 -Install     # force install
.\install.ps1 -Uninstall   # force uninstall (also unloads the hook now)
.\install.ps1 -Silent      # no console output (for automation)
.\install.ps1 -Elevated    # run the task elevated (only if injection ever fails with access denied)
```

> Tip: don’t use `-Elevated` unless you need it. A task created elevated can only be *removed*
> elevated, which defeats the toggle.

---

## Signing (optional) — `sign.ps1`

A rebuild drops any signature, so re-sign afterwards:

```powershell
.\sign.ps1                        # sign both binaries with your cert, timestamped
.\sign.ps1 -Thumbprint <hex>      # pick a specific cert in Cert:\CurrentUser\My
```

By default it picks the code-signing cert whose subject matches `CN=roessum.com`. Replace that with
your own, or pass `-Thumbprint`. Signatures are RFC-3161 **timestamped**, so they stay valid after
the certificate expires.

A self-signed signature shows as *not trusted* until the certificate is in the machine’s trust
stores. To trust it on a machine (needs admin), export your signing cert’s **public** half to a
`.cer` (`Export-Certificate`) and import it into **Trusted Root Certification Authorities** and
**Trusted Publishers** (double-click the `.cer`, or via `Import-Certificate`). The public `.cer` is
safe to hand out — it never contains the private key — so attach it to a signed Release if you want
others to verify your builds.

---

## Tests — `tests.ps1`

```powershell
.\tests.ps1          # inject / re-hook / unload against the live explorer, verify the hook landed
.\tests.ps1 -Build   # build first
```

The tests confirm the binaries build, the exe is windowless, inject/re-hook/unload behave and are
idempotent, and — by reading explorer’s memory — that the clock module’s `GetTimeFormatEx` import
actually routes through `dateit.dll`. They touch the real shell, so run them interactively.

---

## Change the format

Edit `DATE_PICTURE` near the top of [`dateit.cpp`](dateit.cpp) and rebuild:

```cpp
#define DATE_PICTURE L" dd'/'MM'/'yyyy"   // -> "14:52:08 05/12/2026"
```

The leading space separates it from the time; `'/'` forces a literal slash regardless of locale.

---

## How it works

1. `dateit.exe` finds the `explorer.exe` that owns the taskbar and loads `dateit.dll` into it
   with a classic `CreateRemoteThread(LoadLibraryW)` injection.
2. On attach, the DLL walks every loaded module’s import tables (normal **and** delay-load) and
   rewrites each `GetTimeFormatEx` IAT slot to point at its own hook.
3. The hook calls the real function, then appends today’s date (`GetDateFormatEx`) to the string the
   clock renders.
4. A background thread re-scans every few seconds, so modules loaded *after* injection — including
   when Windows rebuilds the taskbar — get hooked too.
5. On unload it restores every slot it changed, so explorer is left exactly as it was.

---

## A note on antivirus

DLL injection is a technique shared with malware, so a security product may flag the injector even
though it only ever touches your own `explorer.exe` and cleanly restores it. Code-signing the
binaries (see above) reduces false positives. Everything here is source-available — read before you
run.

---

## Project layout

| File | Purpose |
|---|---|
| `dateit.cpp` | The injected DLL — the IAT hook + self-healing worker. |
| `injector.cpp` | The `dateit.exe` control tool. |
| `build.ps1` | Build both (MSVC, or clang-cl fallback). |
| `install.ps1` | Toggle autostart (logon + shell-restart triggers). |
| `sign.ps1` | Authenticode-sign the binaries. |
| `tests.ps1` | Smoke tests against the live shell. |

Built binaries are git-ignored; publish them on a GitHub Release.

---

## License

[MIT](LICENSE) © Roessum
