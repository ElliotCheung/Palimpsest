import Cocoa
import FlutterMacOS

/// What is round the pages and belongs to the system: the title of the window
/// and the mark for changes on its close button, files from Finder and the
/// Dock, files dropped on it, the recent ones, and the menu bar.
/// lib/desktop.dart is the other end of the channel.
final class Desktop: NSObject {
  static let shared = Desktop()

  /// Tells a copy that another one started it. The app itself passes over it.
  static let beside = "--beside"

  private weak var window: NSWindow?
  private var channel: FlutterMethodChannel?
  private var menuBar: MenuBar?

  /// Files that were asked for before the app could open any: a double click
  /// in Finder starts the app and hands it the file at once.
  private var waiting: [String] = []
  private var ready = false

  func attach(_ window: NSWindow, to controller: FlutterViewController) {
    self.window = window
    let channel = FlutterMethodChannel(
      name: "palimpsest/window", binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      self?.asked(call, result)
    }
    self.channel = channel
    menuBar = MenuBar(window: window) { id in
      channel.invokeMethod("menu", arguments: id)
    }
    window.registerForDraggedTypes([.fileURL])
  }

  private func asked(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let said = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "ready":
      ready = true
      let files = waiting
      waiting = []
      return result(files)
    case "setDark": setDark(call.arguments as? Bool ?? false)
    case "title":
      let path = said["path"] as? String
      window?.title = said["title"] as? String ?? "Palimpsest"
      window?.representedURL = path.map { URL(fileURLWithPath: $0) }
      window?.isDocumentEdited = said["changed"] as? Bool ?? false
    case "recent": setRecent(said)
    case "reveal":
      if let path = call.arguments as? String {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
      }
    case "openBeside":
      if let path = call.arguments as? String { openBeside(path) }
    case "menus": menuBar?.show(call.arguments as? [[String: Any]] ?? [])
    default: return result(FlutterMethodNotImplemented)
    }
    result(nil)
  }

  /// The system's own panels go light and dark with the app. Where that is
  /// what the system is anyway, the window goes on following it.
  private func setDark(_ dark: Bool) {
    let system = UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark"
    window?.appearance = dark == system ? nil : NSAppearance(named: dark ? .darkAqua : .aqua)
  }

  /// The Dock shows these when the app's icon is held down.
  private func setRecent(_ said: [String: Any]) {
    let recent = NSDocumentController.shared
    if let opened = said["opened"] as? String {
      recent.noteNewRecentDocumentURL(URL(fileURLWithPath: opened))
    }
    if let files = said["files"] as? [String], files.isEmpty {
      recent.clearRecentDocuments(nil)
    }
  }

  /// A window shows one file, and a copy of the app has one window: another
  /// file gets another copy, as it does on Windows and Linux.
  private func openBeside(_ path: String) {
    let how = NSWorkspace.OpenConfiguration()
    how.createsNewApplicationInstance = true
    how.arguments = [Self.beside, path]
    // A copy started with settings of its own shares them with the next one.
    let settings = "PALIMPSEST_SETTINGS"
    if let own = ProcessInfo.processInfo.environment[settings] {
      how.environment = [settings: own]
    }
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: how)
  }

  func open(_ files: [String]) {
    guard !files.isEmpty else { return }
    if ready {
      window?.makeKeyAndOrderFront(nil)
      channel?.invokeMethod("open", arguments: files)
    } else {
      waiting += files
    }
  }

  // -- Files dropped on the window -----------------------------------------

  func dragEnters(_ drag: NSDraggingInfo) -> NSDragOperation {
    // Not under a panel or a question of the system.
    guard window?.attachedSheet == nil, !files(of: drag).isEmpty else { return [] }
    channel?.invokeMethod("dropping", arguments: true)
    return .copy
  }

  func dragLeaves() {
    channel?.invokeMethod("dropping", arguments: false)
  }

  func drops(_ drag: NSDraggingInfo) -> Bool {
    let files = files(of: drag)
    guard !files.isEmpty, let content = window?.contentView else { return false }
    let at = content.convert(drag.draggingLocation, from: nil)
    channel?.invokeMethod(
      "drop",
      arguments: [
        "files": files,
        "x": Double(at.x),
        "y": Double(content.isFlipped ? at.y : content.bounds.height - at.y),
      ])
    return true
  }

  private func files(of drag: NSDraggingInfo) -> [String] {
    let found = drag.draggingPasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
    return (found as? [URL] ?? []).map(\.path)
  }
}
