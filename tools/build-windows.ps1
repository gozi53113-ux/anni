#Requires -Version 5.1
<#
.SYNOPSIS
  Build NeKo VPN APK tren Windows.

.DESCRIPTION
  Script nay tu dong:
    1. Tao o dia tam ASCII neu duong dan chua dau tieng Viet.
    2. Kiem tra JDK, Android SDK, NDK, Git Bash.
    3. Build native TUN (neu chua co) bang compile-hevtun.sh.
    4. Tai/libv2ray.aar dung tag v26.7.5 (core tuong thich VLESS khong TLS).
    5. Build release APK cho arm64-v8a + armeabi-v7a va ky bang keys/.
    6. Copy APK ra thu muc dist/.

.EXAMPLES
  .\build-apk.bat
  .\build-apk.bat -Abi arm64-v8a
  .\build-apk.bat -Variant debug -SkipNative
  .\build-apk.bat -Clean -RebuildNative -Install
#>
[CmdletBinding()]
param(
    [ValidateSet("both", "arm64-v8a", "armeabi-v7a", "x86_64", "x86")]
    [string]$Abi = "both",

    [ValidateSet("release", "debug")]
    [string]$Variant = "release",

    [switch]$Clean,
    [switch]$SkipNative,
    [switch]$RebuildNative,
    [switch]$ForceAar,
    [switch]$Install,

    [string]$JavaHome,
    [string]$Sdk,
    [string]$Ndk,
    [string]$Keystore,
    [string]$StorePass,
    [string]$KeyAlias,
    [string]$KeyPass
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$OriginalLocation = Get-Location
$SubstDrive = $null
$BuildRoot = $RepoRoot
$TempShellScript = $null
$NdkShimDir = $null

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host "  [OK] $Message" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Message)
    Write-Host "  [!] $Message" -ForegroundColor Yellow
}

function Fail {
    param([string]$Message)
    throw $Message
}

# Windows PowerShell 5.1 chuyen stderr cua chuong trinh ngoai thanh loi khi
# ErrorActionPreference = Stop. Tam ha xuong Continue de van doc duoc exit code.
function Invoke-Native {
    param([scriptblock]$Script)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    try {
        & $Script
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

function Get-FreeDriveLetter {
    foreach ($c in [char[]]"NOPQRSTUVWXYZ") {
        $drive = "$c`:"
        if (-not (Test-Path -LiteralPath $drive)) {
            return $drive
        }
    }
    return $null
}

function Use-AsciiBuildRoot {
    if ($RepoRoot -notmatch "[^\x00-\x7F]") {
        return $RepoRoot
    }

    $drive = Get-FreeDriveLetter
    if (-not $drive) {
        Fail "Khong con o dia trong (N-Z) de tao duong dan tam ASCII."
    }

    $subst = Join-Path $env:SystemRoot "System32\subst.exe"
    Invoke-Native { & $subst $drive $RepoRoot }
    if ($LASTEXITCODE -ne 0) {
        Fail "Khong the tao o dia tam $drive cho $RepoRoot"
    }

    $script:SubstDrive = $drive
    Write-Ok "Da tao o dia tam $drive -> $RepoRoot"
    return "$drive\"
}

function Get-JavaMajor {
    param([string]$JavaExe)
    if (-not (Test-Path -LiteralPath $JavaExe)) {
        return 0
    }
    $output = (Invoke-Native { & $JavaExe -version 2>&1 } | Out-String)
    if ($output -match 'version "(?:1\.)?(\d+)') {
        return [int]$Matches[1]
    }
    return 0
}

function Resolve-JavaHome {
    param([string]$Requested)

    if ($Requested) {
        if (-not (Test-Path -LiteralPath (Join-Path $Requested "bin\java.exe"))) {
            Fail "JavaHome khong hop le: $Requested"
        }
        return $Requested
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    if ($env:JAVA_HOME) {
        $candidates.Add($env:JAVA_HOME)
    }

    $javaCmd = Get-Command java.exe -ErrorAction SilentlyContinue
    if ($javaCmd) {
        $candidates.Add((Split-Path -Parent (Split-Path -Parent $javaCmd.Source)))
    }

    $roots = @(
        (Join-Path $env:ProgramFiles "Eclipse Adoptium"),
        (Join-Path $env:ProgramFiles "Java"),
        (Join-Path $env:ProgramFiles "Microsoft"),
        (Join-Path $env:LOCALAPPDATA "Programs\Eclipse Adoptium")
    )
    foreach ($root in $roots) {
        if (Test-Path -LiteralPath $root) {
            Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue |
                ForEach-Object { $candidates.Add($_.FullName) }
        }
    }

    $fallback = $null
    foreach ($homeDir in ($candidates | Select-Object -Unique)) {
        $javaExe = Join-Path $homeDir "bin\java.exe"
        $major = Get-JavaMajor $javaExe
        if ($major -ge 21) {
            return $homeDir
        }
        if ($major -ge 17 -and -not $fallback) {
            $fallback = $homeDir
        }
    }

    if ($fallback) {
        Write-Warn "Khong tim thay JDK 21; dung JDK 17. Neu Gradle loi, hay cai JDK 21."
        return $fallback
    }

    Fail "Khong tim thay JDK 21/17. Cai JDK 21 hoac truyen -JavaHome 'C:\Program Files\...\jdk-21'."
}

function Resolve-AndroidSdk {
    param([string]$Requested)

    $candidates = New-Object System.Collections.Generic.List[string]
    if ($Requested) { $candidates.Add($Requested) }
    if ($env:ANDROID_HOME) { $candidates.Add($env:ANDROID_HOME) }
    if ($env:ANDROID_SDK_ROOT) { $candidates.Add($env:ANDROID_SDK_ROOT) }
    if ($env:LOCALAPPDATA) { $candidates.Add((Join-Path $env:LOCALAPPDATA "Android\Sdk")) }

    foreach ($s in ($candidates | Select-Object -Unique)) {
        if ((Test-Path -LiteralPath (Join-Path $s "platforms\android-37.1")) -and
            (Test-Path -LiteralPath (Join-Path $s "build-tools\37.0.0"))) {
            return $s
        }
    }

    $found = ($candidates | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1)
    if ($found) {
        Fail "SDK tai '$found' thieu platforms;android-37.1 hoac build-tools;37.0.0. Cai bang sdkmanager."
    }
    Fail "Khong tim thay Android SDK. Cai Android Studio hoac truyen -Sdk 'C:\Users\...\Android\Sdk'."
}

function Resolve-Ndk {
    param([string]$Requested, [string]$SdkRoot)

    $candidates = New-Object System.Collections.Generic.List[string]
    if ($Requested) { $candidates.Add($Requested) }
    $candidates.Add((Join-Path $SdkRoot "ndk\30.0.16248370"))

    foreach ($n in ($candidates | Select-Object -Unique)) {
        if ((Test-Path -LiteralPath (Join-Path $n "ndk-build")) -or
            (Test-Path -LiteralPath (Join-Path $n "ndk-build.cmd"))) {
            return $n
        }
    }

    $ndkRoot = Join-Path $SdkRoot "ndk"
    if (Test-Path -LiteralPath $ndkRoot) {
        $latest = Get-ChildItem -LiteralPath $ndkRoot -Directory |
            Sort-Object Name -Descending |
            Select-Object -First 1
        if ($latest) {
            Write-Warn "Khong thay NDK 30.0.16248370; dung $($latest.Name). Nen cai dung version trong workflow."
            return $latest.FullName
        }
    }

    Fail "Khong tim thay NDK. Cai 'ndk;30.0.16248370' bang sdkmanager hoac truyen -Ndk."
}

function Resolve-GitBash {
    $candidates = @(
        (Join-Path $env:ProgramFiles "Git\bin\bash.exe"),
        (Join-Path $env:ProgramFiles "Git\usr\bin\bash.exe")
    )
    if (${env:ProgramFiles(x86)}) {
        $candidates += (Join-Path ${env:ProgramFiles(x86)} "Git\bin\bash.exe")
    }
    foreach ($b in $candidates) {
        if ($b -and (Test-Path -LiteralPath $b)) {
            return $b
        }
    }

    $bash = Get-Command bash.exe -ErrorAction SilentlyContinue
    if ($bash) {
        if ($bash.Source -like "*\System32\bash.exe") {
            Fail "Chi thay WSL bash. Cai Git for Windows de build native TUN, hoac dung -SkipNative neu da co libs."
        }
        return $bash.Source
    }

    Fail "Khong tim thay Git Bash. Cai Git for Windows hoac dung -SkipNative neu da co libs."
}

function Test-NativeLibs {
    param([string]$Root, [string[]]$Abis)

    foreach ($a in $Abis) {
        $dir = Join-Path $Root "V2rayNG\app\libs\$a"
        foreach ($f in @("libhev-socks5-tunnel.so", "libhevsockstun.so")) {
            if (-not (Test-Path -LiteralPath (Join-Path $dir $f))) {
                return $false
            }
        }
    }
    return $true
}

function Copy-NativeLibs {
    param([string]$Root)

    $src = Join-Path $Root "libs"
    $dst = Join-Path $Root "V2rayNG\app\libs"
    if (-not (Test-Path -LiteralPath $src)) {
        Fail "Khong thay thu muc libs sau khi build native."
    }
    New-Item -ItemType Directory -Force -Path $dst | Out-Null
    Get-ChildItem -LiteralPath $src -Directory | ForEach-Object {
        $target = Join-Path $dst $_.Name
        New-Item -ItemType Directory -Force -Path $target | Out-Null
        Copy-Item -Path (Join-Path $_.FullName "*") -Destination $target -Recurse -Force
    }

    # Chi giu ban sao trong V2rayNG/app/libs; tranh libs/ nam roi trong repo.
    Remove-Item -LiteralPath $src -Recurse -Force -ErrorAction SilentlyContinue
}

function Get-Aar {
    param([string]$Root, [switch]$Force)

    $aarVersion = "v26.7.5"
    $aarUrl = "https://github.com/2dust/AndroidLibXrayLite/releases/download/$aarVersion/libv2ray.aar"
    $aarSha256 = "24D40BFD529430C273E52CDEB9DEC1C6F5C7E76DB632A908052248CE2C2EC325"
    $libsDir = Join-Path $Root "V2rayNG\app\libs"
    $aarPath = Join-Path $libsDir "libv2ray.aar"

    New-Item -ItemType Directory -Force -Path $libsDir | Out-Null

    $needDownload = $Force -or (-not (Test-Path -LiteralPath $aarPath))
    if (-not $needDownload) {
        $existingHash = (Get-FileHash -LiteralPath $aarPath -Algorithm SHA256).Hash
        if ($existingHash -ne $aarSha256) {
            Write-Warn "libv2ray.aar hien tai khong phai $aarVersion; se tai lai."
            $needDownload = $true
        }
    }

    if (-not $needDownload) {
        Write-Ok "libv2ray.aar $aarVersion da co."
        return
    }

    Write-Step "Tai libv2ray.aar $aarVersion"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $tmp = Join-Path $env:TEMP ("libv2ray-" + [guid]::NewGuid().ToString("N") + ".aar")
    try {
        Invoke-WebRequest -Uri $aarUrl -OutFile $tmp -UseBasicParsing
        $downloadedHash = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash
        if ($downloadedHash -ne $aarSha256) {
            Fail "SHA256 cua libv2ray.aar khong khop. File tai ve bi loi hoac tag da doi."
        }
        Move-Item -LiteralPath $tmp -Destination $aarPath -Force
    }
    finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
    Write-Ok "Da tai $aarPath"
}

function Read-KeystoreInfo {
    param([string]$Path)

    $info = @{}
    if (-not (Test-Path -LiteralPath $Path)) {
        return $info
    }

    foreach ($line in Get-Content -LiteralPath $Path) {
        if ($line -match "^\s*Keystore\s*:\s*(.+?)\s*$") {
            $info.Keystore = $Matches[1]
        }
        elseif ($line -match "^\s*Alias\s*:\s*(.+?)\s*$") {
            $info.Alias = $Matches[1]
        }
        elseif ($line -match "^\s*StorePass\s*:\s*(.+?)\s*$") {
            $info.StorePass = $Matches[1]
        }
        elseif ($line -match "^\s*KeyPass\s*:\s*(.+?)\s*$") {
            $info.KeyPass = $Matches[1]
        }
    }
    return $info
}

function Resolve-Signing {
    param(
        [string]$Root,
        [string]$KeystoreArg,
        [string]$StorePassArg,
        [string]$KeyAliasArg,
        [string]$KeyPassArg
    )

    $info = Read-KeystoreInfo (Join-Path $Root "keys\keystore-info.txt")

    $localJks = Join-Path $Root "keys\neko-release.jks"

    # Uu tien file trong repo; duong dan trong keystore-info.txt co the la
    # duong dan tam cua lan build truoc (vi du o dia subst N:).
    $jks = $KeystoreArg
    if (-not $jks -and (Test-Path -LiteralPath $localJks)) {
        $jks = $localJks
    }
    if (-not $jks -and $info.Keystore -and (Test-Path -LiteralPath $info.Keystore)) {
        $jks = $info.Keystore
    }
    if (-not $jks) {
        $jks = $localJks
    }

    $alias = if ($KeyAliasArg) { $KeyAliasArg } else { $info.Alias }
    $store = if ($StorePassArg) { $StorePassArg } else { $info.StorePass }
    $key = if ($KeyPassArg) { $KeyPassArg } else { $info.KeyPass }

    if (-not (Test-Path -LiteralPath $jks)) {
        Fail "Khong thay keystore '$jks'. Chay tools\create-keystore.ps1 hoac dung -Variant debug."
    }
    if (-not $alias -or -not $store -or -not $key) {
        Fail "Thieu alias/mat khau ky. Kiem tra keys\keystore-info.txt hoac truyen -KeyAlias/-StorePass/-KeyPass."
    }

    return @{
        Path = $jks
        Alias = $alias
        StorePass = $store
        KeyPass = $key
    }
}

function Convert-ToPosixPath {
    param([string]$Path)
    return ($Path -replace "\\", "/")
}

# Mot so ban NDK tren Windows chi co ndk-build.cmd, trong khi
# compile-hevtun.sh goi "$NDK_HOME/ndk-build" (khong co .cmd). Tao shim
# goi thang make.exe giong noi dung ndk-build.cmd cua NDK.
function New-NdkBuildShim {
    param([string]$NdkRoot)

    $make = Join-Path $NdkRoot "prebuilt\windows-x86_64\bin\make.exe"
    $makefile = Join-Path $NdkRoot "build\core\build-local.mk"
    if (-not (Test-Path -LiteralPath $make) -or -not (Test-Path -LiteralPath $makefile)) {
        Fail "NDK khong co make.exe/build-local.mk de tao shim ndk-build."
    }

    $shimDir = Join-Path $env:TEMP ("neko-ndk-shim-" + $PID)
    New-Item -ItemType Directory -Force -Path $shimDir | Out-Null

    $makePosix = Convert-ToPosixPath $make
    $makefilePosix = Convert-ToPosixPath $makefile
    $content = "#!/bin/sh`nset -e`nunset PYTHONHOME`nunset PYTHONPATH`nexec `"$makePosix`" -O -f `"$makefilePosix`" SHELL=cmd `"`$@`"`n"
    [IO.File]::WriteAllText((Join-Path $shimDir "ndk-build"), $content, (New-Object System.Text.UTF8Encoding($false)))

    $script:NdkShimDir = $shimDir
    return $shimDir
}

try {
    Write-Host "==============================================" -ForegroundColor Magenta
    Write-Host "  NeKo VPN - Windows build" -ForegroundColor Magenta
    Write-Host "==============================================" -ForegroundColor Magenta

    $BuildRoot = Use-AsciiBuildRoot
    Write-Ok "Repo: $BuildRoot"

    $java = Resolve-JavaHome $JavaHome
    Write-Ok "JDK: $java"

    $sdkRoot = Resolve-AndroidSdk $Sdk
    Write-Ok "Android SDK: $sdkRoot"

    $ndkRoot = Resolve-Ndk $Ndk $sdkRoot
    Write-Ok "Android NDK: $ndkRoot"

    $env:JAVA_HOME = $java
    $env:ANDROID_HOME = $sdkRoot
    $env:ANDROID_SDK_ROOT = $sdkRoot
    $env:PATH = (Join-Path $java "bin") + ";" + (Join-Path $sdkRoot "platform-tools") + ";" + $env:PATH

    $sdkForProperties = $sdkRoot.Replace("\", "\\")
    $localProperties = Join-Path $BuildRoot "V2rayNG\local.properties"
    Set-Content -LiteralPath $localProperties -Value "sdk.dir=$sdkForProperties" -Encoding ASCII

    $abis = if ($Abi -eq "both") { @("arm64-v8a", "armeabi-v7a") } else { @($Abi) }

    if ($RebuildNative) { $SkipNative = $false }
    if (-not $SkipNative) {
        if (Test-NativeLibs $BuildRoot $abis) {
            Write-Ok "Native TUN libs da co; bo qua build (dung -RebuildNative neu muon build lai)."
        }
        else {
            Write-Step "Build native TUN (hev-socks5-tunnel)"
            $bash = Resolve-GitBash
            $buildRootPosix = Convert-ToPosixPath $BuildRoot

            $ndkForBuild = $ndkRoot
            if (-not (Test-Path -LiteralPath (Join-Path $ndkRoot "ndk-build"))) {
                $ndkForBuild = New-NdkBuildShim $ndkRoot
                Write-Ok "NDK chi co ndk-build.cmd; dung shim goi make.exe."
            }
            $ndkPosix = Convert-ToPosixPath $ndkForBuild

            $sourceSh = Join-Path $BuildRoot "compile-hevtun.sh"
            if (-not (Test-Path -LiteralPath $sourceSh)) {
                Fail "Khong thay compile-hevtun.sh"
            }

            $TempShellScript = Join-Path $BuildRoot (".compile-hevtun-" + $PID + ".sh")
            $content = [IO.File]::ReadAllText($sourceSh) -replace "`r`n", "`n"
            [IO.File]::WriteAllText($TempShellScript, $content, (New-Object System.Text.UTF8Encoding($false)))

            $env:NDK_HOME = $ndkPosix
            $tempName = Split-Path -Leaf $TempShellScript
            Invoke-Native { & $bash -lc "cd '$buildRootPosix' && bash './$tempName'" }
            if ($LASTEXITCODE -ne 0) {
                Fail "Build native TUN that bai (exit $LASTEXITCODE)."
            }
            Copy-NativeLibs $BuildRoot
            Write-Ok "Da build va copy native TUN libs."
        }
    }
    else {
        Write-Warn "Bo qua build native TUN (-SkipNative)."
    }

    Get-Aar $BuildRoot -Force:$ForceAar

    $gradleArgs = @()
    if ($Clean) { $gradleArgs += "clean" }
    $variantCap = if ($Variant -eq "debug") { "Debug" } else { "Release" }
    $gradleArgs += ":app:assemblePlaystore$variantCap"
    $gradleArgs += "-PABI_FILTERS=$($abis -join ';')"

    if ($Variant -eq "release") {
        $signing = Resolve-Signing $BuildRoot $Keystore $StorePass $KeyAlias $KeyPass
        $gradleArgs += "-Pandroid.injected.signing.store.file=$($signing.Path)"
        $gradleArgs += "-Pandroid.injected.signing.store.password=$($signing.StorePass)"
        $gradleArgs += "-Pandroid.injected.signing.key.alias=$($signing.Alias)"
        $gradleArgs += "-Pandroid.injected.signing.key.password=$($signing.KeyPass)"
        Write-Ok "Ky release bang: $($signing.Path)"
    }
    else {
        Write-Warn "Build debug: APK dung debug key, khong dung de phat hanh."
    }

    $gradleArgs += "--console=plain"

    Write-Step "Gradle: $($gradleArgs -join ' ')"
    Push-Location (Join-Path $BuildRoot "V2rayNG")
    try {
        Invoke-Native { & .\gradlew.bat @gradleArgs }
        if ($LASTEXITCODE -ne 0) {
            Fail "Gradle that bai (exit $LASTEXITCODE)."
        }
    }
    finally {
        Pop-Location
    }

    $gradleFile = Join-Path $BuildRoot "V2rayNG\app\build.gradle.kts"
    $versionMatch = Select-String -LiteralPath $gradleFile -Pattern 'versionName\s*=\s*"([^"]+)"' | Select-Object -First 1
    if (-not $versionMatch) {
        Fail "Khong doc duoc versionName tu build.gradle.kts"
    }
    $versionName = $versionMatch.Matches[0].Groups[1].Value

    $apkDir = Join-Path $BuildRoot "V2rayNG\app\build\outputs\apk\playstore\$Variant"
    $apks = @(Get-ChildItem -LiteralPath $apkDir -Filter "*.apk" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "*$versionName*" -and $_.Name -notlike "*unaligned*" })

    if ($apks.Count -eq 0) {
        Fail "Khong thay APK cho version $versionName trong $apkDir"
    }

    $distDir = Join-Path $BuildRoot "dist"
    New-Item -ItemType Directory -Force -Path $distDir | Out-Null

    Write-Step "Copy APK ra dist"
    $copied = @()
    foreach ($apk in $apks) {
        $name = if ($Variant -eq "debug") { "debug-$($apk.Name)" } else { $apk.Name }
        $dest = Join-Path $distDir $name
        Copy-Item -LiteralPath $apk.FullName -Destination $dest -Force
        $hash = (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash
        $sizeMb = [Math]::Round((Get-Item -LiteralPath $dest).Length / 1MB, 2)
        $displayDest = Join-Path (Join-Path $RepoRoot "dist") $name
        Write-Host ("  {0}  ({1} MB)" -f $displayDest, $sizeMb) -ForegroundColor White
        Write-Host ("    SHA256: {0}" -f $hash) -ForegroundColor DarkGray
        $copied += $dest
    }

    if ($Install) {
        Write-Step "Cai APK len thiet bi"
        $adb = Join-Path $sdkRoot "platform-tools\adb.exe"
        if (-not (Test-Path -LiteralPath $adb)) {
            $adbCmd = Get-Command adb.exe -ErrorAction SilentlyContinue
            if ($adbCmd) { $adb = $adbCmd.Source }
        }
        if (-not (Test-Path -LiteralPath $adb)) {
            Fail "Khong thay adb.exe"
        }

        $devices = @(Invoke-Native { & $adb devices } | Select-String "device$")
        if ($devices.Count -eq 0) {
            Fail "Khong co thiet bi Android nao dang ket noi (adb devices)."
        }

        $deviceAbi = (Invoke-Native { & $adb shell getprop ro.product.cpu.abi 2>$null } | Out-String).Trim()
        $wanted = if ($deviceAbi -match "arm64") { "arm64-v8a" }
                  elseif ($deviceAbi -match "armeabi") { "armeabi-v7a" }
                  elseif ($deviceAbi -eq "x86_64") { "x86_64" }
                  elseif ($deviceAbi -eq "x86") { "x86" }
                  else { "" }

        $installApk = $null
        if ($wanted) {
            $installApk = $copied | Where-Object { $_ -like "*_$wanted.apk" } | Select-Object -First 1
        }
        if (-not $installApk) {
            $installApk = $copied | Select-Object -First 1
            Write-Warn "Khong co APK dung ABI '$deviceAbi'; thu cai $([IO.Path]::GetFileName($installApk))."
        }

        Invoke-Native { & $adb install -r $installApk }
        if ($LASTEXITCODE -ne 0) {
            Fail "adb install that bai (exit $LASTEXITCODE)."
        }
        Write-Ok "Da cai $([IO.Path]::GetFileName($installApk))"
    }

    Write-Host ""
    Write-Host "BUILD THANH CONG" -ForegroundColor Green
    Write-Host "APK nam trong: $(Join-Path $RepoRoot 'dist')" -ForegroundColor Green
    Write-Host ""
}
catch {
    Write-Host ""
    Write-Host "BUILD THAT BAI: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    Set-Location $OriginalLocation
    if ($TempShellScript -and (Test-Path -LiteralPath $TempShellScript)) {
        Remove-Item -LiteralPath $TempShellScript -Force -ErrorAction SilentlyContinue
    }
    if ($NdkShimDir -and (Test-Path -LiteralPath $NdkShimDir)) {
        Remove-Item -LiteralPath $NdkShimDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($SubstDrive) {
        $subst = Join-Path $env:SystemRoot "System32\subst.exe"
        Invoke-Native { & $subst $SubstDrive /D | Out-Null }
    }
}
