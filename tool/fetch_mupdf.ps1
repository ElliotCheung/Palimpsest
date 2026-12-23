#Requires -Version 7.0
# Fetches MuPDF 1.28.7 for Windows x64, prebuilt, into third_party/mupdf:
#   bin/mupdfcpp64.dll   shipped beside palimpsest.exe
#   lib/mupdfcpp64.lib   linked by palimpsest_native.dll
#   include/             MuPDF's headers
# It comes from the PyMuPDF 2.3 wheel on PyPI, which Artifex (MuPDF's maker)
# publishes. The download is checked against the SHA-256 below and refused if
# it differs. MuPDF is under the GNU AGPL 3.0: see "Licence" in README.md.
param([switch]$Force)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Split-Path -Parent $PSScriptRoot
$name = 'pymupdf-2.3-cp311-abi3-win_amd64.whl'
$url = "https://files.pythonhosted.org/packages/9b/26/6456d1f90d0099b0ad6b058c0ccc6bc779fd2a1f6c7e0875028b50426554/$name"
$sha256 = 'd6c767516bfe00c9b36edbd6f699f8a49638a1504bfeb07b46e248de15513bec'
$out = Join-Path $root 'third_party/mupdf'
$stamp = Join-Path $out 'version.txt'
if (!$Force -and (Test-Path -LiteralPath $stamp) -and ((Get-Content -LiteralPath $stamp -Raw).Trim() -eq $sha256)) {
    Write-Host "MuPDF is already in $out"
    return
}
$work = Join-Path $root 'build/mupdf'
New-Item -ItemType Directory -Force $work | Out-Null
$archive = Join-Path $work $name
if (!(Test-Path -LiteralPath $archive) -or
    (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $sha256) {
    Write-Host "Downloading $name (63 MB)"
    & curl.exe -fsSL --retry 4 --connect-timeout 30 $url -o $archive
    if ($LASTEXITCODE -ne 0) { throw 'The MuPDF download failed.' }
}
if ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $sha256) {
    throw 'MuPDF checksum mismatch. Do not use this archive.'
}
# A wheel is a zip. Only the three parts named above are taken out of it.
$unpacked = Join-Path $work 'wheel'
if (Test-Path -LiteralPath $unpacked) { Remove-Item -LiteralPath $unpacked -Recurse -Force }
$zip = Join-Path $work 'wheel.zip'
Copy-Item -LiteralPath $archive $zip -Force
Expand-Archive -LiteralPath $zip -DestinationPath $unpacked
Remove-Item -LiteralPath $zip
$from = Join-Path $unpacked 'pymupdf'
foreach ($need in 'mupdfcpp64.dll', 'mupdf-devel/lib/mupdfcpp64.lib', 'mupdf-devel/include/mupdf/fitz.h') {
    if (!(Test-Path -LiteralPath (Join-Path $from $need))) { throw "The wheel has no $need." }
}
if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Recurse -Force }
New-Item -ItemType Directory -Force (Join-Path $out 'bin'), (Join-Path $out 'lib') | Out-Null
Copy-Item -LiteralPath (Join-Path $from 'mupdfcpp64.dll') (Join-Path $out 'bin')
Copy-Item -LiteralPath (Join-Path $from 'mupdf-devel/lib/mupdfcpp64.lib') (Join-Path $out 'lib')
Copy-Item -LiteralPath (Join-Path $from 'mupdf-devel/include') (Join-Path $out 'include') -Recurse
Remove-Item -LiteralPath $unpacked -Recurse -Force
Set-Content -LiteralPath $stamp -Value $sha256 -NoNewline
Write-Host "MuPDF 1.28.7 is in $out"
