import AVFoundation
import Flutter
import MediaPlayer
import UIKit

/// iOS native audio player.
///
/// Implements the same MethodChannel + EventChannel contract as the Android
/// OffmusicPlayer so AudioPlayerService can talk to it identically.
///
/// Differences from Android:
/// - `play` requires either `filePath` (cached) or `streamUrl` (already-resolved).
///   The Flutter side is responsible for resolving YouTube video IDs to stream
///   URLs before calling `play` (see AudioPlayerService._loadAndPlay on iOS).
/// - `downloadAudio` requires `streamUrl` in the arguments.
class OffmusicPlugin: NSObject {

    // ── Channels ──────────────────────────────────────────────────────────
    private var eventSink: FlutterEventSink?

    // ── Player ────────────────────────────────────────────────────────────
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?

    // ── Current song metadata ──────────────────────────────────────────────
    private var currentVideoId    = ""
    private var currentTitle      = ""
    private var currentArtist     = ""
    private var currentThumbUrl   = ""
    private var isLoading         = false

    // ── Setup ──────────────────────────────────────────────────────────────

    func setup(messenger: NSObject & FlutterBinaryMessenger) {
        FlutterMethodChannel(
            name: "com.offmusic.offmusic/player",
            binaryMessenger: messenger
        ).setMethodCallHandler(handleMethodCall)

        FlutterEventChannel(
            name: "com.offmusic.offmusic/player_events",
            binaryMessenger: messenger
        ).setStreamHandler(self)

        // Rewrites fragmented (DASH) m4a downloads as regular m4a, which
        // AVPlayer can seek in; see DartPlayerBackend.prepareForAvPlayer.
        FlutterMethodChannel(
            name: "offmusic/avfoundation",
            binaryMessenger: messenger
        ).setMethodCallHandler { call, result in
            let args = call.arguments as? [String: Any]
            guard call.method == "remuxToM4a",
                  let src = args?["src"] as? String,
                  let dst = args?["dst"] as? String else {
                result(FlutterMethodNotImplemented)
                return
            }
            OffmusicPlugin.remuxToM4a(src: src, dst: dst) { ok in
                DispatchQueue.main.async { result(ok) }
            }
        }

        configureAudioSession()
        configureRemoteControls()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
    }

    // ── Audio session ──────────────────────────────────────────────────────

    private func configureAudioSession() {
        do {
            // No Bluetooth options: they only apply to .playAndRecord, and iOS
            // rejects them with .playback (-50). Playback routes to Bluetooth
            // (A2DP) speakers and headphones without them.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            print("[OffmusicPlugin] AVAudioSession error: \(error)")
        }
    }

    // ── Lock-screen / CarPlay remote controls ─────────────────────────────

    private func configureRemoteControls() {
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let cc = MPRemoteCommandCenter.shared()

        cc.playCommand.addTarget { [weak self] _ in
            self?.player?.play()
            self?.emitState()
            return .success
        }
        cc.pauseCommand.addTarget { [weak self] _ in
            self?.player?.pause()
            self?.emitState()
            return .success
        }
        cc.nextTrackCommand.addTarget { [weak self] _ in
            self?.eventSink?(["command": "skipNext"])
            return .success
        }
        cc.previousTrackCommand.addTarget { [weak self] _ in
            self?.eventSink?(["command": "skipPrev"])
            return .success
        }
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                self?.player?.seek(
                    to: CMTime(seconds: e.positionTime, preferredTimescale: 1_000)
                )
            }
            return .success
        }
    }

    // ── MethodChannel handler ──────────────────────────────────────────────

    private func handleMethodCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {

        case "play":
            guard let args = call.arguments as? [String: Any],
                  let videoId = args["videoId"] as? String, !videoId.isEmpty else {
                result(FlutterError(code: "INVALID", message: "videoId required", details: nil))
                return
            }
            let filePath  = (args["filePath"]  as? String).flatMap { $0.isEmpty ? nil : $0 }
            let streamUrl = (args["streamUrl"] as? String).flatMap { $0.isEmpty ? nil : $0 }

            guard filePath != nil || streamUrl != nil else {
                result(FlutterError(
                    code: "INVALID",
                    message: "iOS requires filePath or streamUrl — videoId alone is not enough",
                    details: nil
                ))
                return
            }

            playSong(
                videoId:      videoId,
                filePath:     filePath,
                streamUrl:    streamUrl,
                title:        args["title"]        as? String ?? "",
                artist:       args["artist"]       as? String ?? "",
                thumbnailUrl: args["thumbnailUrl"] as? String ?? ""
            )
            result(nil)

        case "pause":
            player?.pause()
            emitState()
            result(nil)

        case "resume":
            player?.play()
            emitState()
            result(nil)

        case "seek":
            if let args = call.arguments as? [String: Any],
               let ms = args["positionMs"] as? Int {
                player?.seek(to: CMTime(value: CMTimeValue(ms), timescale: 1_000))
            }
            result(nil)

        case "downloadAudio":
            guard let args = call.arguments as? [String: Any],
                  let streamUrl = args["streamUrl"] as? String, !streamUrl.isEmpty,
                  let destPath  = args["destPath"]  as? String, !destPath.isEmpty else {
                result(FlutterError(code: "INVALID", message: "streamUrl and destPath required", details: nil))
                return
            }
            downloadAudio(streamUrl: streamUrl, destPath: destPath) { success in
                DispatchQueue.main.async {
                    if success {
                        result(nil)
                    } else {
                        result(FlutterError(code: "DOWNLOAD_FAILED", message: "Download failed", details: nil))
                    }
                }
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // ── Playback ───────────────────────────────────────────────────────────

    private func playSong(
        videoId: String,
        filePath: String?,
        streamUrl: String?,
        title: String,
        artist: String,
        thumbnailUrl: String
    ) {
        currentVideoId  = videoId
        currentTitle    = title
        currentArtist   = artist
        currentThumbUrl = thumbnailUrl
        isLoading       = true

        tearDownPlayer()

        let url: URL
        if let fp = filePath {
            url = URL(fileURLWithPath: fp)
        } else {
            url = URL(string: streamUrl!)!
        }

        let item   = AVPlayerItem(url: url)
        playerItem = item

        if player == nil {
            player = AVPlayer(playerItem: item)
        } else {
            player?.replaceCurrentItem(with: item)
        }

        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            DispatchQueue.main.async {
                switch item.status {
                case .readyToPlay:
                    self?.isLoading = false
                    self?.player?.play()
                    self?.emitState()
                    self?.updateNowPlayingInfo()
                    self?.startTimeObserver()
                case .failed:
                    self?.isLoading = false
                    let msg = item.error?.localizedDescription ?? "Playback failed"
                    self?.emitState()
                    self?.eventSink?(FlutterError(code: "PLAYER_ERROR", message: msg, details: nil))
                default:
                    break
                }
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(playerItemDidEnd(_:)),
            name: .AVPlayerItemDidPlayToEndTime,
            object: item
        )

        emitState()
        updateNowPlayingInfo()
    }

    private func tearDownPlayer() {
        stopTimeObserver()
        statusObservation = nil
        if let old = playerItem {
            NotificationCenter.default.removeObserver(
                self, name: .AVPlayerItemDidPlayToEndTime, object: old
            )
        }
        playerItem = nil
    }

    @objc private func playerItemDidEnd(_ notification: Notification) {
        stopTimeObserver()
        eventSink?(["command": "songEnded"])
    }

    // ── Periodic time observer ─────────────────────────────────────────────

    private func startTimeObserver() {
        stopTimeObserver()
        let interval = CMTime(value: 500, timescale: 1_000)
        timeObserver = player?.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] _ in
            self?.emitState()
            self?.updateNowPlayingPosition()
        }
    }

    private func stopTimeObserver() {
        if let obs = timeObserver {
            player?.removeTimeObserver(obs)
            timeObserver = nil
        }
    }

    // ── Audio-session notifications ────────────────────────────────────────

    @objc private func handleInterruption(_ n: Notification) {
        guard let info = n.userInfo,
              let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }

        switch type {
        case .began:
            player?.pause()
            emitState()
        case .ended:
            let opts = (info[AVAudioSessionInterruptionOptionKey] as? UInt).map {
                AVAudioSession.InterruptionOptions(rawValue: $0)
            } ?? []
            if opts.contains(.shouldResume) {
                player?.play()
                emitState()
            }
        @unknown default: break
        }
    }

    @objc private func handleRouteChange(_ n: Notification) {
        guard let info = n.userInfo,
              let rawReason = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }

        if reason == .oldDeviceUnavailable {
            // Headphones unplugged — pause like Android's AUDIO_BECOMING_NOISY
            player?.pause()
            emitState()
        }
    }

    // ── State emission ─────────────────────────────────────────────────────

    private func emitState() {
        guard let sink = eventSink else { return }

        let isPlaying   = (player?.rate ?? 0) > 0
        let posSeconds  = player?.currentTime().seconds ?? 0
        let durSeconds  = player?.currentItem?.duration.seconds ?? 0

        let posMs  = posSeconds.isNaN || posSeconds.isInfinite ? 0 : Int(posSeconds * 1_000)
        let durMs  = durSeconds.isNaN || durSeconds.isInfinite ? 0 : Int(durSeconds * 1_000)

        sink([
            "isPlaying":    isPlaying,
            "isLoading":    isLoading,
            "position":     max(0, posMs),
            "duration":     max(0, durMs),
            "videoId":      currentVideoId,
            "title":        currentTitle,
            "artist":       currentArtist,
            "thumbnailUrl": currentThumbUrl,
        ] as [String: Any])
    }

    // ── Now Playing info ───────────────────────────────────────────────────

    private func updateNowPlayingInfo() {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle:  currentTitle,
            MPMediaItemPropertyArtist: currentArtist,
            MPNowPlayingInfoPropertyPlaybackRate: player?.rate ?? 0,
        ]
        let dur = player?.currentItem?.duration.seconds ?? 0
        if !dur.isNaN && !dur.isInfinite {
            info[MPMediaItemPropertyPlaybackDuration] = dur
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func updateNowPlayingPosition() {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        let pos = player?.currentTime().seconds ?? 0
        if !pos.isNaN { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = pos }
        info[MPNowPlayingInfoPropertyPlaybackRate] = player?.rate ?? 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // ── Remux ──────────────────────────────────────────────────────────────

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

    // ── Download ───────────────────────────────────────────────────────────

    private func downloadAudio(streamUrl: String, destPath: String, completion: @escaping (Bool) -> Void) {
        guard let url = URL(string: streamUrl) else { completion(false); return }
        URLSession.shared.downloadTask(with: url) { tempUrl, _, error in
            guard let tempUrl = tempUrl, error == nil else { completion(false); return }
            do {
                let dest = URL(fileURLWithPath: destPath)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tempUrl, to: dest)
                completion(true)
            } catch {
                completion(false)
            }
        }.resume()
    }
}

// ── FlutterStreamHandler ───────────────────────────────────────────────────

extension OffmusicPlugin: FlutterStreamHandler {
    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        self.eventSink = events
        return nil
    }
    func onCancel(withArguments arguments: Any?) -> FlutterError? {
        self.eventSink = nil
        return nil
    }
}
