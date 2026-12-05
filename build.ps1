# build.ps1 - build ClockIt: clockit.dll (the hook) + clockit.exe (the control tool), x64.
#
# Prefers MSVC (cl); if that isn't installed it falls back to clang-cl from LLVM. Either way it uses
# the MSVC CRT, so the clang-cl path still needs the VC++ Build Tools installed (for the CRT headers).
#
# clockit.exe is linked as a GUI app (/SUBSYSTEM:WINDOWS) so running it never flashes a console.

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot
function have($c) { [bool](Get-Command $c -ErrorAction SilentlyContinue) }

# --- clockit.dll can't be overwritten while it's injected in explorer; unload it first ---
if (Test-Path .\clockit.exe) {
    try { Start-Process -FilePath .\clockit.exe -ArgumentList '-u' -Wait -ErrorAction Stop | Out-Null } catch {}
    Start-Sleep -Milliseconds 500
}

# --- Path 1: MSVC 'cl' (via the Native Tools env, loaded on demand through vcvars) ---
$usedMsvc = $false
if (have cl) { $usedMsvc = $true }
else {
    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    if (Test-Path $vswhere) {
        $vsPath = & $vswhere -latest -products * `
            -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
        if ($vsPath) {
            $vcvars = Join-Path $vsPath 'VC\Auxiliary\Build\vcvars64.bat'
            if (Test-Path $vcvars) {
                cmd /c "`"$vcvars`" && set" | ForEach-Object {
                    if ($_ -match '^([^=]+)=(.*)$') { Set-Item -Path "env:$($matches[1])" -Value $matches[2] }
                }
                if (have cl) { $usedMsvc = $true }
            }
        }
    }
}

if ($usedMsvc) {
    Write-Host "Building with MSVC (cl)..."
    cl /nologo /O2 /MT /LD clockit.cpp /Fe:clockit.dll /link user32.lib
    if ($LASTEXITCODE) { throw "clockit.dll build failed ($LASTEXITCODE)." }
    cl /nologo /O2 /MT injector.cpp /Fe:clockit.exe /link user32.lib /SUBSYSTEM:WINDOWS
    if ($LASTEXITCODE) { throw "clockit.exe build failed ($LASTEXITCODE)." }
}
else {
    $clang = Get-Command clang-cl -ErrorAction SilentlyContinue
    if (-not $clang) {
        $cand = 'C:\Program Files\LLVM\bin\clang-cl.exe'
        if (Test-Path $cand) { $clang = $cand } else { throw "No compiler found: install Visual Studio C++ Build Tools or LLVM." }
    }
    $clang = if ($clang -is [string]) { $clang } else { $clang.Source }
    Write-Host "Building with clang-cl..."
    $common = @('/nologo', '/O2', '/MT', '-fuse-ld=lld')
    & $clang @common /LD clockit.cpp /Fe:clockit.dll /link user32.lib
    if ($LASTEXITCODE) { throw "clockit.dll build failed ($LASTEXITCODE)." }
    & $clang @common injector.cpp /Fe:clockit.exe /link user32.lib /SUBSYSTEM:WINDOWS
    if ($LASTEXITCODE) { throw "clockit.exe build failed ($LASTEXITCODE)." }
}

Remove-Item *.obj, *.lib, *.exp -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "Built clockit.dll + clockit.exe. Next:"
Write-Host "  .\clockit.exe -v       put the date on the clock (with a pop-up)"
Write-Host "  .\install.ps1            install autostart (logon + on shell restart)"
Write-Host "  .\sign.ps1               Authenticode-sign the binaries (optional)"
