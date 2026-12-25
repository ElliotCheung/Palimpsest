# Building Palimpsest

**Windows** needs Visual Studio 2022 or newer with the C++ workload, and
PowerShell 7.

```powershell
./tool/bootstrap_flutter.ps1   # once: the pinned Flutter SDK
./tool/fetch_mupdf.ps1         # once: MuPDF 1.28.7, checked by SHA-256
./tool/build.ps1               # engine, tests, and the app
```

The app is then `app/build/windows/x64/runner/Release/palimpsest.exe`.

**Linux and macOS** need CMake, a C++20 compiler and python3. Linux also needs
what Flutter builds with (`clang ninja-build pkg-config libgtk-3-dev
liblzma-dev`); macOS needs Xcode, on Apple silicon or Intel.

```bash
export PATH="$(tool/bootstrap_flutter.sh):$PATH"   # once: the same Flutter SDK
tool/fetch_mupdf.sh                                # once: the same MuPDF, checked by SHA-256
tool/build.sh --package                            # engine, tests, helper, app, and a package in dist/
tool/smoke.sh                                      # start it and reach it through its assistant helper
```

The app is then `app/build/linux/x64/release/bundle/palimpsest` (a folder that
runs from wherever it is put; `dist/palimpsest-<version>-linux-x64.tar.gz` is
that folder packed), or `app/build/macos/Build/Products/Release/Palimpsest.app`
(`dist/Palimpsest-<version>-macos-arm64.zip`, or `-macos-x64.zip` on an Intel
Mac). An Intel Mac builds MuPDF from its source first, which takes some minutes,
once: there is no prebuilt one for it.

The build takes the Flutter it finds, so run `tool/bootstrap_flutter` again when
the pinned version moves: another version that is there is put aside as
`flutter-<version>`, and can be deleted.

## Which Flutter

`tool/flutter.pin` names it, the newest stable, and
`tool/flutter-intel-mac.pin` the older one that an Intel Mac takes
([why](design.md#two-kinds-of-mac)). To move to a newer one, follow
[paper_clay's steps](https://github.com/ElliotCheung/paper_clay#a-new-flutter):
its script writes the first file and leaves the second alone, and
`flutter pub get` in `app/` then writes `app/pubspec.lock` anew.

The code has to build with both. On an Intel Mac `flutter pub get` changes the
lock file a little; `tool/check_lock.py` says whether it is no more than it
should be, and that change is not committed. To try the older one on another
computer:

```bash
export FLUTTER_SDK_ROOT=/tmp/older FLUTTER_PIN=flutter-intel-mac
export PATH="$(tool/bootstrap_flutter.sh):$PATH"
tool/build.sh; git checkout app/pubspec.lock
```

## What differs by system

| | Windows | Linux | macOS |
|---|---|---|---|
| Package | installer (below) | `.tar.gz` of the app folder | `.zip` of `Palimpsest.app` |
| Assistant helper | `palimpsest.exe --mcp` | `palimpsest-mcp` beside the app | `Palimpsest-mcp` inside the app |
| Open and save dialogs | the system's | GTK's, or KDE's by `kdialog` | the system's, as a sheet of the window |
| Command key | Ctrl | Ctrl | ⌘ ([all keys and pointers](keys-and-pointers.md)) |
| Window | side by side on paper | side by side on paper | controls float over the pages on Liquid Glass (macOS 26 and later; frosted before) |
| Menu bar | none | none | the Mac's, at the top of the screen |
| Opened from the file manager | *Open with*, a PDF dropped on the window | the same, once `install.sh` was run | the same, and the Dock |
| Settings | `%LOCALAPPDATA%\Palimpsest` | `~/.config/palimpsest` | `~/Library/Application Support/Palimpsest` |

On macOS the app is signed ad hoc, with no Apple developer account, so the
first start needs *Open* from the right-click menu (or *Open Anyway* in
System Settings). It is made for macOS 12 and later, and its assistant helper
for macOS 14 and later, which Dart sets; macOS 15 and 26 are the ones it is
tried on. Apple silicon and Intel are two builds, and
[design.md](design.md#two-kinds-of-mac) says why, and how long the Intel one can
go on.

No system makes Palimpsest the default for PDF files by itself. On macOS the app
says that it can open them (`Info.plist`). On Linux `install.sh`, which is in the
package (`app/linux/desktop/`), puts the app into `~/.local/opt/palimpsest`, its
menu entry and icons where the desktop looks for them and a link into
`~/.local/bin`; `install.sh --remove` takes all of it out. `tool/install_test.sh`
does both in a folder of its own and looks at what is left.

## The Windows setup

With [Inno Setup 6](https://jrsoftware.org/isinfo.php) installed:

```powershell
pwsh -File tool/build.ps1 -Installer     # build, test, then dist\setup\Palimpsest-<version>-setup.exe
pwsh -File tool/installer.ps1            # only the setup, from the built app
pwsh -File tool/installer.ps1 -Install   # and update the installed copy, silently
pwsh -File tool/installer_test.ps1       # try it as "Palimpsest (test)", beside the installed one
```

`tool/installer.ps1` takes `-Version`, `-Source`, `-OutputDir` and `-Iscc`,
and prints the setup's path and SHA-256. Run silently, setup stops with a
message, and changes nothing, while a Palimpsest window is open.

The built app carries the Visual C++ runtime files it needs beside
`palimpsest.exe` (`tool/bundle_runtime.ps1`), because MuPDF comes prebuilt
against the shared runtime; a PC without Visual Studio can run it.

Every build on GitHub installs it on the build machine, starts the installed
copy, reaches it through its assistant helper, installs over it while an
unseen helper runs, and uninstalls it, and fails if anything is left behind.

## Developing

`tool/build.sh --skip-app` (or `tool/build.ps1 -SkipApp`) builds the engine and
runs the binding's tests; `(cd app && flutter test)` runs the window's tests
against it, without building the app.

`PALIMPSEST_NATIVE` names the engine library when it is somewhere else.
`PALIMPSEST_SETTINGS` names another settings file (tests use it).
`PALIMPSEST_RUNTIME_DIR` names another folder for the assistant link's sockets
on Linux and macOS.

How a release is made is in [AGENTS.md](../AGENTS.md#releasing).
