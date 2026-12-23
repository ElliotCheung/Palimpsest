#Requires -Version 7.0
param([string]$SdkRoot = "$env:LOCALAPPDATA\MusicTagReviewDev")
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$version = '3.47.5'
$sha256 = '0ccd71931f49c2fbe394b1eeb6d79af3d624058a043ea0d03d34160581624fb8'
$archive = Join-Path $SdkRoot "flutter_windows_$version-stable.zip"
$flutter = Join-Path $SdkRoot 'flutter\bin\flutter.bat'
New-Item -ItemType Directory -Force $SdkRoot | Out-Null
if (!(Test-Path $flutter)) {
    if (!(Test-Path $archive)) {
        Write-Output "Downloading official Flutter $version to $archive"
        $url = "https://storage.googleapis.com/flutter_infra_release/releases/stable/windows/flutter_windows_$version-stable.zip"
        $total = 1933437428L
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
