import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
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
    // Paper, not black, behind the first frame.
    self.backgroundColor = NSColor(
      srgbRed: 0xF4 / 255.0, green: 0xF2 / 255.0, blue: 0xEC / 255.0, alpha: 1)

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
