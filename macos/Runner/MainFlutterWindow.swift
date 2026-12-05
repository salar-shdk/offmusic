import Cocoa
import FlutterMacOS
import window_manager

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    // Let the mini widget's translucent styles show the desktop behind them
    // instead of Flutter's default black backing.
    flutterViewController.backgroundColor = .clear
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    super.awakeFromNib()
  }

  // window_manager's setAsFrameless marks the window opaque, which paints the
  // transparent mini widget corners and background black. Keep it non-opaque.
  override var isOpaque: Bool {
    get { false }
    set {}
  }

  // window_manager shows the window once Flutter is ready
  // (waitUntilReadyToShow in main.dart), so keep it hidden at launch.
  override public func order(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
    super.order(place, relativeTo: otherWin)
    hiddenWindowAtLaunch()
  }
}
