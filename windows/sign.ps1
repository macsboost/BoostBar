# Signs Windows files with Microsoft Artifact Signing (Authenticode, timestamped).
#   pwsh windows/sign.ps1 <file> [<file> ...]
# Signs only when BOOSTBAR_SIGN_METADATA (the metadata.json naming the Artifact Signing account and certificate profile)
# and BOOSTBAR_SIGN_DLIB (Azure.CodeSigning.Dlib.dll, x64) are set, as the Windows workflow does on main; otherwise it
# does nothing, so local and pull-request builds stay unsigned. Sign-in comes from the Azure CLI (azure/login in CI).
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Files)
$ErrorActionPreference = "Stop"
$meta = $env:BOOSTBAR_SIGN_METADATA; $dlib = $env:BOOSTBAR_SIGN_DLIB
if (-not $meta -or -not $dlib) { Write-Host "Not signing (no signing account set up): $($Files -join ', ')"; exit 0 }

# The Windows SDK's x64 SignTool, newest first (the Artifact Signing library needs 10.0.22621 or later)
$tool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\signtool.exe" -ErrorAction SilentlyContinue |
  Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
if (-not $tool) { throw "signtool.exe not found in the Windows SDK" }

foreach ($f in $Files) {
  $path = (Resolve-Path $f).Path
  $ok = $false
  for ($try = 1; $try -le 3 -and -not $ok; $try++) {        # the signing service or the timestamp can fail for a moment
    & $tool.FullName sign /v /fd SHA256 /tr "http://timestamp.acs.microsoft.com" /td SHA256 /d "BoostBar" /du "https://biz-cord.com/boostbar" `
      /dlib $dlib /dmdf $meta $path
    $ok = $LASTEXITCODE -eq 0
    if (-not $ok) { Write-Host "Signing $path failed (try $try of 3)"; Start-Sleep -Seconds (10 * $try) }
  }
  if (-not $ok) { throw "could not sign $path" }
  $sig = Get-AuthenticodeSignature $path
  if ($sig.Status -ne "Valid") { throw "$path is not validly signed after signing: $($sig.Status) $($sig.StatusMessage)" }
  Write-Host "Signed $path by $($sig.SignerCertificate.Subject)"
}
