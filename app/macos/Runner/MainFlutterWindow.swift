import Cocoa
import FlutterMacOS
import paper_clay

class MainFlutterWindow: NSWindow, NSDraggingDestination {
  override func awakeFromNib() {
    // A file named on the command line reaches the app as it does on
    // Windows and Linux: as an argument to main().
    let project = FlutterDartProject()
    project.dartEntrypointArguments = Array(CommandLine.arguments.dropFirst())
    let flutterViewController = FlutterViewController(project: project)
    self.contentViewController = flutterViewController
    self.title = "Palimpsest"
    self.minSize = NSSize(width: 720, height: 480)
    self.setContentSize(NSSize(width: 1440, height: 900))
    self.center()
    // The pages run up under the title bar, and the controls float over them.
    PaperClayWindow.adopt(self)
    // Paper, not black, behind the first frame.
    self.backgroundColor = NSColor(
      srgbRed: 0xF4 / 255.0, green: 0xF2 / 255.0, blue: 0xEC / 255.0, alpha: 1)

    RegisterGeneratedPlugins(registry: flutterViewController)
    showFramePointers(flutterViewController)
    Desktop.shared.attach(self, to: flutterViewController)
    takePlace()

    super.awakeFromNib()
  }

  /// Where it stood the last time. A second copy of the app opens a step
  /// beside the first, and not over it.
  private func takePlace() {
    let name = "palimpsest"
    // The system would put a second one back over the first, after this.
    isRestorable = false
    setFrameUsingName(name)
    setFrameAutosaveName(name)
    // Last, because giving the name can set the place once more. This copy may
    // be among those that run, or not yet.
    let others = NSRunningApplication.runningApplications(
      withBundleIdentifier: Bundle.main.bundleIdentifier ?? ""
    ).filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
    if !others.isEmpty || CommandLine.arguments.contains(Desktop.beside) {
      setFrameTopLeftPoint(NSPoint(x: frame.minX + 28, y: frame.maxY - 28))
    }
  }

  func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    Desktop.shared.dragEnters(sender)
  }

  func draggingExited(_ sender: NSDraggingInfo?) {
    Desktop.shared.dragLeaves()
  }

  func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    Desktop.shared.drops(sender)
  }

  /// The pointers for the edges and the corners of a frame, which Flutter has
  /// none for on a Mac (lib/ui/pointers.dart asks). False where the system has
  /// none either, before macOS 15: Flutter's nearest one stays then.
  private func showFramePointers(_ controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "palimpsest/pointer", binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { call, result in
      guard call.method == "frame", let edge = call.arguments as? String else {
        return result(FlutterMethodNotImplemented)
      }
      guard #available(macOS 15.0, *) else { return result(false) }
      let positions: [String: NSCursor.FrameResizePosition] = [
        "left": .left, "right": .right, "bottom": .bottom,
        "topLeft": .topLeft, "topRight": .topRight,
        "bottomLeft": .bottomLeft, "bottomRight": .bottomRight,
      ]
      guard let position = positions[edge] else { return result(false) }
      NSCursor.frameResize(position: position, directions: .all).set()
      result(true)
    }
  }
}
