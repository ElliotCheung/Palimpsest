#Requires -Version 7.0
# Builds palimpsest_native.dll with the Visual Studio C++ tools (no PATH changes)
# and puts MuPDF's DLL beside it, where the tests and the app look for it.
param([string]$Configuration = 'Release')
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$mupdf = Join-Path $root 'third_party/mupdf'
if (!(Test-Path -LiteralPath (Join-Path $mupdf 'lib/mupdfcpp64.lib'))) {
    & (Join-Path $PSScriptRoot 'fetch_mupdf.ps1')
}
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
if (!(Test-Path -LiteralPath $vswhere)) { throw 'Install Visual Studio C++ Build Tools first.' }
$vs = @(& $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -format json | ConvertFrom-Json)[0]
if (!$vs) { throw 'Visual Studio C++ workload not found.' }
$cmake = Join-Path $vs.installationPath 'Common7/IDE/CommonExtensions/Microsoft/CMake/CMake/bin/cmake.exe'
if (!(Test-Path -LiteralPath $cmake)) { throw 'Visual Studio CMake tools are missing.' }
$generator = if (([version]$vs.installationVersion).Major -ge 18) { 'Visual Studio 18 2026' } else { 'Visual Studio 17 2022' }
$build = Join-Path $root 'build/native'
$include = (Join-Path $mupdf 'include') -replace '\\', '/'
$library = (Join-Path $mupdf 'lib/mupdfcpp64.lib') -replace '\\', '/'
& $cmake -S (Join-Path $root 'native') -B $build -G $generator -A x64 `
    "-DPALIMPSEST_MUPDF_INCLUDE=$include" "-DPALIMPSEST_MUPDF_LIBRARY=$library" | Out-Host
if ($LASTEXITCODE) { throw 'CMake configure failed.' }
& $cmake --build $build --config $Configuration --parallel | Out-Host
if ($LASTEXITCODE) { throw 'Native build failed.' }
Copy-Item -LiteralPath (Join-Path $mupdf 'bin/mupdfcpp64.dll') (Join-Path $build $Configuration) -Force
Write-Host "Built $(Join-Path $build "$Configuration/palimpsest_native.dll")"
