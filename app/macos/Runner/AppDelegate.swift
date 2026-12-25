import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  /// A file from Finder: a double click, Open With, or let go on the Dock.
  override func application(_ application: NSApplication, open urls: [URL]) {
    Desktop.shared.open(urls.filter(\.isFileURL).map(\.path))
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
