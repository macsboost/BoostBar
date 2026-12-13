# Builds BoostBar for Windows: the app, the screen savers, their scene pages and the installer.
#   pwsh windows/build.ps1 [-Version 1.3.73]
# Output: build/win/out/BoostBar-Setup.exe (+ .sha256). Needs the .NET SDK, Python 3 and Inno Setup 6.
param([string]$Version = "")
$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot -Parent)
if (-not $Version) { $Version = (Get-Content VERSION -Raw).Trim() }
Write-Host "Building BoostBar $Version for Windows"

$B = "build/win"
Remove-Item -Recurse -Force "$B/app", "$B/saver", "$B/savers", "$B/out" -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$B/savers", "$B/out", "build/saver" | Out-Null

dotnet build windows/BoostBar/BoostBar.csproj -c Release -p:Version=$Version -o "$B/app" --nologo
if ($LASTEXITCODE) { throw "app build failed" }
dotnet build windows/BoostBarSaver/BoostBarSaver.csproj -c Release -p:Version=$Version -o "$B/saver" --nologo
if ($LASTEXITCODE) { throw "screen saver build failed" }

# Signing (only when the workflow has set up the signing account; see windows/sign.ps1): BoostBar's own programs, before
# they're packed. The four .scr files below are copies of the signed BoostBarSaver.exe; the installer and its
# uninstaller are signed by Inno Setup through the same script.
$sign = (Resolve-Path windows/sign.ps1).Path
$signing = [bool]($env:BOOSTBAR_SIGN_METADATA -and $env:BOOSTBAR_SIGN_DLIB)
& $sign "$B/app/BoostBar.exe" "$B/saver/BoostBarSaver.exe"

# Licences: About ▸ Licenses opens THIRD-PARTY-NOTICES.txt next to BoostBar.exe
Copy-Item LICENSE, THIRD-PARTY-NOTICES.txt "$B/app/"

# The scene pages: the same self-contained three.js pages the Mac version uses for its preview window.
$three = "build/saver/three.min.js"; $gltf = "build/saver/GLTFLoader.js"
if (-not (Test-Path $three)) { Invoke-WebRequest https://cdn.jsdelivr.net/npm/three@0.147.0/build/three.min.js -OutFile $three }
if (-not (Test-Path $gltf)) { Invoke-WebRequest https://cdn.jsdelivr.net/npm/three@0.147.0/examples/js/loaders/GLTFLoader.js -OutFile $gltf }
foreach ($scene in "cars", "starships", "starlink", "jetrace") {
  python tools/build_saver_html.py $three $gltf "$B/savers/$scene.html" $scene
  if ($LASTEXITCODE) { throw "scene page $scene failed" }
}

# The screensaver pack ("Greatest Thing Since Flying Bread Screensaver Pack"): its own download, unpacked next to
# BoostBar.exe — the saver program under its four .scr names, its WebView2 libraries and the scene pages.
$P = "$B/pack"
Remove-Item -Recurse -Force $P -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$P/savers" | Out-Null
Get-ChildItem "$B/saver" -Exclude *.pdb | Copy-Item -Destination $P -Recurse -Force
foreach ($n in "BoostBarFlyingCars", "BoostBarStarships", "BoostBarStarlink", "BoostBarWatercraftRacing") { Copy-Item "$B/saver/BoostBarSaver.exe" "$P/$n.scr" }
Copy-Item "$B/savers/*.html" "$P/savers/"
Set-Content -NoNewline -Encoding ascii "$P/savers/pack.version" $Version
# Licences that travel with the pack: three.js (in every scene page), the WebView2 SDK libraries, and Watercraft Racing's
# own PolyForm Noncommercial terms with its Required Notice line.
Copy-Item THIRD-PARTY-NOTICES.txt "$P/savers/"
Copy-Item Saver/watercraft/LICENSE.md "$P/savers/Watercraft-LICENSE.md"
Copy-Item Saver/watercraft/NOTICE.md "$P/savers/Watercraft-NOTICE.md"
$nuget = (dotnet nuget locals global-packages --list) -replace '^global-packages:\s*', ''
$wv2 = Get-ChildItem (Join-Path $nuget.Trim() "microsoft.web.webview2") -Recurse -Include LICENSE.txt, LICENSE, license.txt -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $wv2) { throw "WebView2 SDK licence not found under $nuget" }
Copy-Item $wv2.FullName "$P/savers/WebView2-LICENSE.txt"
$zip = "$B/out/BoostBar-Screensavers-Windows.zip"
Compress-Archive -Path "$P/*" -DestinationPath $zip -Force
# published as .saverpack (still a zip): Macs on 1.3.114 and earlier update from the first ".zip" in a release
$pack = "$B/out/BoostBar-Screensavers-Windows.saverpack"
Move-Item -Force $zip $pack
$zip = $pack
$zh = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLowerInvariant()
"$zh  BoostBar-Screensavers-Windows.saverpack" | Set-Content -NoNewline -Encoding ascii "$zip.sha256"
Write-Host "Built $zip ($([math]::Round((Get-Item $zip).Length / 1MB, 1)) MB)"

$iscc = (Get-Command iscc -ErrorAction SilentlyContinue).Source
if (-not $iscc) { $iscc = "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe" }
$innoArgs = @("/DVersion=$Version", "/DBuildDir=$((Resolve-Path $B).Path)")
if ($signing) { $innoArgs += @("/DSign", ('/Sboostbarsign=pwsh.exe -NoProfile -ExecutionPolicy Bypass -File $q' + $sign + '$q $f')) }
& $iscc @innoArgs windows/installer/BoostBar.iss
if ($LASTEXITCODE) { throw "installer build failed" }

$exe = "$B/out/BoostBar-Setup.exe"
$hash = (Get-FileHash $exe -Algorithm SHA256).Hash.ToLowerInvariant()
"$hash  BoostBar-Setup.exe" | Set-Content -NoNewline -Encoding ascii "$exe.sha256"
Write-Host "Built $exe ($([math]::Round((Get-Item $exe).Length / 1MB, 1)) MB)  sha256 $hash"
