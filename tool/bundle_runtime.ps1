#Requires -Version 7.0
<#
Puts the Visual C++ runtime DLLs that the built app needs beside
palimpsest.exe, so that it starts on a PC without Visual Studio.

MuPDF comes prebuilt against the shared C runtime, and the engine has to
share it (MuPDF's errors and memory cross between the two), so unlike Folio
and Imprint this app cannot be built with the runtime inside it. The files
are Microsoft's own redistributable ones, copied from the Visual Studio that
built the app.

    pwsh -File tool/bundle_runtime.ps1

-Folder  the folder with palimpsest.exe in it (default: what tool/build.ps1
         leaves, app\build\windows\x64\runner\Release)

Fails if a DLL the app needs is neither in the folder, nor part of Windows,
nor one of the runtime files it can copy.
#>
param([string]$Folder)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if (!$Folder) { $Folder = Join-Path $root 'app\build\windows\x64\runner\Release' }
$Folder = (Resolve-Path -LiteralPath $Folder).Path

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio/Installer/vswhere.exe'
if (!(Test-Path -LiteralPath $vswhere)) { throw 'Install Visual Studio C++ Build Tools first.' }
$vs = @(& $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -format json | ConvertFrom-Json)[0]
if (!$vs) { throw 'Visual Studio C++ workload not found.' }
$dumpbin = Get-ChildItem -Path (Join-Path $vs.installationPath 'VC\Tools\MSVC\*\bin\Hostx64\x64\dumpbin.exe') |
    Sort-Object FullName | Select-Object -Last 1
if (!$dumpbin) { throw 'dumpbin.exe was not found in Visual Studio.' }
$redist = Get-ChildItem -Path (Join-Path $vs.installationPath 'VC\Redist\MSVC\*\x64\Microsoft.VC*.CRT') -Directory |
    Sort-Object FullName | Select-Object -Last 1
if (!$redist) { throw 'The Visual C++ redistributable files were not found in Visual Studio.' }

$copied = [Collections.Generic.List[string]]::new()
$seen = @{}
$queue = [Collections.Generic.Queue[string]]::new()
Get-ChildItem -LiteralPath $Folder -Recurse -File |
    Where-Object { $_.Extension -in '.exe', '.dll' } |
    ForEach-Object { $queue.Enqueue($_.FullName) }
while ($queue.Count) {
    $binary = $queue.Dequeue()
    if ($seen[$binary]) { continue }
    $seen[$binary] = $true
    $imports = & $dumpbin.FullName /NOLOGO /DEPENDENTS $binary
    if ($LASTEXITCODE -ne 0) { throw "Cannot read what $(Split-Path $binary -Leaf) needs." }
    foreach ($line in $imports) {
        if ($line -notmatch '^\s+([\w.-]+\.dll)\s*$') { continue }
        $needed = $Matches[1]
        if ($needed -match '^(api-ms-|ext-ms-)') { continue }
        $beside = Join-Path $Folder $needed
        if (Test-Path -LiteralPath $beside) { continue }
        $runtime = Join-Path $redist.FullName $needed
        if ($needed -match '^(msvcp|vcruntime|concrt|vccorlib)\d' -and (Test-Path -LiteralPath $runtime)) {
            Copy-Item -LiteralPath $runtime -Destination $beside
            $copied.Add($needed)
            # A runtime file can need another one.
            $queue.Enqueue($beside)
            continue
        }
        if (Test-Path -LiteralPath (Join-Path $env:WINDIR "System32\$needed")) { continue }
        throw "$(Split-Path $binary -Leaf) needs $needed, which is not in $Folder and is not part of Windows."
    }
}
if ($copied.Count) {
    Write-Output "Visual C++ runtime beside the app: $(($copied | Sort-Object) -join ', ') (from $($redist.FullName))"
} else {
    Write-Output 'The app needs no Visual C++ runtime file that is not already beside it.'
}
