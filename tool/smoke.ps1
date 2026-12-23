#Requires -Version 7.0
<#
Starts Palimpsest with a sample PDF, then asks its assistant helper
(`palimpsest.exe --mcp`, as an assistant's host starts it) which Palimpsest
windows are open, and expects that file among them: the window came up, the
engine loaded, and the named pipe between helper and window works.

    pwsh -File tool/smoke.ps1 [-Program path\to\palimpsest.exe]

-Program  the app to try (default: the built one,
          app\build\windows\x64\runner\Release\palimpsest.exe)

It uses a settings file of its own, and ends only the window and the helpers
it started. Linux and macOS: tool/smoke.sh.
#>
param([string]$Program)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if (!$Program) { $Program = Join-Path $root 'app\build\windows\x64\runner\Release\palimpsest.exe' }
$Program = (Resolve-Path -LiteralPath $Program).Path
$sample = (Resolve-Path -LiteralPath (Join-Path $root 'testdata\latex.pdf')).Path
$work = Join-Path ([IO.Path]::GetTempPath()) "palimpsest-smoke-$PID"
New-Item -ItemType Directory -Force $work | Out-Null
$env:PALIMPSEST_SETTINGS = Join-Path $work 'settings.json'
Remove-Item Env:PALIMPSEST_NATIVE -ErrorAction SilentlyContinue

$lines = @(
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}}',
    '{"jsonrpc":"2.0","method":"notifications/initialized"}',
    '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"palimpsest_windows","arguments":{}}}'
)
$utf8 = [Text.UTF8Encoding]::new($false)

# One helper, asked once: true when its answer lists the sample file.
function Test-Window {
    $start = [Diagnostics.ProcessStartInfo]::new($Program, '--mcp')
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardInputEncoding = $utf8
    $start.StandardOutputEncoding = $utf8
    $start.CreateNoWindow = $true
    $helper = [Diagnostics.Process]::Start($start)
    try {
        foreach ($line in $lines) { $helper.StandardInput.WriteLine($line) }
        $helper.StandardInput.Flush()
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        while ($true) {
            $left = $deadline - [DateTime]::UtcNow
            if ($left -le [TimeSpan]::Zero) { return $false }
            $read = $helper.StandardOutput.ReadLineAsync()
            if (!$read.Wait($left)) { return $false }
            $answer = $read.Result
            if ($null -eq $answer) { return $false }
            if ($answer.Contains('\"document\":\"latex.pdf\"')) { return $true }
        }
    } finally {
        try { $helper.StandardInput.Close() } catch { }
        if (!$helper.WaitForExit(5000)) { $helper.Kill() }
    }
}

$window = Start-Process -FilePath $Program -ArgumentList "`"$sample`"" -PassThru
try {
    for ($try = 0; $try -lt 20; $try++) {
        if ($window.HasExited) { throw "The app closed by itself with code $($window.ExitCode)." }
        if (Test-Window) {
            Write-Output 'The app started, opened latex.pdf, and its assistant helper found the window.'
            return
        }
        Start-Sleep -Seconds 2
    }
    throw 'The assistant helper never saw a window with latex.pdf.'
} finally {
    if (!$window.HasExited) {
        Stop-Process -Id $window.Id
        $window.WaitForExit()
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
