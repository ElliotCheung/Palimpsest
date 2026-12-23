#Requires -Version 7.0
# Builds palimpsest_native.dll; checks and tests the binding (core) and the app;
# then builds the app to app/build/windows/x64/runner/Release/palimpsest.exe.
param(
    [string]$Flutter = (Join-Path $env:LOCALAPPDATA 'MusicTagReviewDev/flutter/bin/flutter.bat'),
    [switch]$SkipTests,
    [switch]$SkipApp
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if (!(Test-Path -LiteralPath $Flutter)) {
    $cmd = Get-Command flutter -ErrorAction SilentlyContinue
    if (!$cmd) { throw 'Flutter not found; run tool/bootstrap_flutter.ps1 or pass -Flutter <flutter.bat>.' }
    $Flutter = $cmd.Source
}
$Dart = Join-Path (Split-Path $Flutter) 'dart.bat'
# The bundled SDK is a git checkout owned by another account; trust it for
# this process only (no global git config change).
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'safe.directory'
$env:GIT_CONFIG_VALUE_0 = '*'
$env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
$env:DART_SUPPRESS_ANALYTICS = 'true'

function Invoke-Step([string]$What, [scriptblock]$Command) {
    & $Command | Out-Host
    if ($LASTEXITCODE) { throw "$What failed." }
}

& (Join-Path $PSScriptRoot 'build_native.ps1')
# The tests open the engine that was just built.
$env:PALIMPSEST_NATIVE = Join-Path $root 'build/native/Release/palimpsest_native.dll'

Push-Location (Join-Path $root 'core')
try {
    Invoke-Step 'pub get (core)' { & $Dart pub get }
    Invoke-Step 'Format check (core; run dart format lib test)' {
        & $Dart format --output=none --set-exit-if-changed lib test
    }
    Invoke-Step 'dart analyze (core)' { & $Dart analyze --fatal-infos }
    if (!$SkipTests) { Invoke-Step 'Core tests' { & $Dart test } }
} finally {
    Pop-Location
}

if ($SkipApp) { return }
Push-Location (Join-Path $root 'app')
try {
    Invoke-Step 'pub get (app)' { & $Flutter pub get }
    Invoke-Step 'Format check (app; run dart format lib test)' {
        & $Dart format --output=none --set-exit-if-changed lib test test_screens tool
    }
    Invoke-Step 'flutter analyze (app)' { & $Flutter analyze --fatal-infos }
    if (!$SkipTests) { Invoke-Step 'App tests' { & $Flutter test } }
    Invoke-Step 'Windows build' { & $Flutter build windows --release }
    Write-Host "Built $root\app\build\windows\x64\runner\Release\palimpsest.exe"
} finally {
    Pop-Location
}
