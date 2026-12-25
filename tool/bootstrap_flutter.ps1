#Requires -Version 7.0
param([string]$SdkRoot = "$env:LOCALAPPDATA\MusicTagReviewDev")
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$version = '3.47.9'
$sha256 = 'd8e2b5977e09082c6440f89dc1aa887b94c8fbcc3b39222797046295a3f68a9e'
$archive = Join-Path $SdkRoot "flutter_windows_$version-stable.zip"
$flutter = Join-Path $SdkRoot 'flutter\bin\flutter.bat'
New-Item -ItemType Directory -Force $SdkRoot | Out-Null
# The version of the SDK that is there, if one is. Another than the pinned one
# makes way for it below, once the new archive is here and checked.
$stamp = Join-Path $SdkRoot 'flutter\bin\cache\flutter.version.json'
$found = if ((Test-Path $flutter) -and (Test-Path $stamp)) {
    (Get-Content $stamp -Raw | ConvertFrom-Json).frameworkVersion
}
if ($found -ne $version) {
    if (!(Test-Path $archive)) {
        Write-Output "Downloading official Flutter $version to $archive"
        $url = "https://storage.googleapis.com/flutter_infra_release/releases/stable/windows/flutter_windows_$version-stable.zip"
        $total = 1939451626L
        $chunk = 268435456L
        0..7 | ForEach-Object -Parallel {
            $start = [long]$_ * $using:chunk
            $end = [Math]::Min($start + $using:chunk - 1, $using:total - 1)
            $part = "$using:archive.part$_"
            if (!(Test-Path $part) -or (Get-Item $part).Length -ne ($end - $start + 1)) {
                & curl.exe -fsSL --retry 4 --connect-timeout 30 --range "$start-$end" $using:url -o $part
                if ($LASTEXITCODE -ne 0) { throw "Download failed for part $_" }
            }
        } -ThrottleLimit 6
        $out = [IO.File]::Create("$archive.partial")
        try {
            foreach ($i in 0..7) {
                $input = [IO.File]::OpenRead("$archive.part$i")
                try { $input.CopyTo($out) } finally { $input.Dispose() }
            }
        } finally { $out.Dispose() }
        Move-Item "$archive.partial" $archive
    }
    if ((Get-FileHash $archive -Algorithm SHA256).Hash.ToLowerInvariant() -ne $sha256) {
        throw 'Flutter SDK checksum mismatch. Do not use this archive.'
    }
    $old = Join-Path $SdkRoot 'flutter'
    if (Test-Path $old) {
        $aside = "$old-$(if ($found) { $found } else { 'old' })"
        if (Test-Path $aside) { $aside += "-$(Get-Date -Format yyyyMMdd-HHmmss)" }
        # Fails, and changes nothing, while a program still runs from it.
        Move-Item -LiteralPath $old -Destination $aside
        Write-Output "The Flutter that was here is now $aside. It can be deleted."
    }
    Write-Output 'Checksum verified. Extracting Flutter SDK.'
    & tar.exe -xf $archive -C $SdkRoot
    if ($LASTEXITCODE -ne 0) { throw 'Flutter extraction failed.' }
    foreach ($i in 0..7) {
        $part = "$archive.part$i"
        if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part }
    }
}
$env:FLUTTER_SUPPRESS_ANALYTICS = 'true'
$env:DART_SUPPRESS_ANALYTICS = 'true'
& $flutter --disable-analytics
& $flutter --version
& $flutter doctor -v
if ($LASTEXITCODE -ne 0) { throw 'Flutter doctor failed.' }
