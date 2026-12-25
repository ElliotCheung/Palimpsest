#Requires -Version 7.0
<#
Starts the built app and asks Windows what it sees of it, which no test of the
Dart code can: the title, the place it comes back to, the full screen, a file
that is dragged onto it with the mouse, the list on its button in the taskbar,
and what it says when Windows is about to shut down with changes unsaved.

    pwsh -File tool/window_test.ps1 [-Program path\to\palimpsest.exe] [-Pictures folder]

It takes the mouse and the screen for a minute, uses settings of its own, and
ends only the windows it started. Linux and macOS: tool/window_test.sh.
#>
param([string]$Program, [string]$Pictures)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
if (!$Program) { $Program = Join-Path $root 'app\build\windows\x64\runner\Release\palimpsest.exe' }
$Program = (Resolve-Path -LiteralPath $Program).Path
if ($Pictures) { $Pictures = (New-Item -ItemType Directory -Force $Pictures).FullName }
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;
public static class Hand {
    [StructLayout(LayoutKind.Sequential)] public struct Box { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Box box);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr window, IntPtr after, int x, int y, int w, int h, uint how);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern void mouse_event(uint what, int x, int y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] static extern void keybd_event(byte key, byte scan, uint how, UIntPtr extra);
    [DllImport("user32.dll")] static extern IntPtr SendMessage(IntPtr window, uint what, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int which);

    public static string Place(IntPtr window) {
        Box b;
        return GetWindowRect(window, out b) ? $"{b.Left},{b.Top} {b.Right - b.Left}x{b.Bottom - b.Top}" : "";
    }
    // Without a change of the order the windows lie in.
    public static void Put(IntPtr window, int x, int y, int w, int h) { SetWindowPos(window, IntPtr.Zero, x, y, w, h, 4); }
    public static void Click(int x, int y) {
        SetCursorPos(x, y); Thread.Sleep(80);
        mouse_event(2, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(40);
        mouse_event(4, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(200);
    }
    public static void Press(byte key) {
        keybd_event(key, 0, 0, UIntPtr.Zero); Thread.Sleep(40);
        keybd_event(key, 0, 2, UIntPtr.Zero); Thread.Sleep(200);
    }
    // WM_QUERYENDSESSION: Windows asks each window before it shuts down.
    public static bool MayShutDown(IntPtr window) { return SendMessage(window, 0x11, IntPtr.Zero, IntPtr.Zero) != IntPtr.Zero; }
    // The drag itself holds the thread that began it, so another one moves.
    public static void DragSoon(int fromX, int fromY, int x, int y) {
        new Thread(() => {
            Thread.Sleep(700);
            SetCursorPos(fromX, fromY); Thread.Sleep(100);
            mouse_event(2, 0, 0, 0, UIntPtr.Zero); Thread.Sleep(200);
            for (int i = 1; i <= 25; i++) {
                SetCursorPos(fromX + (x - fromX) * i / 25, fromY + (y - fromY) * i / 25);
                Thread.Sleep(25);
            }
            Thread.Sleep(500);
            mouse_event(4, 0, 0, 0, UIntPtr.Zero);
        }) { IsBackground = true }.Start();
    }
}
'@

$work = Join-Path ([IO.Path]::GetTempPath()) "palimpsest-window-$PID"
New-Item -ItemType Directory -Force $work | Out-Null
foreach ($name in 'latex.pdf', 'pictures.pdf', 'red.png') {
    Copy-Item -LiteralPath (Join-Path $root "testdata\$name") $work
}
$env:PALIMPSEST_SETTINGS = Join-Path $work 'settings.json'
Remove-Item Env:PALIMPSEST_NATIVE -ErrorAction SilentlyContinue
$began = Get-Date
$app = $null

function Shot($name) {
    if (!$Pictures) { return }
    $all = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bitmap = [System.Drawing.Bitmap]::new($all.Width, $all.Height)
    $on = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $on.CopyFromScreen(0, 0, 0, 0, $bitmap.Size)
        $bitmap.Save((Join-Path $Pictures "$name.png"))
    } catch { Write-Output "No picture ${name}: $_" } finally { $on.Dispose(); $bitmap.Dispose() }
}
function Title { $app.Refresh(); $app.MainWindowTitle }
function Place { [Hand]::Place($app.MainWindowHandle) }
function Need($seconds, $what, [scriptblock]$so) {
    $until = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $until) {
        if (& $so) { return }
        Start-Sleep -Milliseconds 200
    }
    Shot 'failed'
    throw "Not so: $what. The title is '$(Title)', the place $(Place)."
}
function Start-App {
    $script:app = Start-Process -FilePath $Program -ArgumentList "`"$(Join-Path $work 'latex.pdf')`"" -PassThru
    Need 40 'the title names the file' { (Title) -ceq 'latex.pdf - Palimpsest' }
}
function Close-App {
    [void]$app.CloseMainWindow()
    if (!$app.WaitForExit(10000)) { Shot 'failed'; throw 'The app does not end with its window.' }
}
# Takes a file from a small window in the corner, as from the Explorer.
function Drop-File($name, $x, $y) {
    $data = [System.Windows.Forms.DataObject]::new()
    $list = [System.Collections.Specialized.StringCollection]::new()
    [void]$list.Add((Join-Path $work $name))
    $data.SetFileDropList($list)
    $form = [System.Windows.Forms.Form]@{
        FormBorderStyle = 'None'; StartPosition = 'Manual'; TopMost = $true; ShowInTaskbar = $false
        Location = [System.Drawing.Point]::new(0, 0); Size = [System.Drawing.Size]::new(60, 60)
        BackColor = [System.Drawing.Color]::Teal
    }
    $script:taken = 'None'
    $form.add_MouseDown({ $script:taken = $form.DoDragDrop($data, 'Copy'); $form.Close() })
    $late = [System.Windows.Forms.Timer]@{ Interval = 15000 }
    $late.add_Tick({ $form.Close() })
    $form.add_Shown({ $late.Start(); [Hand]::DragSoon(30, 30, $x, $y) })
    [void]$form.ShowDialog()
    $late.Dispose(); $form.Dispose()
    if ("$taken" -ne 'Copy') { Shot 'failed'; throw "The window did not take $name ($taken)." }
}

try {
    Start-App
    $window = $app.MainWindowHandle
    $screen = "$([Hand]::GetSystemMetrics(0))x$([Hand]::GetSystemMetrics(1))"
    Write-Output "It first stands at $(Place) on a screen of $screen."

    # It comes back where it was.
    [Hand]::Put($window, 60, 20, 840, 600)
    Start-Sleep -Milliseconds 500
    [Hand]::Put($window, 120, 70, 840, 600)
    Start-Sleep -Milliseconds 500
    $kept = Place
    Close-App
    Start-App
    $window = $app.MainWindowHandle
    Need 5 "it stands where it stood, $kept" { (Place) -eq $kept }
    Write-Output "It came back to $kept."
    Shot 'window'

    # F11, and Escape again.
    [Hand]::Click(540, 640)
    [Hand]::Press(0x7A)
    Need 10 'F11 fills the screen' { (Place) -eq "0,0 $screen" }
    Shot 'full-screen'
    [Hand]::Press(0x1B)
    Need 10 'Escape leaves the full screen' { (Place) -eq $kept }

    # The list on its button in the taskbar holds the file.
    $lists = Join-Path $env:APPDATA 'Microsoft\Windows\Recent\CustomDestinations'
    Need 10 'the taskbar has the file in its list' {
        foreach ($list in Get-ChildItem $lists -File -ErrorAction SilentlyContinue | Where-Object LastWriteTime -ge $began) {
            $said = [Text.Encoding]::Unicode.GetString([IO.File]::ReadAllBytes($list.FullName))
            $odd = [Text.Encoding]::Unicode.GetString([IO.File]::ReadAllBytes($list.FullName), 1, $list.Length - 1)
            if ($said.Contains('latex.pdf') -or $odd.Contains('latex.pdf')) { return $true }
        }
        $false
    }

    # Files let go over it.
    if (![Hand]::MayShutDown($window)) { throw 'It keeps Windows from shutting down with nothing to save.' }
    Drop-File 'pictures.pdf' 540 400
    Need 10 'a PDF dropped on it is open' { (Title) -ceq 'pictures.pdf - Palimpsest' }
    Drop-File 'red.png' 540 400
    Need 10 'a picture dropped on a page is a change' { (Title) -ceq '*pictures.pdf - Palimpsest' }
    Shot 'dropped'
    if ([Hand]::MayShutDown($window)) { throw 'It lets Windows shut down with changes unsaved.' }
    Write-Output 'Title, place, full screen, taskbar list, dropped files and shutting down are right.'
} finally {
    if ($app -and !$app.HasExited) {
        Stop-Process -Id $app.Id
        $app.WaitForExit()
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
