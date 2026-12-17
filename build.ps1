param(
    [string]$Keystore = $env:NOTI_KEYSTORE_PATH,
    [string]$StorePass = $env:NOTI_KEYSTORE_PASS,
    [string]$KeyAlias = $(if ($env:NOTI_KEY_ALIAS) { $env:NOTI_KEY_ALIAS } else { 'notihighlights_release' }),
    [string]$KeyPass = $env:NOTI_KEY_PASS,
    [switch]$GenerateKeystore
)

$ErrorActionPreference = 'Stop'
$env:JAVA_TOOL_OPTIONS = '-Duser.language=en -Duser.country=US'

$Root = $PSScriptRoot

# Resolve the JDK from JAVA_HOME, javac on PATH, or user .jdks (no hardcoded username paths).
$JdkBin = $null
if ($env:JAVA_HOME -and (Test-Path (Join-Path $env:JAVA_HOME 'bin\javac.exe'))) {
    $JdkBin = Join-Path $env:JAVA_HOME 'bin'
} else {
    $javacCmd = Get-Command javac.exe -ErrorAction SilentlyContinue
    if ($javacCmd) {
        $JdkBin = Split-Path -Parent $javacCmd.Source
    } elseif ($env:USERPROFILE -and (Test-Path (Join-Path $env:USERPROFILE '.jdks'))) {
        $JdkBin = Get-ChildItem -Path (Join-Path $env:USERPROFILE '.jdks') -Directory -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending |
            ForEach-Object { Join-Path $_.FullName 'bin' } |
            Where-Object { Test-Path (Join-Path $_ 'javac.exe') } |
            Select-Object -First 1
    }
}
if (-not $JdkBin) { throw 'javac.exe not found. Set JAVA_HOME or add a JDK 17+ bin directory to PATH.' }

$Javac = Join-Path $JdkBin 'javac.exe'
$Jar = Join-Path $JdkBin 'jar.exe'
$Keytool = Join-Path $JdkBin 'keytool.exe'

# Resolve the Android SDK from ANDROID_SDK_ROOT / ANDROID_HOME / LOCALAPPDATA (no hardcoded username paths).
$SdkRoot = $env:ANDROID_SDK_ROOT
if (-not $SdkRoot) { $SdkRoot = $env:ANDROID_HOME }
if (-not $SdkRoot -and $env:LOCALAPPDATA) {
    $defaultSdk = Join-Path $env:LOCALAPPDATA 'Android\Sdk'
    if (Test-Path $defaultSdk) { $SdkRoot = $defaultSdk }
}
if (-not $SdkRoot) { throw 'Set ANDROID_HOME or ANDROID_SDK_ROOT to your Android SDK directory.' }
$AndroidJar = Join-Path $SdkRoot 'platforms\android-36\android.jar'
$BuildTools = Join-Path $SdkRoot 'build-tools\36.0.0'
if (-not (Test-Path $AndroidJar)) { throw "Android 36 platform not found: $AndroidJar" }
if (-not (Test-Path $BuildTools)) { throw "Build-tools 36.0.0 not found: $BuildTools" }
$Aapt2 = Join-Path $BuildTools 'aapt2.exe'
$D8 = Join-Path $BuildTools 'd8.bat'
$ZipAlign = Join-Path $BuildTools 'zipalign.exe'
$ApkSigner = Join-Path $BuildTools 'apksigner.bat'

if (-not $Keystore) { throw 'Signing keystore path is required. Set NOTI_KEYSTORE_PATH or pass -Keystore.' }
if (-not $StorePass) { throw 'Keystore password is required. Set NOTI_KEYSTORE_PASS or pass -StorePass.' }
if (-not $KeyPass) { $KeyPass = $StorePass }

$BuildDir = Join-Path $Root 'build'
$StubsOut = Join-Path $BuildDir 'stubs'
$GenOut = Join-Path $BuildDir 'gen'
$ClassesOut = Join-Path $BuildDir 'classes'
$DexOut = Join-Path $BuildDir 'dex'

if (Test-Path $BuildDir) {
    Remove-Item -Recurse -Force $BuildDir
}
New-Item -ItemType Directory -Force -Path $StubsOut, $GenOut, $ClassesOut, $DexOut | Out-Null

if (-not (Test-Path $Keystore)) {
    if (-not $GenerateKeystore) {
        throw "Signing keystore not found: $Keystore. Set NOTI_KEYSTORE_PATH or pass -GenerateKeystore."
    }
    $ksParent = Split-Path -Parent $Keystore
    if ($ksParent -and -not (Test-Path $ksParent)) {
        New-Item -ItemType Directory -Force -Path $ksParent | Out-Null
    }
    Write-Host "Generating keystore at $Keystore..."
    $p = Start-Process -FilePath $Keytool -ArgumentList @(
        '-genkeypair', '-v',
        '-keystore', $Keystore,
        '-storepass', $StorePass,
        '-alias', $KeyAlias,
        '-keypass', $KeyPass,
        '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000',
        '-dname', 'CN=NotiHighlightsAI,O=FurkanTsc,C=TR'
    ) -NoNewWindow -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "keytool failed with exit code $($p.ExitCode)" }
}

Write-Host '1. Compiling Xposed stubs...'
$StubFiles = Get-ChildItem -Recurse (Join-Path $Root 'xposed-stubs') -Filter '*.java' | Select-Object -ExpandProperty FullName
& $Javac -source 17 -target 17 -encoding UTF-8 -classpath $AndroidJar -d $StubsOut $StubFiles
if ($LASTEXITCODE -ne 0) { throw 'javac stubs failed' }
$StubsJar = Join-Path $BuildDir 'xposed_stubs.jar'
& $Jar cf $StubsJar -C $StubsOut .
if ($LASTEXITCODE -ne 0) { throw 'jar stubs failed' }

Write-Host '2. Syncing SCPM policy into assets...'
$PolicySource = Join-Path $Root 'notification_ai_scpm_policies.json'
$PolicyAsset = Join-Path $Root 'assets\notification_ai_scpm_policies.json'
if (-not (Test-Path $PolicySource)) { throw "Missing policy source: $PolicySource" }
Copy-Item -Force $PolicySource $PolicyAsset

Write-Host '3. Compiling resources...'
$ResZip = Join-Path $BuildDir 'res.zip'
& $Aapt2 compile --dir (Join-Path $Root 'res') -o $ResZip
if ($LASTEXITCODE -ne 0) { throw 'aapt2 compile failed' }

Write-Host '4. Linking base APK...'
$UnsignedBase = Join-Path $BuildDir 'unsigned_base.apk'
& $Aapt2 link -I $AndroidJar `
    --manifest (Join-Path $Root 'AndroidManifest.xml') `
    -A (Join-Path $Root 'assets') `
    --java $GenOut `
    -o $UnsignedBase `
    $ResZip
if ($LASTEXITCODE -ne 0) { throw 'aapt2 link failed' }

Write-Host '5. Compiling app Java sources...'
$SrcFiles = @()
$SrcFiles += Get-ChildItem -Recurse (Join-Path $Root 'src') -Filter '*.java' | Select-Object -ExpandProperty FullName
$SrcFiles += Get-ChildItem -Recurse $GenOut -Filter '*.java' | Select-Object -ExpandProperty FullName
& $Javac -source 17 -target 17 -encoding UTF-8 -classpath "$AndroidJar;$StubsJar" -d $ClassesOut $SrcFiles
if ($LASTEXITCODE -ne 0) { throw 'javac app failed' }

Write-Host '6. Running d8...'
$ClassFiles = Get-ChildItem -Recurse $ClassesOut -Filter '*.class' | Select-Object -ExpandProperty FullName
& $D8 --min-api 33 --lib $AndroidJar --output $DexOut $ClassFiles
if ($LASTEXITCODE -ne 0) { throw 'd8 failed' }

Write-Host '7. Packaging classes.dex into APK...'
$UnsignedApk = Join-Path $BuildDir 'unsigned.apk'
Copy-Item -Force $UnsignedBase $UnsignedApk
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::Open($UnsignedApk, [System.IO.Compression.ZipArchiveMode]::Update)
try {
    $existing = $zip.GetEntry('classes.dex')
    if ($existing) { $existing.Delete() }
    [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
        $zip,
        (Join-Path $DexOut 'classes.dex'),
        'classes.dex',
        [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
} finally {
    $zip.Dispose()
}

Write-Host '8. Aligning APK...'
$AlignedApk = Join-Path $BuildDir 'aligned.apk'
& $ZipAlign -f -p 4 $UnsignedApk $AlignedApk
if ($LASTEXITCODE -ne 0) { throw 'zipalign failed' }

Write-Host '9. Signing APK...'
$OutApk = Join-Path $BuildDir 'NotiHighlightsAI.apk'
& $ApkSigner sign `
    --ks $Keystore `
    --ks-key-alias $KeyAlias `
    "--ks-pass=pass:$StorePass" `
    "--key-pass=pass:$KeyPass" `
    --out $OutApk `
    $AlignedApk
if ($LASTEXITCODE -ne 0) { throw 'apksigner sign failed' }

& $ApkSigner verify --print-certs $OutApk
if ($LASTEXITCODE -ne 0) { throw 'apksigner verify failed' }

Write-Host "SUCCESS: Built $OutApk"
