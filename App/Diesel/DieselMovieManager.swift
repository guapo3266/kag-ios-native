import AVFoundation
import SpriteKit
import UniformTypeIdentifiers

/// Movies of Diesel games (SQSprite.createMovie): H.264/AAC MP4 payloads played by AVPlayer
/// straight from the SQPAK01 through an AVAssetResourceLoaderDelegate (byte ranges, no temporary
/// copy) and drawn in the stage with SKVideoNode.
final class DieselMovieManager: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "sqpak"

    private let archive: DSLArchive
    private let loaderQueue = DispatchQueue(label: "diesel.movie.loader")
    private var movies: [UInt32: Movie] = [:]
    private var muted = false
    private var inBackground = false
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
        var observer: NSObjectProtocol?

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
    }

    deinit {
        for movie in movies.values { remove(movie) }
    }

    private func url(for key: String) -> URL? {
        var components = URLComponents()
        components.scheme = DieselMovieManager.scheme
        components.host = "pak"
        components.path = "/" + key
        return components.url
    }

    func handle(_ command: DSLMediaCommand) {
        switch command.op {
        case .load:
            load(id: command.mediaId, path: command.path)
        case .play:
            guard let movie = movies[command.mediaId] else { return }
            if movie.finished || movie.player.currentTime() >= (movie.player.currentItem?.duration ?? .zero) {
                movie.player.seek(to: .zero)
            }
            movie.finished = false
            movie.paused = false
            movie.playing = true
            if !inBackground { movie.player.play() }
        case .stop:
            guard let movie = movies[command.mediaId] else { return }
            movie.player.pause()
            movie.player.seek(to: .zero)
            movie.playing = false
            movie.paused = false
        case .pause:
            if let movie = movies[command.mediaId] {
                movie.paused = true
                movie.player.pause()
            }
        case .resume:
            if let movie = movies[command.mediaId], movie.playing {
                movie.paused = false
                if !inBackground { movie.player.play() }
            }
        case .seek:
            movies[command.mediaId]?.player.seek(to: CMTime(seconds: command.valueMs / 1000, preferredTimescale: 600))
        case .unload:
            if let movie = movies.removeValue(forKey: command.mediaId) { remove(movie) }
        case .preload:
            break
        @unknown default:
            break
        }
    }

    private func load(id: UInt32, path: String) {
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
        movie.observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item,
                                                                queue: .main) { [weak self, weak movie] _ in
            guard let self, let movie, self.movies[id] === movie, movie.playing else { return }
            if movie.loop {
                movie.player.seek(to: .zero)
                if !self.inBackground && !movie.paused { movie.player.play() }
            } else {
                movie.playing = false
                movie.finished = true
            }
        }
        movies[id] = movie
    }

    private func remove(_ movie: Movie) {
        movie.playing = false
        movie.player.pause()
        movie.player.currentItem?.cancelPendingSeeks()
        movie.player.currentItem?.asset.cancelLoading()
        movie.node.removeFromParent()
        if let observer = movie.observer {
            NotificationCenter.default.removeObserver(observer)
            movie.observer = nil
        }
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
            let position = movie.player.currentTime().seconds
            let duration = movie.player.currentItem?.duration.seconds ?? 0
            engine.reportMedia(movie.id, movie: true, playing: movie.playing && !movie.paused && !inBackground && !movie.finished,
                               finished: movie.finished,
                               positionMs: position.isFinite ? position * 1000 : 0,
                               durationMs: duration.isFinite ? duration * 1000 : 0, amplitude: 0, pulse: 0)
            movie.finished = false
        }
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        for movie in movies.values { movie.player.isMuted = muted }
    }

    func pauseAll() {
        inBackground = true
        for movie in movies.values { movie.player.pause() }
    }

    func resumeAll() {
        inBackground = false
        for movie in movies.values where movie.playing && !movie.paused { movie.player.play() }
    }

    func shutdown() {
        for movie in movies.values { remove(movie) }
        movies.removeAll()
    }

    // MARK: AVAssetResourceLoaderDelegate (runs on loaderQueue)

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
            var offset = UInt64(max(0, request.requestedOffset))
            let end: UInt64 = request.requestsAllDataToEndOfResource
                ? entry.length
                : min(entry.length, offset + UInt64(max(0, request.requestedLength)))
            let chunk: UInt64 = 1 << 20
            while offset < end {
                if loadingRequest.isCancelled { return true }
                let length = min(chunk, end - offset)
                guard let data = archive.data(for: entry, offset: offset, length: length), !data.isEmpty else {
                    loadingRequest.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotDecodeContentData))
                    return true
                }
                request.respond(with: data)
                offset += UInt64(data.count)
            }
        }
        loadingRequest.finishLoading()
        return true
    }
}
