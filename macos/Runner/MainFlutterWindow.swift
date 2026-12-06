import AVFoundation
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

    // Rewrites fragmented (DASH) m4a files as regular m4a; see
    // DartPlayerBackend._fixFragmentedMp4.
    FlutterMethodChannel(
      name: "offmusic/avfoundation",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    ).setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any]
      guard call.method == "remuxToM4a",
            let src = args?["src"] as? String,
            let dst = args?["dst"] as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      MainFlutterWindow.remuxToM4a(src: src, dst: dst) { ok in
        DispatchQueue.main.async { result(ok) }
      }
    }

    super.awakeFromNib()
  }

  /// Passthrough export (no re-encoding) of `src` into `dst` (.m4a), then
  /// delete `src`. `dst` only appears once the export is complete.
  static func remuxToM4a(src: String, dst: String, completion: @escaping (Bool) -> Void) {
    let srcURL = URL(fileURLWithPath: src)
    let dstURL = URL(fileURLWithPath: dst)
    let tmp = URL(fileURLWithPath: dst + ".part.m4a")
    try? FileManager.default.removeItem(at: tmp)
    guard let export = AVAssetExportSession(
      asset: AVURLAsset(url: srcURL), presetName: AVAssetExportPresetPassthrough
    ) else {
      completion(false)
      return
    }
    export.outputURL = tmp
    export.outputFileType = .m4a
    export.exportAsynchronously {
      guard export.status == .completed else {
        try? FileManager.default.removeItem(at: tmp)
        completion(false)
        return
      }
      do {
        try? FileManager.default.removeItem(at: dstURL)
        try FileManager.default.moveItem(at: tmp, to: dstURL)
        if srcURL != dstURL { try? FileManager.default.removeItem(at: srcURL) }
        completion(true)
      } catch {
        try? FileManager.default.removeItem(at: tmp)
        completion(false)
      }
    }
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
