// The hand of tool/window_test.sh on a Mac: takes a file from a small window of
// its own, as a person takes one from the Finder, and lets it go elsewhere.
//
//   drag_file <file> <x> <y>    points from the top left corner of the screen
import Cocoa

let words = CommandLine.arguments
guard words.count == 4, let x = Double(words[2]), let y = Double(words[3]) else { exit(2) }
let file = URL(fileURLWithPath: words[1])

/// Whether the file is in the hand: a slow Mac can miss the first press.
var held = false

final class Handle: NSView, NSDraggingSource {
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func mouseDown(with event: NSEvent) {
    let item = NSDraggingItem(pasteboardWriter: file as NSURL)
    item.setDraggingFrame(bounds, contents: NSWorkspace.shared.icon(forFile: file.path))
    beginDraggingSession(with: [item], event: event, source: self)
    held = true
  }
  func draggingSession(
    _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
  ) -> NSDragOperation { .copy }
  func draggingSession(
    _ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation
  ) {
    print(operation.contains(.copy) ? "taken" : "refused")
    exit(operation.contains(.copy) ? 0 : 1)
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(
  contentRect: NSRect(x: 8, y: 8, width: 64, height: 64), styleMask: .borderless,
  backing: .buffered, defer: false)
window.level = .floating
window.backgroundColor = .systemTeal
window.contentView = Handle(frame: NSRect(x: 0, y: 0, width: 64, height: 64))
window.orderFrontRegardless()

DispatchQueue.global().async {
  let high = Double(CGDisplayBounds(CGMainDisplayID()).height)
  let from = CGPoint(x: 40, y: high - 40)
  func mouse(_ kind: CGEventType, _ at: CGPoint) {
    CGEvent(mouseEventSource: nil, mouseType: kind, mouseCursorPosition: at, mouseButton: .left)?
      .post(tap: .cghidEventTap)
    usleep(30_000)
  }
  for _ in 1...10 {
    sleep(1)
    mouse(.mouseMoved, from)
    mouse(.leftMouseDown, from)
    usleep(400_000)
    if DispatchQueue.main.sync(execute: { held }) { break }
    mouse(.leftMouseUp, from)
  }
  for step in 1...30 {
    let way = Double(step) / 30
    mouse(
      .leftMouseDragged,
      CGPoint(x: from.x + (x - from.x) * way, y: from.y + (y - from.y) * way))
  }
  // Rests there a moment, as a hand does, so that the window can answer.
  for _ in 1...10 { mouse(.leftMouseDragged, CGPoint(x: x, y: y)) }
  mouse(.leftMouseUp, CGPoint(x: x, y: y))
  sleep(8)
  print("nothing happened")
  exit(3)
}
app.run()
