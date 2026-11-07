import AVFoundation
import KAGCore
import UIKit
import UniformTypeIdentifiers

/// Streams a PAK payload to AVFoundation through a custom URL scheme (byte-range requests are
/// served straight from the container, so large `.mp4` files are never extracted).
final class PAKResourceLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "kagpak"
    let assets: AssetProvider
    let entry: PAKEntry
    private let queue = DispatchQueue(label: "com.kagengine.pak-resource-loader")

    init(assets: AssetProvider, entry: PAKEntry) {
        self.assets = assets
        self.entry = entry
        super.init()
    }

    func makeAsset() -> AVURLAsset {
        var components = URLComponents()
        components.scheme = PAKResourceLoader.scheme
        components.host = "pak"
        components.path = "/" + entry.key
        let url = components.url ?? URL(fileURLWithPath: "/" + entry.key)
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    private var contentType: String {
        switch entry.payloadExtension {
        case "mp4", "m4v": return UTType.mpeg4Movie.identifier
        case "mov": return UTType.quickTimeMovie.identifier
        case "m4a": return UTType.mpeg4Audio.identifier
        case "mp3": return UTType.mp3.identifier
        case "wav": return UTType.wav.identifier
        default: return UTType.mpeg4Movie.identifier
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(entry.length)
            info.isByteRangeAccessSupported = true
        }
        if let dataRequest = loadingRequest.dataRequest {
            let start = UInt64(max(0, dataRequest.currentOffset > 0 ? dataRequest.currentOffset : dataRequest.requestedOffset))
            let end: UInt64
            if dataRequest.requestsAllDataToEndOfResource {
                end = entry.length
            } else {
                end = min(entry.length, UInt64(dataRequest.requestedOffset) + UInt64(max(0, dataRequest.requestedLength)))
            }
            var position = start
            let chunk: UInt64 = 512 * 1024
            while position < end {
                if loadingRequest.isCancelled { return true }
                let upper = min(end, position + chunk)
                do {
                    let data = try assets.readData(entry, range: position..<upper)
                    if data.isEmpty { break }
                    dataRequest.respond(with: data)
                    position += UInt64(data.count)
                } catch {
                    loadingRequest.finishLoading(with: error)
                    return true
                }
            }
        }
        loadingRequest.finishLoading()
        return true
    }
}

/// Multi-channel audio: one BGM channel (looping, fade-in/out, cross-fade, `[bgmopt]` volume),
/// polyphonic sound-effect buffers (`buf=`), and completion callbacks for `[wbgm]` / `[wse]`.
final class AudioVideoManager: NSObject, AVAudioPlayerDelegate {
    let assets: AssetProvider
    var onLog: ((String) -> Void)?

    private var bgm: AVAudioPlayer?
    private var bgmKey: String?
    private var bgmTargetVolume: Float = 1
    private var bgmWaiters: [() -> Void] = []
    private var retiring: [AVAudioPlayer] = []
    private var seBuffers: [String: AVAudioPlayer] = [:]
    private var seWaiters: [String: [() -> Void]] = [:]
    private var seVolume: Float = 1

    init(assets: AssetProvider) {
        self.assets = assets
        super.init()
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [])
        try? session.setActive(true)
    }

    func handle(_ command: AudioCommand, completion: @escaping () -> Void) {
        switch command {
        case .playBGM(let request):
            playBGM(request)
            completion()
        case .crossfadeBGM(let request, let duration):
            crossfade(to: request, duration: duration / 1000)
            completion()
        case .stopBGM(let fadeOut):
            stopBGM(fadeOut: fadeOut / 1000)
            completion()
        case .pauseBGM:
            bgm?.pause()
            completion()
        case .resumeBGM:
            bgm?.play()
            completion()
        case .playSE(let request):
            playSE(request)
            completion()
        case .stopSE(let buffer, let fadeOut):
            stopSE(buffer: buffer, fadeOut: fadeOut / 1000)
            completion()
        case .setBGMVolume(let volume, let duration):
            bgmTargetVolume = Float(volume)
            bgm?.setVolume(Float(volume), fadeDuration: max(0, duration / 1000))
            completion()
        case .setSEVolume(let volume, let buffer, _):
            seVolume = Float(volume)
            if let buffer = buffer {
                seBuffers[buffer]?.volume = Float(volume)
            }
            completion()
        case .waitBGM:
            if let player = bgm, player.isPlaying, player.numberOfLoops == 0 {
                bgmWaiters.append(completion)
            } else {
                completion()
            }
        case .waitSE(let buffer):
            if let player = seBuffers[buffer], player.isPlaying, player.numberOfLoops == 0 {
                seWaiters[buffer, default: []].append(completion)
            } else {
                completion()
            }
        }
    }

    private func makePlayer(_ request: AudioRequest) -> AVAudioPlayer? {
        let start = CACurrentMediaTime()
        defer {
            PerformanceMonitor.shared.add("audio", seconds: CACurrentMediaTime() - start)
        }
        guard let entry = assets.entry(for: request.key) else {
            onLog?("audio not found: \(request.storage)")
            return nil
        }
        do {
            let data = try assets.readData(entry)
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.numberOfLoops = request.loop ? -1 : 0
            player.prepareToPlay()
            return player
        } catch {
            onLog?("cannot play \(request.storage) (\(entry.payloadExtension)): \(error.localizedDescription)")
            return nil
        }
    }

    private func playBGM(_ request: AudioRequest) {
        if bgmKey == request.key, let player = bgm, player.isPlaying {
            bgmTargetVolume = Float(request.volume)
            player.setVolume(Float(request.volume), fadeDuration: 0.2)
            return
        }
        stopBGM(fadeOut: 0)
        guard let player = makePlayer(request) else { return }
        bgm = player
        bgmKey = request.key
        bgmTargetVolume = Float(request.volume)
        if request.fadeIn > 0 {
            player.volume = 0
            player.play()
            player.setVolume(Float(request.volume), fadeDuration: request.fadeIn / 1000)
        } else {
            player.volume = Float(request.volume)
            player.play()
        }
    }

    private func crossfade(to request: AudioRequest, duration: Double) {
        if let old = bgm {
            retire(old, fadeOut: duration)
        }
        bgm = nil
        bgmKey = nil
        guard let player = makePlayer(request) else { return }
        bgm = player
        bgmKey = request.key
        bgmTargetVolume = Float(request.volume)
        player.volume = 0
        player.play()
        player.setVolume(Float(request.volume), fadeDuration: max(0.01, duration))
    }

    private func stopBGM(fadeOut: Double) {
        guard let player = bgm else { return }
        bgm = nil
        bgmKey = nil
        retire(player, fadeOut: fadeOut)
        let waiters = bgmWaiters
        bgmWaiters.removeAll()
        waiters.forEach { $0() }
    }

    private func retire(_ player: AVAudioPlayer, fadeOut: Double) {
        guard fadeOut > 0 else {
            player.stop()
            return
        }
        retiring.append(player)
        player.setVolume(0, fadeDuration: fadeOut)
        DispatchQueue.main.asyncAfter(deadline: .now() + fadeOut) { [weak self, weak player] in
            guard let self = self, let player = player else { return }
            player.stop()
            self.retiring.removeAll { $0 === player }
        }
    }

    private func playSE(_ request: AudioRequest) {
        if let previous = seBuffers[request.buffer] {
            previous.stop()
            finishSE(buffer: request.buffer)
        }
        guard let player = makePlayer(request) else { return }
        seBuffers[request.buffer] = player
        let volume = Float(request.volume)
        if request.fadeIn > 0 {
            player.volume = 0
            player.play()
            player.setVolume(volume, fadeDuration: request.fadeIn / 1000)
        } else {
            player.volume = volume
            player.play()
        }
    }

    private func stopSE(buffer: String?, fadeOut: Double) {
        let targets = buffer.map { [$0] } ?? Array(seBuffers.keys)
        for key in targets {
            guard let player = seBuffers[key] else { continue }
            seBuffers[key] = nil
            retire(player, fadeOut: fadeOut)
            finishSE(buffer: key)
        }
    }

    private func finishSE(buffer: String) {
        let waiters = seWaiters[buffer] ?? []
        seWaiters[buffer] = nil
        waiters.forEach { $0() }
    }

    func stopAll() {
        stopBGM(fadeOut: 0)
        stopSE(buffer: nil, fadeOut: 0)
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.bgm === player {
                let waiters = self.bgmWaiters
                self.bgmWaiters.removeAll()
                waiters.forEach { $0() }
            }
            for (key, value) in self.seBuffers where value === player {
                self.seBuffers[key] = nil
                self.finishSE(buffer: key)
            }
        }
    }

    // MARK: Video

    /// Builds an `AVPlayer` streaming a `[movie]` payload from the container.
    func makeMoviePlayer(_ request: MovieRequest) -> (AVPlayer, PAKResourceLoader)? {
        guard let entry = assets.entry(for: request.key) else {
            onLog?("movie not found: \(request.storage)")
            return nil
        }
        let loader = PAKResourceLoader(assets: assets, entry: entry)
        let player = AVPlayer(playerItem: AVPlayerItem(asset: loader.makeAsset()))
        player.volume = Float(request.volume)
        player.isMuted = request.muted
        return (player, loader)
    }
}
