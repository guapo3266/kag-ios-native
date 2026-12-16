import AVFoundation
import SpriteKit
import UIKit
import UniformTypeIdentifiers

/// Movies of Diesel games (SQSprite.createMovie): H.264/AAC MP4 payloads played by AVPlayer
/// straight from the SQPAK01 through an AVAssetResourceLoaderDelegate (byte ranges, no temporary
/// copy) and drawn in the stage with SKVideoNode.
///
/// Playback goes through the video node (see `startPlayback`). Seeks wait for the item to be
/// ready and land exactly (zero tolerance); a looping movie seeks back to the start and only
/// plays again once that seek completed. A movie whose item fails, or that fails to play to its
/// end, is reported finished so scripts waiting for it carry on.
final class DieselMovieManager: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "sqpak"

    private let archive: DSLArchive
    private let loaderQueue = DispatchQueue(label: "diesel.movie.loader", qos: .userInitiated)
    private var movies: [UInt32: Movie] = [:]
    private var failedPlays: Set<UInt32> = []
    private var observers: [NSObjectProtocol] = []
    private var muted = false
    private var inBackground = false
    /// An audio interruption, or the headphones unplugged: resumed by iOS, by the player
    /// ("Reanudar audio") or when the app becomes active again.
    private var interrupted = false
    private var menuPaused = false
    var log: ((String) -> Void)?

    private final class Movie {
        let id: UInt32
        let path: String
        let player: AVPlayer
        let node: SKVideoNode
        var loop = false
        var playing = false
        var paused = false
        var finished = false
        /// Seek requested before the item was ready to play (applied once it is).
        var pendingSeekMs: Double?
        var seeking = false
        var seekGeneration = 0
        /// Position reported while a seek is pending or running.
        var reportedSeekPosMs: Double = 0
        var endObserver: NSObjectProtocol?
        var failObserver: NSObjectProtocol?
        var statusObservation: NSKeyValueObservation?

        init(id: UInt32, path: String, player: AVPlayer) {
            self.id = id
            self.path = path
            self.player = player
            node = SKVideoNode(avPlayer: player)
        }
    }

    init(archive: DSLArchive) {
        self.archive = archive
        super.init()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.interrupted = true
                self.pauseActivePlayers()
            case .ended:
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    self.interrupted = false
                    self.resumeActivePlayers()
                }
            @unknown default:
                break
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            switch reason {
            case .oldDeviceUnavailable:
                self.interrupted = true
                self.pauseActivePlayers()
            case .newDeviceAvailable, .routeConfigurationChange, .override:
                self.resumeActivePlayers()
            default:
                break
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.interrupted else { return }
            self.interrupted = false
            self.resumeActivePlayers()
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for movie in movies.values { remove(movie) }
    }

    private var canPlay: Bool { !inBackground && !interrupted && !menuPaused }

    /// SKVideoNode keeps a playing state of its own and only draws new frames while it is
    /// playing: a player started behind its back runs on with a frozen picture. Playback
    /// therefore goes through the node, which drives the player's rate.
    private func startPlayback(_ movie: Movie) {
        movie.node.play()
        if movie.player.rate == 0 { movie.player.play() }
    }

    private func stopPlayback(_ movie: Movie) {
        movie.node.pause()
        movie.player.pause()
    }

    /// SpriteKit may also start or stop a video node on its own (the node leaves or joins the
    /// scene, the scene pauses or resumes): once per frame the player follows the script again.
    /// A seek in flight or not applied yet decides by itself when to play.
    private func reconcile(_ movie: Movie) {
        guard let item = movie.player.currentItem, item.status == .readyToPlay,
              !movie.seeking, movie.pendingSeekMs == nil else { return }
        let shouldPlay = movie.playing && !movie.paused && !movie.finished && canPlay
        if shouldPlay {
            guard movie.player.rate == 0 else { return }
            let duration = item.duration
            if duration.isNumeric, duration.seconds > 0, movie.player.currentTime() >= duration { return }
            startPlayback(movie)
        } else if movie.player.rate != 0 {
            stopPlayback(movie)
        }
    }

    private func pauseActivePlayers() {
        for movie in movies.values { stopPlayback(movie) }
    }

    private func resumeActivePlayers() {
        guard canPlay else { return }
        for movie in movies.values where movie.playing && !movie.paused && !movie.seeking {
            startPlayback(movie)
        }
    }

    private func url(for key: String) -> URL? {
        var components = URLComponents()
        components.scheme = DieselMovieManager.scheme
        components.host = "pak"
        components.path = "/" + key
        return components.url
    }

    /// Seeks exactly to `ms` once the item is ready; `resumeAfter` plays again when it lands.
    private func performSeek(_ movie: Movie, ms: Double, resumeAfter: Bool) {
        let clampedMs = ms.isFinite ? max(0, ms) : 0
        movie.reportedSeekPosMs = clampedMs
        movie.seeking = true
        guard movie.player.currentItem?.status == .readyToPlay else {
            movie.pendingSeekMs = clampedMs
            return
        }
        movie.pendingSeekMs = nil
        movie.seekGeneration &+= 1
        let generation = movie.seekGeneration
        let target = CMTime(seconds: clampedMs / 1000.0, preferredTimescale: 600)
        movie.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak movie] finished in
            DispatchQueue.main.async {
                guard let self, let movie, self.movies[movie.id] === movie, movie.seekGeneration == generation else { return }
                movie.seeking = false
                if resumeAfter && finished && movie.playing && !movie.paused && self.canPlay {
                    self.startPlayback(movie)
                }
            }
        }
    }

    private func markFailed(_ movie: Movie, reason: String?) {
        movie.playing = false
        movie.paused = false
        movie.finished = true
        movie.pendingSeekMs = nil
        movie.seeking = false
        stopPlayback(movie)
        if let reason, !reason.isEmpty {
            log?("Error de vídeo (\(movie.path)): \(reason)")
        }
    }

    func handle(_ command: DSLMediaCommand) {
        switch command.op {
        case .load:
            load(id: command.mediaId, path: command.path)
        case .play:
            guard let movie = movies[command.mediaId] else {
                failedPlays.insert(command.mediaId)  // reported finished on the next update
                return
            }
            failedPlays.remove(command.mediaId)
            if movie.player.currentItem?.status == .failed {
                markFailed(movie, reason: movie.player.currentItem?.error?.localizedDescription)
                return
            }
            let duration = movie.player.currentItem?.duration ?? .invalid
            let atEnd = duration.isValid && duration.isNumeric && duration.seconds > 0
                && movie.player.currentTime() >= duration
            let needsRewind = (movie.finished || atEnd) && movie.pendingSeekMs == nil
            movie.finished = false
            movie.paused = false
            movie.playing = true
            if needsRewind {
                performSeek(movie, ms: 0, resumeAfter: true)
            } else if !movie.seeking && canPlay {
                startPlayback(movie)
            }
        case .stop:
            failedPlays.remove(command.mediaId)
            guard let movie = movies[command.mediaId] else { return }
            movie.playing = false
            movie.paused = false
            movie.finished = false
            stopPlayback(movie)
            performSeek(movie, ms: 0, resumeAfter: false)
        case .pause:
            if let movie = movies[command.mediaId] {
                movie.paused = true
                stopPlayback(movie)
            }
        case .resume:
            if let movie = movies[command.mediaId], movie.playing {
                movie.paused = false
                if !movie.seeking && canPlay { startPlayback(movie) }
            }
        case .seek:
            if let movie = movies[command.mediaId] {
                performSeek(movie, ms: command.valueMs, resumeAfter: movie.playing && !movie.paused)
            }
        case .unload:
            failedPlays.remove(command.mediaId)
            if let movie = movies.removeValue(forKey: command.mediaId) { remove(movie) }
        case .preload:
            break
        @unknown default:
            break
        }
    }

    private func load(id: UInt32, path: String) {
        failedPlays.remove(id)
        if let old = movies.removeValue(forKey: id) { remove(old) }
        guard let entry = archive.entry(forPath: path) else {
            log?("Vídeo no encontrado en el .pak: \(path)")
            return
        }
        let playable = ["mp4", "m4v", "mov"]
        if !playable.contains(entry.realFormat.lowercased()) {
            log?("Formato de vídeo no reproducible en iOS (\(entry.realFormat)): reempaqueta con ffmpeg disponible")
        }
        guard let url = url(for: entry.key) else { return }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: loaderQueue)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = muted
        player.actionAtItemEnd = .pause
        let movie = Movie(id: id, path: path, player: player)
        let center = NotificationCenter.default
        movie.endObserver = center.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item,
                                               queue: .main) { [weak self, weak movie] _ in
            guard let self, let movie, self.movies[id] === movie, movie.playing else { return }
            if movie.loop {
                self.performSeek(movie, ms: 0, resumeAfter: true)
            } else {
                movie.playing = false
                movie.paused = false
                movie.finished = true
            }
        }
        movie.failObserver = center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item,
                                                queue: .main) { [weak self, weak movie] note in
            guard let self, let movie, self.movies[id] === movie else { return }
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            self.markFailed(movie, reason: error?.localizedDescription)
        }
        movie.statusObservation = item.observe(\.status, options: [.new]) { [weak self, weak movie] observed, _ in
            let status = observed.status
            let message = observed.error?.localizedDescription
            DispatchQueue.main.async {
                guard let self, let movie, self.movies[id] === movie else { return }
                switch status {
                case .readyToPlay:
                    if let target = movie.pendingSeekMs {
                        self.performSeek(movie, ms: target, resumeAfter: movie.playing && !movie.paused)
                    } else if movie.playing && !movie.paused && !movie.seeking && self.canPlay {
                        self.startPlayback(movie)
                    }
                case .failed:
                    self.markFailed(movie, reason: message)
                default:
                    break
                }
            }
        }
        movies[id] = movie
    }

    private func remove(_ movie: Movie) {
        movie.playing = false
        movie.paused = false
        movie.seeking = false
        movie.pendingSeekMs = nil
        movie.seekGeneration &+= 1
        stopPlayback(movie)
        movie.statusObservation?.invalidate()
        movie.statusObservation = nil
        if let observer = movie.endObserver {
            NotificationCenter.default.removeObserver(observer)
            movie.endObserver = nil
        }
        if let observer = movie.failObserver {
            NotificationCenter.default.removeObserver(observer)
            movie.failObserver = nil
        }
        if let item = movie.player.currentItem {
            item.cancelPendingSeeks()
            item.asset.cancelLoading()
        }
        movie.node.removeFromParent()
        movie.player.replaceCurrentItem(with: nil)
    }

    func videoNode(for id: UInt32) -> SKVideoNode? {
        movies[id]?.node
    }

    /// Volume / loop from DieselCore and playback state back to it.
    func update(engine: DSLEngine) {
        var count = 0
        if let states = engine.mediaStates(withCount: &count) {
            for i in 0..<count where states[i].movie != 0 {
                guard let movie = movies[states[i].id] else { continue }
                movie.player.volume = max(0, min(1, states[i].volume))
                movie.loop = states[i].loop != 0
            }
        }
        for movie in movies.values {
            reconcile(movie)
            let positionMs: Double
            if movie.seeking || movie.pendingSeekMs != nil {
                positionMs = movie.reportedSeekPosMs
            } else {
                let seconds = movie.player.currentTime().seconds
                positionMs = seconds.isFinite ? max(0, seconds * 1000) : 0
            }
            let durationSeconds = movie.player.currentItem?.duration.seconds ?? 0
            let durationMs = durationSeconds.isFinite ? max(0, durationSeconds * 1000) : 0
            engine.reportMedia(movie.id, movie: true,
                               playing: movie.playing && !movie.paused && canPlay && !movie.finished,
                               finished: movie.finished,
                               positionMs: positionMs,
                               durationMs: durationMs, amplitude: 0, pulse: 0)
            movie.finished = false
        }
        if !failedPlays.isEmpty {
            for id in failedPlays {
                engine.reportMedia(id, movie: true, playing: false, finished: true,
                                   positionMs: 0, durationMs: 0, amplitude: 0, pulse: 0)
            }
            failedPlays.removeAll()
        }
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        for movie in movies.values { movie.player.isMuted = muted }
    }

    /// The native menu or a dialog covers the game: movies hold their frame meanwhile.
    func setMenuPaused(_ paused: Bool) {
        guard menuPaused != paused else { return }
        menuPaused = paused
        if paused {
            pauseActivePlayers()
        } else {
            resumeActivePlayers()
        }
    }

    func pauseAll() {
        inBackground = true
        pauseActivePlayers()
    }

    func resumeAll() {
        inBackground = false
        resumeActivePlayers()
    }

    /// "Reanudar audio": the player wants sound back after an interruption or a route change.
    func resumeFromUser() {
        interrupted = false
        resumeActivePlayers()
    }

    func shutdown() {
        failedPlays.removeAll()
        for movie in movies.values { remove(movie) }
        movies.removeAll()
    }

    // MARK: AVAssetResourceLoaderDelegate (runs on loaderQueue)

    /// Answers a byte range in 512 KB pieces, one per queue turn, so a cancelled request (a seek
    /// or an unload) stops between pieces instead of after the whole range.
    private func pumpChunk(_ loadingRequest: AVAssetResourceLoadingRequest,
                           dataRequest: AVAssetResourceLoadingDataRequest,
                           entry: DSLPakEntry, offset: UInt64, end: UInt64) {
        if loadingRequest.isCancelled { return }
        if offset >= end {
            loadingRequest.finishLoading()
            return
        }
        let length = min(UInt64(512 * 1024), end - offset)
        guard let data = archive.data(for: entry, offset: offset, length: length), !data.isEmpty else {
            loadingRequest.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotDecodeContentData))
            return
        }
        dataRequest.respond(with: data)
        let next = offset + UInt64(data.count)
        if next >= end {
            loadingRequest.finishLoading()
        } else {
            loaderQueue.async { [weak self] in
                self?.pumpChunk(loadingRequest, dataRequest: dataRequest, entry: entry, offset: next, end: end)
            }
        }
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == DieselMovieManager.scheme else { return false }
        let key = String(url.path.dropFirst())
        guard let entry = archive.entry(forPath: key) else {
            loadingRequest.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
            return true
        }
        if let info = loadingRequest.contentInformationRequest {
            let format = entry.realFormat.lowercased()
            info.contentType = (format == "mov" ? UTType.quickTimeMovie : UTType.mpeg4Movie).identifier
            info.contentLength = Int64(entry.length)
            info.isByteRangeAccessSupported = true
        }
        if let request = loadingRequest.dataRequest {
            let start = UInt64(max(0, request.requestedOffset))
            let end: UInt64 = request.requestsAllDataToEndOfResource
                ? entry.length
                : min(entry.length, start + UInt64(max(0, request.requestedLength)))
            pumpChunk(loadingRequest, dataRequest: request, entry: entry, offset: start, end: end)
        } else {
            loadingRequest.finishLoading()
        }
        return true
    }
}
