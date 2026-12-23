#Requires -Version 7.0
<#
Builds Palimpsest's setup, dist\setup\Palimpsest-<version>-setup.exe, from a built
app, and with -Install runs it: the one command that updates the installed
copy.

    pwsh -File tool/installer.ps1             # from the built app
    pwsh -File tool/installer.ps1 -Install    # and update the installed copy

-Version    the version to give it (default: the one in app\pubspec.yaml)
-Source     the folder with palimpsest.exe in it (default: what tool/build.ps1
            leaves, app\build\windows\x64\runner\Release)
-OutputDir  where the setup goes (default: dist\setup)
-Iscc       ISCC.exe of Inno Setup 6, when it is not found by itself
-Install    after building, run the setup silently
            (/VERYSILENT /SUPPRESSMSGBOXES /NORESTART)
-Test       build the setup that installs "Palimpsest (test)" beside an
            installed Palimpsest, for trying the installer itself
            (tool/installer_test.ps1 does that)
#>
param(
    [string]$Version,
    [string]$Source,
    [string]$OutputDir,
    [string]$Iscc,
    [switch]$Install,
    [switch]$Test
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

if (!$Version) {
    $line = Select-String -LiteralPath (Join-Path $root 'app\pubspec.yaml') -Pattern '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)'
    if (!$line) { throw 'app\pubspec.yaml names no version.' }
    $Version = $line.Matches[0].Groups[1].Value
}

if (!$Source) { $Source = Join-Path $root 'app\build\windows\x64\runner\Release' }
if (!(Test-Path -LiteralPath $Source)) {
    throw "No built app at $Source. Run tool/build.ps1 first, or pass -Source."
}
$Source = (Resolve-Path -LiteralPath $Source).Path
foreach ($needed in 'palimpsest.exe', 'palimpsest_native.dll', 'mupdfcpp64.dll', 'flutter_windows.dll', 'data\app.so') {
    if (!(Test-Path -LiteralPath (Join-Path $Source $needed))) {
        throw "Not a built Palimpsest: $needed is missing from $Source"
    }
}

if (!$OutputDir) { $OutputDir = Join-Path $root 'dist\setup' }
$OutputDir = [IO.Path]::GetFullPath($OutputDir)

if (!$Iscc) {
    $command = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    $Iscc = @(
        $(if ($command) { $command.Source }),
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) } | Select-Object -First 1
}
if (!$Iscc -or !(Test-Path -LiteralPath $Iscc -PathType Leaf)) {
    throw 'Inno Setup 6 was not found. Install it (winget install JRSoftware.InnoSetup), or pass -Iscc <path to ISCC.exe>.'
}

$defines = @("/DAppVersion=$Version", "/DSourceDir=$Source", "/DOutputDir=$OutputDir")
if ($Test) { $defines += '/DTestInstall' }
& $Iscc /Q @defines (Join-Path $root 'installer\palimpsest.iss')
if ($LASTEXITCODE -ne 0) { throw 'The installer did not compile.' }

$name = if ($Test) { "Palimpsest-$Version-test-setup.exe" } else { "Palimpsest-$Version-setup.exe" }
$setup = Get-Item -LiteralPath (Join-Path $OutputDir $name)
Write-Output "Setup: $($setup.FullName)"
Write-Output "SHA-256: $((Get-FileHash -LiteralPath $setup.FullName -Algorithm SHA256).Hash)"
Write-Output "Built from: $Source"

if ($Install) {
    $log = Join-Path ([IO.Path]::GetTempPath()) "palimpsest-setup-$PID.log"
    $run = Start-Process -FilePath $setup.FullName -Wait -PassThru -ArgumentList @(
        '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/LOG=`"$log`"")
    if ($run.ExitCode -ne 0) {
        if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 30 }
        # Setup's own codes: these are the ones a person can do something about.
        $why = switch ($run.ExitCode) {
            1 { 'Palimpsest is open. Close its window and run this again.' }
            { $_ -in 7, 8 } { 'Palimpsest is open, or an assistant''s connection could not be closed. Close the window (and the assistant) and run this again.' }
            default { "Setup ended with code $($run.ExitCode)." }
        }
        throw "Not installed. $why"
    }
    Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
    Write-Output "Installed Palimpsest $Version. An assistant that was connected has to reconnect: it starts a new helper."
}
