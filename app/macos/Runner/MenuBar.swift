import Cocoa

/// The menu bar, as the app says it should be (lib/ui/menu_bar.dart). What is
/// the system's own, it does by itself: the services, hiding, the windows, the
/// search in Help.
final class MenuBar: NSObject, NSMenuItemValidation {
  private weak var window: NSWindow?
  private let chosen: (String) -> Void
  private var items: [String: NSMenuItem] = [:]
  private var off: Set<String> = []
  private var shape: [String] = []

  init(window: NSWindow, chosen: @escaping (String) -> Void) {
    self.window = window
    self.chosen = chosen
  }

  /// Sets the menus. As long as they hold the same lines only these are
  /// changed, so that a menu that is open stays open.
  func show(_ menus: [[String: Any]]) {
    let shape = Self.shape(of: menus)
    if shape == self.shape { return change(menus) }
    self.shape = shape
    items = [:]
    off = []
    let bar = NSMenu()
    for menu in menus { bar.addItem(item(for: menu)) }
    NSApp.mainMenu = bar
  }

  private static func shape(of entries: [[String: Any]]) -> [String] {
    entries.flatMap { entry -> [String] in
      let name =
        entry["id"] as? String ?? entry["system"] as? String ?? entry["title"] as? String ?? ""
      guard let inside = entry["items"] as? [[String: Any]] else { return [name] }
      return [name, "("] + shape(of: inside) + [")"]
    }
  }

  private func change(_ entries: [[String: Any]]) {
    for entry in entries {
      if let inside = entry["items"] as? [[String: Any]] { change(inside) }
      if let id = entry["id"] as? String, let item = items[id] { set(item, id, entry) }
    }
  }

  private func set(_ item: NSMenuItem, _ id: String, _ entry: [String: Any]) {
    item.title = entry["title"] as? String ?? ""
    item.state = entry["checked"] as? Bool == true ? .on : .off
    if entry["off"] as? Bool == true { off.insert(id) } else { off.remove(id) }
  }

  private func item(for entry: [String: Any]) -> NSMenuItem {
    let title = entry["title"] as? String ?? ""
    let system = entry["system"] as? String
    if let inside = entry["items"] as? [[String: Any]] {
      let menu = NSMenu(title: title)
      for one in inside { menu.addItem(item(for: one)) }
      if system == "window" { NSApp.windowsMenu = menu }
      if system == "help" { NSApp.helpMenu = menu }
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      item.submenu = menu
      return item
    }
    if let system { return Self.own(system, title) }
    let id = entry["id"] as? String ?? ""
    let item = NSMenuItem(
      title: title, action: #selector(choose(_:)),
      keyEquivalent: entry["key"] as? String ?? "")
    let held: [String: NSEvent.ModifierFlags] = [
      "command": .command, "control": .control, "option": .option, "shift": .shift,
    ]
    item.keyEquivalentModifierMask = (entry["held"] as? [String] ?? [])
      .reduce(into: []) { mask, key in mask.formUnion(held[key] ?? []) }
    item.target = self
    item.identifier = NSUserInterfaceItemIdentifier(id)
    items[id] = item
    set(item, id, entry)
    return item
  }

  /// A line that is the system's.
  private static func own(_ name: String, _ title: String) -> NSMenuItem {
    func line(
      _ action: Selector, _ key: String = "", _ held: NSEvent.ModifierFlags = .command
    ) -> NSMenuItem {
      let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
      item.keyEquivalentModifierMask = held
      return item
    }
    switch name {
    case "about": return line(#selector(NSApplication.orderFrontStandardAboutPanel(_:)))
    case "hide": return line(#selector(NSApplication.hide(_:)), "h")
    case "hideOthers":
      return line(
        #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
    case "showAll": return line(#selector(NSApplication.unhideAllApplications(_:)))
    case "quit": return line(#selector(NSApplication.terminate(_:)), "q")
    case "close": return line(#selector(NSWindow.performClose(_:)), "w")
    case "minimize": return line(#selector(NSWindow.performMiniaturize(_:)), "m")
    case "zoom": return line(#selector(NSWindow.performZoom(_:)))
    case "allToFront": return line(#selector(NSApplication.arrangeInFront(_:)))
    case "fullScreen":
      return line(#selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
    case "services":
      let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      let menu = NSMenu(title: title)
      item.submenu = menu
      NSApp.servicesMenu = menu
      return item
    default: return .separator()
    }
  }

  // -- Choosing -------------------------------------------------------------

  /// What the lines of Edit do in a field that is the system's own, as the
  /// name of a file in a save panel. The keys come from the menu there too.
  private static let edits: [String: Selector] = [
    "undo": Selector(("undo:")), "redo": Selector(("redo:")),
    "cut": #selector(NSText.cut(_:)), "copy": #selector(NSText.copy(_:)),
    "paste": #selector(NSText.paste(_:)), "delete": #selector(NSText.delete(_:)),
    "select-all": #selector(NSText.selectAll(_:)),
  ]

  /// Whether a panel or another window of the system has the keys.
  private var elsewhere: Bool {
    guard let key = NSApp.keyWindow else { return false }
    return key !== window
  }

  @objc private func choose(_ item: NSMenuItem) {
    guard let id = item.identifier?.rawValue else { return }
    if elsewhere, let edit = Self.edits[id] {
      NSApp.sendAction(edit, to: nil, from: item)
      return
    }
    if let window, window.isMiniaturized { window.deminiaturize(nil) }
    chosen(id)
  }

  func validateMenuItem(_ item: NSMenuItem) -> Bool {
    guard let id = item.identifier?.rawValue else { return true }
    guard elsewhere else { return !off.contains(id) }
    guard let edit = Self.edits[id], let target = NSApp.target(forAction: edit, to: nil, from: item)
    else { return false }
    let asked = NSMenuItem(title: "", action: edit, keyEquivalent: "")
    return (target as? NSUserInterfaceValidations)?.validateUserInterfaceItem(asked) ?? true
  }
}
