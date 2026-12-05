# sign.ps1 - Authenticode-sign dateit.dll + dateit.exe with your code-signing certificate.
#
# A rebuild (.\build.ps1) overwrites the binaries and drops any signature, so run this afterwards.
# dateit.dll can't be signed while it's injected in explorer, so this unloads it first and
# re-injects the freshly signed copy at the end.
#
#   .\sign.ps1                 -> sign with the default cert (subject matches CN=roessum.com), timestamped
#   .\sign.ps1 -Thumbprint ..  -> sign with a specific cert in Cert:\CurrentUser\My
#   .\sign.ps1 -NoReinject     -> don't re-inject dateit.dll after signing

param(
    [string]$Thumbprint,
    [string]$SubjectMatch = 'CN=roessum\.com',
    [switch]$NoReinject
)

$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $PSScriptRoot

$targets = @('dateit.dll', 'dateit.exe')
foreach ($t in $targets) { if (-not (Test-Path $t)) { throw "$t not found - run .\build.ps1 first." } }

# --- Locate signtool.exe from the Windows SDK ---
$sdkBin = 'C:\Program Files (x86)\Windows Kits\10\bin'
$signtool = Get-ChildItem $sdkBin -Recurse -Filter signtool.exe -ErrorAction SilentlyContinue |
    Where-Object FullName -match '\\x64\\' | Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName
if (-not $signtool) { throw "signtool.exe not found under $sdkBin - install the Windows SDK." }

# --- Pick the signing certificate ---
if (-not $Thumbprint) {
    $cert = Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert |
        Where-Object { $_.Subject -match $SubjectMatch -and $_.HasPrivateKey } |
        Sort-Object NotAfter -Descending | Select-Object -First 1
    if (-not $cert) { throw "No code-signing cert matching '$SubjectMatch' with a private key in Cert:\CurrentUser\My." }
    $Thumbprint = $cert.Thumbprint
}
Write-Host "Signing with cert $Thumbprint"

# --- dateit.dll is locked while injected: unload it so it can be overwritten ---
$reinject = $false
if (-not $NoReinject -and (Test-Path .\dateit.exe)) {
    Start-Process -FilePath .\dateit.exe -ArgumentList '-u' -Wait | Out-Null
    Start-Sleep -Seconds 1
    $reinject = $true
}

# --- Sign, with an RFC3161 timestamp so signatures outlive the cert's expiry ---
& $signtool sign /sha1 $Thumbprint /fd SHA256 /tr http://timestamp.digicert.com /td SHA256 $targets
if ($LASTEXITCODE) { throw "signtool failed ($LASTEXITCODE)." }

# --- Put the freshly signed dateit.dll back into explorer ---
if ($reinject) { Start-Process -FilePath .\dateit.exe -Wait | Out-Null }

Write-Host ""
Write-Host "Signatures:"
foreach ($f in $targets) {
    $s = Get-AuthenticodeSignature $f
    '  {0,-14} {1}  {2}' -f $f, $s.Status, $s.SignerCertificate.Subject
}
Write-Host ""
Write-Host "Status 'UnknownError' just means the self-signed root isn't trusted on this machine;"
Write-Host "the signature itself is valid and timestamped. To trust it locally, export the cert's"
Write-Host "public half (Export-Certificate) and import it into Trusted Root + Trusted Publishers (needs admin)."
