import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // Content runs under a transparent title bar, like most modern Mac apps.
    // The Flutter side keeps the top 28 pt clear (macTitlebarInset).
    self.titlebarAppearsTransparent = true
    self.titleVisibility = .hidden
    self.styleMask.insert(.fullSizeContentView)
    self.isMovableByWindowBackground = false

    self.minSize = NSSize(width: 760, height: 540)
    let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    let size = NSSize(width: min(1280, screen.width * 0.85), height: min(820, screen.height * 0.85))
    let origin = NSPoint(x: screen.midX - size.width / 2, y: screen.midY - size.height / 2)
    self.setFrame(NSRect(origin: origin, size: size), display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }
}
