#Requires -Version 7.0
<#
Tries the installer for real, beside an installed Palimpsest and without touching
it: builds the "Palimpsest (test)" setup (another identity, another folder,
another Start menu entry), installs it into -Folder, installs over it while
an unseen `palimpsest.exe --mcp` runs from that folder (with the "Open with"
box ticked), and uninstalls it. Fails if a file was not replaced or anything
is left behind.

    pwsh -File tool/installer_test.ps1

-Folder  where the test copy goes (default: a new folder under %TEMP%);
         it must not exist yet
-Source  the built app (default: app\build\windows\x64\runner\Release)
-Iscc    ISCC.exe of Inno Setup 6, when it is not found by itself

It ends only the helpers it started itself, and only through the setup
under test. No window is opened.
#>
param(
    [string]$Folder = (Join-Path ([IO.Path]::GetTempPath()) "palimpsest-install-test-$PID"),
    [string]$Source,
    [string]$Iscc
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if (!$Source) { $Source = Join-Path $root 'app\build\windows\x64\runner\Release' }
$Source = (Resolve-Path -LiteralPath $Source).Path
$Folder = [IO.Path]::GetFullPath($Folder)
if (Test-Path -LiteralPath $Folder) { throw "$Folder exists already. Name a folder that does not." }

$app = Join-Path $Folder 'app'
$work = Join-Path $Folder 'work'
New-Item -ItemType Directory -Force $work | Out-Null
$key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\{9FA39566-959E-4124-A58D-2B79FD673D39}_is1'
$menu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Palimpsest (test)'
$link = Join-Path $menu 'Palimpsest (test).lnk'
$mutexName = 'PalimpsestRunning-6E0B6C0B-5B0E-4B55-9B6C-2D1F6B0C7A41-test'
# What the "Open with" box adds, and uninstalling takes away again.
$progId = 'HKCU:\Software\Classes\Palimpsest.Document-test'
$offered = 'HKCU:\Software\Classes\.pdf\OpenWithProgids'
function Test-Offered { $null -ne (Get-ItemProperty -LiteralPath $offered -Name 'Palimpsest.Document-test' -ErrorAction SilentlyContinue) }
$silent = '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART'
$helpers = [Collections.Generic.List[Diagnostics.Process]]::new()

function Need($path) { if (!(Test-Path -LiteralPath $path)) { throw "Missing: $path" } }
function Gone($path) { if (Test-Path -LiteralPath $path) { throw "Still there: $path" } }
function Build-Setup([string]$From, [string]$Name) {
    $out = Join-Path $work "setup-$Name"
    $arguments = @{ Source = $From; OutputDir = $out; Test = $true; Version = '0.0.1' }
    if ($Iscc) { $arguments.Iscc = $Iscc }
    & (Join-Path $PSScriptRoot 'installer.ps1') @arguments | Out-Host
    (Get-Item (Join-Path $out 'Palimpsest-0.0.1-test-setup.exe')).FullName
}
function Invoke-Setup([string]$Setup, [string]$Log, [string[]]$More = @()) {
    $run = Start-Process -FilePath $Setup -Wait -PassThru -ArgumentList (
        $silent + "/DIR=`"$app`"" + "/LOG=`"$Log`"" + $More)
    $run.ExitCode
}
# `palimpsest.exe --mcp` as an assistant's host starts it: no window, and alive
# for as long as its input stays open.
function Start-Helper {
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $app 'palimpsest.exe'), '--mcp')
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.CreateNoWindow = $true
    $helper = [Diagnostics.Process]::Start($start)
    $helpers.Add($helper)
    Start-Sleep -Seconds 4
    if ($helper.HasExited) { throw "The helper closed by itself with code $($helper.ExitCode)." }
    $helper
}
function Assert-Closed($helper, [string]$By) {
    if (!$helper.WaitForExit(5000)) { throw "$By left the helper running (process $($helper.Id))." }
    Write-Output "$By closed the helper (process $($helper.Id))."
}
function Get-Hashes([string]$Dir) {
    $table = @{}
    Get-ChildItem -LiteralPath $Dir -Recurse -File | ForEach-Object {
        $table[$_.FullName.Substring($Dir.Length).TrimStart('\')] = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
    }
    $table
}

try {
    # Another version: the same app with a byte added to every file, so
    # that each file has to be replaced to become it. (It is only ever
    # installed, never run.)
    $other = Join-Path $work 'other'
    Copy-Item -LiteralPath $Source -Destination $other -Recurse
    Get-ChildItem -LiteralPath $other -Recurse -File | ForEach-Object {
        $stream = [IO.File]::Open($_.FullName, 'Append'); $stream.WriteByte(0); $stream.Dispose()
    }
    $otherSetup = Build-Setup $other 'other'
    $realSetup = Build-Setup $Source 'real'
    $readme = (Get-FileHash -LiteralPath (Join-Path $root 'README.md') -Algorithm SHA256).Hash
    $licence = (Get-FileHash -LiteralPath (Join-Path $root 'LICENSE') -Algorithm SHA256).Hash
    $real = Get-Hashes $Source; $real['README.md'] = $readme; $real['LICENSE.txt'] = $licence
    $wanted = Get-Hashes $other; $wanted['README.md'] = $readme; $wanted['LICENSE.txt'] = $licence
    function Assert-Installed($want, [string]$What) {
        $now = Get-Hashes $app
        $stale = @($want.Keys | Where-Object { $now[$_] -ne $want[$_] })
        if ($stale) { throw "Not $What`: $($stale -join ', ')" }
    }

    # 1. A first install.
    $code = Invoke-Setup $realSetup (Join-Path $work 'install.log')
    if ($code -ne 0) { Get-Content (Join-Path $work 'install.log') -Tail 30; throw "Setup ended with code $code." }
    foreach ($file in 'palimpsest.exe', 'palimpsest_native.dll', 'mupdfcpp64.dll', 'flutter_windows.dll', 'data\app.so', 'data\icudtl.dat', 'README.md', 'LICENSE.txt', 'unins000.exe') {
        Need (Join-Path $app $file)
    }
    Need $link
    if ((Get-ItemProperty $key).DisplayVersion -ne '0.0.1') { throw 'Installed apps does not list the version.' }
    Assert-Installed $real 'installed as built'
    Gone $progId
    if (Test-Offered) { throw 'Setup listed Palimpsest under Open with although the box was not ticked.' }
    Write-Output "Installed: $($real.Count) files, a Start menu entry and an entry under Installed apps."

    # 2. An open window holds setup off, and nothing changes.
    $helper = Start-Helper
    $mutex = [Threading.Mutex]::new($false, $mutexName)
    try {
        $code = Invoke-Setup $otherSetup (Join-Path $work 'refused.log')
    } finally {
        $mutex.Dispose()
    }
    if ($code -eq 0) { throw 'Setup installed over a copy whose window is open.' }
    if ($helper.HasExited) { throw 'Setup closed the helper although it then refused.' }
    Assert-Installed $real 'left alone by the refused setup'
    Write-Output "With a window open, setup refused (code $code) and changed nothing."

    # 3. Installing over it while the unseen helper runs from the folder.
    $locked = @('palimpsest.exe', 'palimpsest_native.dll', 'flutter_windows.dll' | Where-Object {
        try { [IO.File]::Open((Join-Path $app $_), 'Open', 'ReadWrite', 'None').Dispose(); $false } catch { $true }
    })
    if ('palimpsest.exe' -notin $locked) { throw 'The helper does not hold palimpsest.exe: the test proves nothing.' }
    $log = Join-Path $work 'over.log'
    $code = Invoke-Setup $otherSetup $log @('/TASKS=openwith')
    if ($code -ne 0) { Get-Content $log -Tail 40; throw "Setup over the running helper ended with code $code." }
    $command = (Get-ItemProperty -LiteralPath (Join-Path $progId 'shell\open\command')).'(default)'
    if ($command -ne "`"$(Join-Path $app 'palimpsest.exe')`" `"%1`"") { throw "Open with would run: $command" }
    if (!(Test-Offered)) { throw 'With the box ticked, Palimpsest is not listed under Open with for PDF files.' }
    Assert-Closed $helper 'Setup'
    Assert-Installed $wanted 'replaced'
    $inUse = Select-String -LiteralPath $log -Pattern 'in use|RestartReplace|Will restart'
    if ($inUse) { $inUse | Select-Object -First 5 | Out-Host; throw 'Setup met a file in use.' }
    Write-Output "Installed the other version over it: all $($wanted.Count) files were replaced (the helper held $($locked -join ', '))."

    # And back to the real build, which the next helper can run.
    $code = Invoke-Setup $realSetup (Join-Path $work 'back.log')
    if ($code -ne 0) { throw "Setup back to the real build ended with code $code." }
    Assert-Installed $real 'replaced back'
    # 4. Uninstalling, again with a helper running.
    $helper = Start-Helper
    $run = Start-Process -FilePath (Join-Path $app 'unins000.exe') -Wait -PassThru -ArgumentList $silent
    if ($run.ExitCode -ne 0) { throw "Uninstall ended with code $($run.ExitCode)." }
    Assert-Closed $helper 'Uninstall'
    for ($i = 0; $i -lt 30 -and (Test-Path -LiteralPath $app); $i++) { Start-Sleep -Seconds 1 }
    Gone $app
    Gone $link
    Gone $menu
    Gone $key
    Gone $progId
    if (Test-Offered) { throw 'Uninstall left Palimpsest listed under Open with.' }
    Write-Output 'Uninstalled: no file, no Start menu entry, no Open with entry and no entry under Installed apps is left.'
} finally {
    # Only what this script started, and only if the setup under test did
    # not close it.
    foreach ($helper in $helpers) {
        if (!$helper.HasExited) { $helper.Kill(); $helper.WaitForExit(5000) | Out-Null }
        $helper.Dispose()
    }
    if (Test-Path -LiteralPath (Join-Path $app 'unins000.exe')) {
        Start-Process -FilePath (Join-Path $app 'unins000.exe') -Wait -ArgumentList $silent
    }
    Remove-Item -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output 'The installer installs, updates over a running helper and uninstalls cleanly.'
