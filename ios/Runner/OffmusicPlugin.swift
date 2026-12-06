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
/// - `play` requires a local `filePath` (or an already-resolved `streamUrl`);
///   the Flutter side downloads first, like Android's play().
/// - `downloadAudio` takes `videoId` + `destPath`, exactly like Android
///   (StreamResolver + parallel range download) and returns the actual path.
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
            // Same contract as Android: resolve the stream natively, download
            // it, and return the actual file path (extension matches container).
            guard let args = call.arguments as? [String: Any],
                  let videoId  = args["videoId"]  as? String, !videoId.isEmpty,
                  let destPath = args["destPath"] as? String, !destPath.isEmpty else {
                result(FlutterError(code: "INVALID", message: "videoId and destPath required", details: nil))
                return
            }
            Task.detached {
                do {
                    let actual = try await AudioDownloader.downloadAudio(videoId: videoId, destPath: destPath)
                    await MainActor.run { result(actual) }
                } catch {
                    await MainActor.run {
                        result(FlutterError(code: "DOWNLOAD_FAILED", message: "\(error.localizedDescription)", details: nil))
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

// ── Stream resolver + downloader (port of Android StreamResolver.kt and
//    OffmusicPlayer.downloadAudio) ─────────────────────────────────────────

struct StreamResult {
    let url: String
    let mimeType: String
    /// ".m4a" for mp4, ".webm" for webm.
    var fileExtension: String { mimeType.contains("mp4") ? ".m4a" : ".webm" }
}

struct DownloadError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// Resolves a YouTube video ID -> audio stream URL via InnerTube.
/// Clients tried in order: VISIONOS (101), iOS (5), ANDROID_VR (28).
actor StreamResolver {
    static let shared = StreamResolver()

    private static let apiKey = "AIzaSyA8eiZmM1FaDVjRy-df2KTyQ_vz_yYM39w"
    private static let playerURL =
        "https://www.youtube.com/youtubei/v1/player?key=\(apiKey)&prettyPrint=false"
    private static let vrVersion = "1.65.10"
    private static let vrUA =
        "com.google.android.apps.youtube.vr.oculus/\(vrVersion) (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
    private static let desktopUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"

    private var visitorData: String?

    func clearSession() { visitorData = nil }

    private func session(timeout: TimeInterval) -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = timeout
        return URLSession(configuration: c)
    }

    private func fetchVisitorData() async -> String? {
        if let v = visitorData { return v }
        var req = URLRequest(url: URL(string: "https://www.youtube.com/")!)
        req.setValue(Self.desktopUA, forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        guard let (data, _) = try? await session(timeout: 10).data(for: req),
              let html = String(data: data, encoding: .utf8),
              let re = try? NSRegularExpression(pattern: "\"VISITOR_DATA\"\\s*:\\s*\"([^\"]+)\""),
              let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let r = Range(m.range(at: 1), in: html) else { return nil }
        let v = String(html[r])
        visitorData = v
        return v
    }

    func resolve(_ videoId: String) async throws -> StreamResult {
        if visitorData == nil { visitorData = await fetchVisitorData() }
        let vd = visitorData

        let visionUA = "com.google.ios.youtube/19.29.1 Apple VisionPro; U; CPU OS 1_0_1_1_1 like Mac OS X;"
        if let r = await tryWith(videoId, name: "VISIONOS", ua: visionUA, visitorId: vd, client: [
            "clientName": "VISIONOS", "clientVersion": "1.02", "deviceMake": "Apple",
            "deviceModel": "RealityDevice14,1", "osName": "visionOS", "osVersion": "1.0.1.1.1",
            "platform": "MOBILE", "userAgent": visionUA, "hl": "en", "gl": "US"]) { return r }

        let iosVer = "20.11.6"
        let iosUA = "com.google.ios.youtube/\(iosVer) (iPhone10,4; U; CPU iOS 16_7_7 like Mac OS X)"
        if let r = await tryWith(videoId, name: "iOS", ua: iosUA, visitorId: vd, client: [
            "clientName": "iOS", "clientVersion": iosVer, "deviceMake": "Apple",
            "deviceModel": "iPhone10,4", "osName": "iPhone", "osVersion": "16.7.7.20H330",
            "userAgent": iosUA, "hl": "en", "gl": "US"]) { return r }

        if let r = await tryWith(videoId, name: "ANDROID_VR", ua: Self.vrUA, visitorId: visitorData, client: [
            "clientName": "ANDROID_VR", "clientVersion": Self.vrVersion, "deviceMake": "Oculus",
            "deviceModel": "Quest 3", "androidSdkVersion": 32, "osName": "Android",
            "osVersion": "12L", "userAgent": Self.vrUA, "hl": "en", "gl": "US"]) { return r }

        throw DownloadError("All clients failed for \(videoId)")
    }

    private func tryWith(_ videoId: String, name: String, ua: String,
                         visitorId: String?, client: [String: Any]) async -> StreamResult? {
        let body: [String: Any] = [
            "videoId": videoId,
            "context": ["client": client],
            "playbackContext": ["contentPlaybackContext": ["html5Preference": "HTML5_PREF_WANTS"]],
            "contentCheckOk": true,
            "racyCheckOk": true,
        ]
        var req = URLRequest(url: URL(string: Self.playerURL)!)
        req.httpMethod = "POST"
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        if let v = visitorId { req.setValue(v, forHTTPHeaderField: "X-Goog-Visitor-Id") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)

        guard let (data, resp) = try? await session(timeout: 12).data(for: req),
              let code = (resp as? HTTPURLResponse)?.statusCode, (200...299).contains(code),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            print("[StreamResolver] \(name) network error for \(videoId)")
            return nil
        }

        let playability = json["playabilityStatus"] as? [String: Any]
        let status = playability?["status"] as? String ?? "ERROR"
        if status != "OK" {
            if status == "LOGIN_REQUIRED" && name == "ANDROID_VR" { visitorData = nil }
            print("[StreamResolver] \(name) status=\(status) for \(videoId)")
            return nil
        }

        guard let formats = (json["streamingData"] as? [String: Any])?["adaptiveFormats"] as? [[String: Any]]
        else { return nil }

        var bestMp4: [String: Any]?
        var bestWebm: [String: Any]?
        for f in formats {
            guard let mime = f["mimeType"] as? String, mime.hasPrefix("audio/"),
                  let url = f["url"] as? String, !url.isEmpty else { continue }
            let bitrate = (f["bitrate"] as? NSNumber)?.int64Value ?? 0
            if mime.contains("mp4") {
                if bestMp4 == nil || bitrate > ((bestMp4?["bitrate"] as? NSNumber)?.int64Value ?? 0) { bestMp4 = f }
            } else {
                if bestWebm == nil || bitrate > ((bestWebm?["bitrate"] as? NSNumber)?.int64Value ?? 0) { bestWebm = f }
            }
        }
        guard let best = bestMp4 ?? bestWebm,
              let url = best["url"] as? String,
              let fullMime = best["mimeType"] as? String else {
            print("[StreamResolver] \(name) no audio formats for \(videoId)")
            return nil
        }
        let mime = fullMime.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
        print("[StreamResolver] OK \(name) videoId=\(videoId) mime=\(mime)")
        return StreamResult(url: url, mimeType: mime)
    }
}

enum AudioDownloader {
    private static let chromeUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/128.0.0.0 Safari/537.36"

    /// Resolves + downloads with up to 6 parallel 2 MB range requests (like
    /// Android); returns the actual path (extension matches the container).
    static func downloadAudio(videoId: String, destPath: String) async throws -> String {
        let stream = try await StreamResolver.shared.resolve(videoId)
        let base = (destPath as NSString).deletingPathExtension
        let actualPath = base + stream.fileExtension
        let dest = URL(fileURLWithPath: actualPath)
        try FileManager.default.createDirectory(
            at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let url = URL(string: stream.url) else { throw DownloadError("Bad stream URL") }

        // Probe content length with a 0-0 range request.
        var contentLength: Int64 = -1
        if let (code, _, headers) = try? await get(url, start: 0, end: 0), (200...206).contains(code) {
            if let cr = headers["content-range"], let total = Int64(cr.split(separator: "/").last ?? "") {
                contentLength = total
            } else if let cl = headers["content-length"], let n = Int64(cl) {
                contentLength = n
            }
        }

        let fm = FileManager.default
        do {
            if contentLength > 0 {
                let chunk: Int64 = 2 * 1024 * 1024
                let numChunks = Int((contentLength + chunk - 1) / chunk)
                fm.createFile(atPath: actualPath, contents: nil)
                let handle = try FileHandle(forWritingTo: dest)
                defer { try? handle.close() }
                try handle.truncate(atOffset: UInt64(contentLength))
                let writeLock = NSLock()

                try await withThrowingTaskGroup(of: Void.self) { group in
                    var next = 0
                    func add() {
                        let i = next; next += 1
                        let start = Int64(i) * chunk
                        let end = min(start + chunk - 1, contentLength - 1)
                        group.addTask {
                            let (code, bytes, _) = try await get(url, start: start, end: end)
                            guard (200...206).contains(code) else { throw DownloadError("HTTP \(code) on chunk \(i)") }
                            writeLock.lock(); defer { writeLock.unlock() }
                            try handle.seek(toOffset: UInt64(start))
                            try handle.write(contentsOf: bytes)
                        }
                    }
                    while next < min(numChunks, 6) { add() }
                    while try await group.next() != nil {
                        if next < numChunks { add() }
                    }
                }
            } else {
                let (code, bytes, _) = try await get(url, start: -1, end: -1)
                guard (200...206).contains(code) else { throw DownloadError("HTTP \(code)") }
                try bytes.write(to: dest)
            }
        } catch {
            try? fm.removeItem(at: dest)
            throw error
        }
        return actualPath
    }

    /// GET with optional Range header (start < 0 means none).
    private static func get(_ url: URL, start: Int64, end: Int64) async throws -> (Int, Data, [String: String]) {
        var req = URLRequest(url: url)
        req.setValue(chromeUA, forHTTPHeaderField: "User-Agent")
        if start >= 0 { req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range") }
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        let (data, resp) = try await URLSession(configuration: c).data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw DownloadError("No response") }
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields { headers["\(k)".lowercased()] = "\(v)" }
        return (http.statusCode, data, headers)
    }
}
