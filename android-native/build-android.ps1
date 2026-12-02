param(
    [string]$Sdk = $env:ANDROID_HOME,
    [string]$Ndk = $env:ANDROID_NDK_ROOT,
    [switch]$Offline,
    [switch]$Release
)

$ErrorActionPreference = 'Stop'
if (!$Sdk) { $Sdk = Join-Path $env:LOCALAPPDATA 'Android/Sdk' }
if (!$Ndk) { $Ndk = Join-Path $Sdk 'ndk/30.0.16248370' }
$llvm = Join-Path $Ndk 'toolchains/llvm/prebuilt/windows-x86_64/bin'
if (!(Test-Path -LiteralPath (Join-Path $llvm 'clang.exe'))) {
    throw "Android NDK compiler unavailable at $llvm"
}

$env:ANDROID_HOME = $Sdk
$env:CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER = Join-Path $llvm 'clang.exe'
$env:CARGO_TARGET_AARCH64_LINUX_ANDROID_RUSTFLAGS = '-C link-arg=--target=aarch64-linux-android24'
$env:CC_aarch64_linux_android = Join-Path $llvm 'clang.exe'
$env:CFLAGS_aarch64_linux_android = '--target=aarch64-linux-android24'
$env:AR_aarch64_linux_android = Join-Path $llvm 'llvm-ar.exe'
$env:CARGO_TARGET_DIR = Join-Path $PSScriptRoot 'target'

$cargoOptions = @('rustc', '--locked', '--manifest-path', "$PSScriptRoot/Cargo.toml", '--target', 'aarch64-linux-android')
$profile = 'debug'
$gradleTask = 'assembleDebug'
if ($Release) {
    $profile = 'release'
    $gradleTask = 'assembleRelease'
    $cargoOptions += '--release'
}
$gradleOptions = @('-p', "$PSScriptRoot/gradle", $gradleTask)
if ($Offline) {
    $cargoOptions += '--offline'
    $gradleOptions += '--offline'
}
$cargoOptions += @('--', '-C', 'link-arg=-Wl,-z,max-page-size=16384', '-C', 'link-arg=-Wl,--no-undefined')
cargo @cargoOptions
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

$libraries = Join-Path $PSScriptRoot "build/rust-libs/$profile/arm64-v8a"
New-Item -ItemType Directory -Force $libraries | Out-Null
Copy-Item -LiteralPath "$env:CARGO_TARGET_DIR/aarch64-linux-android/$profile/libezshare_android.so" -Destination $libraries
& "$PSScriptRoot/gradlew.bat" @gradleOptions
exit $LASTEXITCODE
