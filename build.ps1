# build.ps1
# Full build pipeline for LCE Xbox Dev Mode package.
# Usage: .\build.ps1 [-Config Debug|Release] [-Version 1.0.0.0]

param(
    [ValidateSet("Debug","Release")]
    [string]$Config = "Release",

    # Four-part version stamped into AppxManifest Identity and the output filename.
    # Must be in W.X.Y.Z format (all components 0-65535). Defaults to 1.0.0.1.
    [string]$Version = "1.0.0.1"
)

$ErrorActionPreference = "Stop"

# Validate version format (W.X.Y.Z, each component 0-65535)
if ($Version -notmatch '^\d+\.\d+\.\d+\.\d+$') {
    Write-Host "ERROR: -Version must be in W.X.Y.Z format (e.g. 1.2.0.0)" -ForegroundColor Red
    exit 1
}

$Root       = $PSScriptRoot
$SrcDir     = "$Root\source"
$PkgContent = "$Root\PackageContent"
$OutAppx    = "$Root\LCE_Xbox_$Version.appx"
$ClientSrc  = "$SrcDir\Minecraft.Client"

function Step([string]$msg) { Write-Host "`n==> $msg" -ForegroundColor Cyan }
function Die([string]$msg)  { Write-Host "ERROR: $msg" -ForegroundColor Red; exit 1 }

# ---------------------------------------------------------------------------
# 0. Stamp version into Common/BuildVer.h before source is compiled
# ---------------------------------------------------------------------------
Step "Stamping version $Version into BuildVer.h"

$BuildVerH = "$ClientSrc\Common\BuildVer.h"
if (-not (Test-Path $BuildVerH)) { Die "BuildVer.h not found at $BuildVerH" }

(Get-Content $BuildVerH) `
    -replace '(?<=VER_PRODUCTVERSION_STR_W\s+L")[^"]*(?=")', $Version |
    Set-Content $BuildVerH
Write-Host "  BuildVer.h updated."

# ---------------------------------------------------------------------------
# 1. Build Minecraft.Client.exe
# ---------------------------------------------------------------------------
Step "Building Minecraft.Client ($Config)"

$BuildDir = "$SrcDir\build"
if (-not (Test-Path "$BuildDir\CMakeCache.txt")) {
    # Let CMake discover the Visual Studio 2022 instance installed on the runner.
    # Do not hard-code the Community edition path.
    cmake -S $SrcDir -B $BuildDir -G "Visual Studio 17 2022" -A x64
    if ($LASTEXITCODE -ne 0) { Die "CMake configuration failed" }
}
cmake --build $BuildDir --config $Config --target MinecraftClient
if ($LASTEXITCODE -ne 0) { Die "Minecraft.Client build failed" }

# ---------------------------------------------------------------------------
# 2. Build Shims + LCE.Xbox shell
# ---------------------------------------------------------------------------
Step "Building Shims + LCE.Xbox shell ($Config)"

$MSBuild = &"${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe" `
    -latest -requires Microsoft.Component.MSBuild -find MSBuild\**\Bin\MSBuild.exe |
    Select-Object -First 1
if (-not $MSBuild) { Die "MSBuild not found." }

# Build shims to a temp folder so we can control exactly what goes into PackageContent
$ShimOut = "$Root\_shimout"
if (Test-Path $ShimOut) { Remove-Item $ShimOut -Recurse -Force }
New-Item -ItemType Directory -Path $ShimOut | Out-Null

& $MSBuild "$Root\LCEDevMode.sln" /p:Configuration=$Config /p:Platform=x64 `
    "/p:OutDir=$ShimOut\\" /m /nologo
if ($LASTEXITCODE -ne 0) { Die "Shim/shell build failed" }

# ---------------------------------------------------------------------------
# 3. Assemble PackageContent — clean every time
# ---------------------------------------------------------------------------
Step "Assembling PackageContent"

if (Test-Path $PkgContent) { Remove-Item $PkgContent -Recurse -Force }
New-Item -ItemType Directory -Path $PkgContent | Out-Null

$GameBuildDir = "$SrcDir\build\$Config"
if (-not (Test-Path $GameBuildDir)) { Die "Game build output not found at $GameBuildDir" }

# 1. Executable / DLL
$GameDll = Join-Path $GameBuildDir "MinecraftClient.dll"
if (-not (Test-Path -LiteralPath $GameDll -PathType Leaf)) {
    Die "MinecraftClient.dll was not produced at $GameDll; refusing to create a package that cannot launch."
}
Copy-Item -LiteralPath $GameDll -Destination $PkgContent -Force -ErrorAction Stop
$GameExe = Join-Path $GameBuildDir "MinecraftClient.exe"
if (Test-Path -LiteralPath $GameExe -PathType Leaf) {
    Copy-Item -LiteralPath $GameExe -Destination $PkgContent -Force -ErrorAction Stop
}
$PackagedGameDll = Join-Path $PkgContent "MinecraftClient.dll"
if (-not (Test-Path -LiteralPath $PackagedGameDll -PathType Leaf)) {
    Die "MinecraftClient.dll is missing from PackageContent after staging."
}
Write-Host "  Staged MinecraftClient.dll ($((Get-Item $PackagedGameDll).Length) bytes)"

# 2. Redistributable DLLs (iggy_w64.dll, mss64.dll etc.)
#    CMake copies source\x64\Release -> build root at configure time
if (Test-Path "$SrcDir\x64\Release") {
    robocopy "$SrcDir\x64\Release" $PkgContent /S /E /MT /R:0 /W:0 /NP | Out-Null
}
Get-ChildItem "$BuildDir\*.dll" | Copy-Item -Destination $PkgContent -Force

# XINPUT9_1_0.dll — not present on Xbox by default
Copy-Item "$env:SystemRoot\System32\XINPUT9_1_0.dll" $PkgContent -Force
# Note: D3DCompiler_47.dll and WINMM.dll intentionally NOT bundled —
# their dependency chains include PC-only DLLs not present on Xbox.

# 3. Game assets — mirrors the CMake robocopy exactly:
#    source\Minecraft.Client -> PackageContent, excluding source files and console-specific dirs
robocopy $ClientSrc $PkgContent /S /E /MT /R:0 /W:0 /NP `
    /XF "*.cpp" "*.c" "*.h" "*.hpp" "*.asm" `
        "*.xml" "*.lang" "*.vcxproj" "*.vcxproj.*" "*.sln" `
        "*.docx" "*.xls" "*.bat" "*.cmd" "*.ps1" "*.py" "*Test*" `
        "*.sfo" "*.at9" "*.sig" "*.trp" "*.TRP" "keystone_vita" `
        "icon0.png" "pic0.png" "pic1.png" "snd0.at9" "nptitle.dat" "param*.sfo" `
        "*.gameconfig" "*.spa" `
    /XD "Durango*" "Orbis*" "PS*" "Xbox" "sce_sys" "TROPDIR" "NPWR*" "pkgRedirects" "GameConfig" | Out-Null

# 4. Windows64Media — mirrors the CMake DurangoMedia patch step
if (Test-Path "$ClientSrc\DurangoMedia") {
    $wm = "$PkgContent\Windows64Media"
    New-Item -ItemType Directory -Path $wm -Force | Out-Null
    robocopy "$ClientSrc\DurangoMedia" $wm /S /E /MT /R:0 /W:0 /NP `
        /XF "*.h" "*.xml" "*.lang" "*.bat" | Out-Null
}

# 5. Shims + LCE.Xbox.exe from temp shim output — only the DLLs and EXE we want
@("dxgi.dll","xactengine3_7.dll","LCE.Xbox.exe") | ForEach-Object {
    $f = "$ShimOut\$_"
    if (Test-Path $f) { Copy-Item $f $PkgContent -Force }
    else { Write-Warning "Shim output missing: $_" }
}

# 6. Generate the UWP visual assets declared by Package.appxmanifest.
# The game asset robocopy above excludes Durango*, so these must be staged explicitly.
Step "Preparing UWP visual assets"

$AssetSource = "$ClientSrc\Durango"
$AssetDest = "$PkgContent\Assets"
New-Item -ItemType Directory -Path $AssetDest -Force | Out-Null

Add-Type -AssemblyName System.Drawing
function Write-ScaledPng([string]$Source, [string]$Destination, [int]$Width, [int]$Height) {
    if (-not (Test-Path $Source)) { Die "Required UWP source image not found: $Source" }
    $inputImage = [System.Drawing.Image]::FromFile($Source)
    try {
        $bitmap = New-Object System.Drawing.Bitmap($Width, $Height, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        try {
            $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
            try {
                $graphics.Clear([System.Drawing.Color]::Transparent)
                $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
                $graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
                $scale = [Math]::Min($Width / $inputImage.Width, $Height / $inputImage.Height)
                $drawWidth = [int][Math]::Round($inputImage.Width * $scale)
                $drawHeight = [int][Math]::Round($inputImage.Height * $scale)
                $x = [int](($Width - $drawWidth) / 2)
                $y = [int](($Height - $drawHeight) / 2)
                $graphics.DrawImage($inputImage, $x, $y, $drawWidth, $drawHeight)
            } finally { $graphics.Dispose() }
            $bitmap.Save($Destination, [System.Drawing.Imaging.ImageFormat]::Png)
        } finally { $bitmap.Dispose() }
    } finally { $inputImage.Dispose() }
    if (-not (Test-Path $Destination) -or (Get-Item $Destination).Length -eq 0) {
        Die "Failed to generate UWP visual asset: $Destination"
    }
}

Write-ScaledPng "$AssetSource\SmallLogo.png" "$AssetDest\Square150x150Logo.png" 150 150
Write-ScaledPng "$AssetSource\SmallLogo.png" "$AssetDest\Square44x44Logo.png" 44 44
Write-ScaledPng "$AssetSource\WideLogo.png" "$AssetDest\Wide310x150Logo.png" 310 150
Write-ScaledPng "$AssetSource\StoreLogo.png" "$AssetDest\StoreLogo.png" 50 50
Write-ScaledPng "$AssetSource\SplashScreen.png" "$AssetDest\SplashScreen.png" 620 300

# 7. Manifest and UWP assets — stamp the requested version into Identity before packaging
$manifestDest = "$PkgContent\AppxManifest.xml"
Copy-Item "$Root\LCE.Xbox\Package.appxmanifest" $manifestDest -Force
(Get-Content $manifestDest) `
    -replace '(?<=<Identity\b[^>]*\bVersion=")[^"]*(?=")', $Version |
    Set-Content $manifestDest
Write-Host "  Manifest version stamped: $Version"
if (Test-Path "$Root\LCE.Xbox\Assets") {
    Copy-Item "$Root\LCE.Xbox\Assets" "$PkgContent\Assets" -Recurse -Force
}

# Diagnose the PE import table and staged DLL inventory. This identifies
# missing/non-packaged transitive dependencies behind ERROR_MOD_NOT_FOUND (0x7E).
Step "Auditing MinecraftClient.dll dependencies"
$VsWhere = Join-Path "${env:ProgramFiles(x86)}" "Microsoft Visual Studio\Installer\vswhere.exe"
$DumpBin = $null
if (Test-Path $VsWhere) {
    $VcTools = & $VsWhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
    if ($VcTools) {
        $DumpBin = Get-ChildItem (Join-Path $VcTools "VC\Tools\MSVC") -Recurse -Filter dumpbin.exe |
            Where-Object { $_.FullName -match "\\Hostx64\\x64\\" } |
            Sort-Object FullName -Descending |
            Select-Object -First 1 -ExpandProperty FullName
    }
}
if (-not $DumpBin) { Die "dumpbin.exe not found; cannot audit MinecraftClient.dll imports." }
Write-Host "--- MinecraftClient.dll direct imports ---"
& $DumpBin /nologo /DEPENDENTS $PackagedGameDll
if ($LASTEXITCODE -ne 0) { Die "dumpbin dependency audit failed." }
Write-Host "--- Packaged DLL inventory ---"
Get-ChildItem $PkgContent -Filter "*.dll" -File |
    Sort-Object Name |
    ForEach-Object { "{0} ({1} bytes)" -f $_.Name, $_.Length }

Write-Host "PackageContent top-level:"
Get-ChildItem $PkgContent | Format-Table Name, Length -AutoSize

# ---------------------------------------------------------------------------
# 4. Create .appx
# ---------------------------------------------------------------------------
Step "Creating .appx"

$MakeAppx = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin" -Recurse -Filter makeappx.exe |
    Where-Object { $_.FullName -match "\\x64\\" } |
    Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName
if (-not $MakeAppx) { Die "makeappx.exe (x64) not found." }
Write-Host "  Using: $MakeAppx"

if (Test-Path $OutAppx) { Remove-Item $OutAppx -Force }
& $MakeAppx pack /d $PkgContent /p $OutAppx /nv
if ($LASTEXITCODE -ne 0) { Die "makeappx failed" }

# ---------------------------------------------------------------------------
# 5. Sign
# ---------------------------------------------------------------------------
Step "Signing .appx"

$CertPath = "$Root\LCE_DevMode.pfx"
$CertPass = "devmode"

if (-not (Test-Path $CertPath)) {
    Write-Host "  Generating self-signed certificate..."
    $cert = New-SelfSignedCertificate `
        -Type Custom -Subject "CN=BanditVault" `
        -KeyUsage DigitalSignature `
        -FriendlyName "LCE DevMode Cert" `
        -CertStoreLocation "Cert:\CurrentUser\My" `
        -TextExtension @("2.5.29.37={text}1.3.6.1.5.5.7.3.3","2.5.29.19={text}")
    $secPwd = ConvertTo-SecureString -String $CertPass -Force -AsPlainText
    Export-PfxCertificate -Cert $cert -FilePath $CertPath -Password $secPwd | Out-Null
    Write-Host "  Certificate saved to $CertPath"
}

$SignTool = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin" -Recurse -Filter signtool.exe |
    Where-Object { $_.FullName -match "\\x64\\" } |
    Sort-Object FullName -Descending |
    Select-Object -First 1 -ExpandProperty FullName
if (-not $SignTool) { Die "signtool.exe not found." }

& $SignTool sign /fd SHA256 /p $CertPass /f $CertPath $OutAppx
if ($LASTEXITCODE -ne 0) { Die "signtool failed" }

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------
Write-Host "`n==> Build complete!" -ForegroundColor Green
Write-Host "    Version : $Version"
Write-Host "    Package : $OutAppx"
Write-Host "    PC test : Run PackageContent\MinecraftClient.exe directly"
Write-Host "    Xbox    : Device Portal -> My games & apps -> Add -> $(Split-Path $OutAppx -Leaf)"
