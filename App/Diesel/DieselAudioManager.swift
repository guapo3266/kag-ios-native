import AVFoundation
import Foundation

/// Sound for Diesel games on AVAudioEngine. Each SQSound is a voice: player → varispeed (pitch /
/// frequency) → delay (echo) → reverb (preset) → main mixer. Ogg Vorbis is decoded with
/// stb_vorbis (DSLVorbisDecoder) in small chunks, honouring LOOPSTART/LOOPLENGTH; AAC/MP3/WAV go
/// through AVAudioFile. Volumes arrive already resolved by DieselCore (fades, type and group
/// volumes, master volume); this layer only reports position, end of playback and RMS level.
final class DieselAudioManager {
    private let archive: DSLArchive
    private let engine = AVAudioEngine()
    private var voices: [UInt32: Voice] = [:]
    private var pendingPaths: [UInt32: String] = [:]
    private var engineReady = false
    private var observers: [NSObjectProtocol] = []
    private var inBackground = false
    private var interrupted = false
    private var awaitingUser = false
    private var suspended: Bool { inBackground || interrupted || awaitingUser }
    var onNeedsResume: (() -> Void)?
    private let cacheFolder: URL
    private var preloaded: [String: Data] = [:]
    private var failedPlays: Set<UInt32> = []

    /// Native "Silencio" switch from the Diesel menu.
    var muted = false {
        didSet { engine.mainMixerNode.outputVolume = muted ? 0 : 1 }
    }

    static let chunkFrames: AVAudioFrameCount = 8192
    static let chunksAhead = 3

    private enum Source {
        case vorbis(DSLVorbisDecoder)
        case file(AVAudioFile)
    }

    private final class Voice {
        let id: UInt32
        let path: String
        let source: Source
        let format: AVAudioFormat
        let player = AVAudioPlayerNode()
        let varispeed = AVAudioUnitVarispeed()
        let delay = AVAudioUnitDelay()
        let reverb = AVAudioUnitReverb()
        var loop = false
        var playing = false
        var paused = false
        var finished = false
        var exhausted = false
        var needsStart = false
        var generation = 0
        var pending: [(end: Int64, rms: Float)] = []
        var positionFrames: Int64 = 0
        var amplitude: Float = 0
        var reverbPreset = -2

        init(id: UInt32, path: String, source: Source, format: AVAudioFormat) {
            self.id = id
            self.path = path
            self.source = source
            self.format = format
        }

        var totalFrames: Int64 {
            switch source {
            case .vorbis(let decoder): return decoder.totalFrames
            case .file(let file): return file.length
            }
        }

        var readPosition: Int64 {
            switch source {
            case .vorbis(let decoder): return decoder.position
            case .file(let file): return file.framePosition
            }
        }

        @discardableResult
        func seek(_ frame: Int64) -> Bool {
            let target = max(0, min(frame, totalFrames))
            switch source {
            case .vorbis(let decoder): return decoder.seek(toFrame: target)
            case .file(let file):
                file.framePosition = target
                return true
            }
        }

        /// A Vorbis buffer can span several wraps of a short loop.
        func read(maxFrames frames: AVAudioFrameCount) -> (AVAudioPCMBuffer, Float)? {
            switch source {
            case .vorbis(let decoder):
                var rms: Float = 0
                guard let buffer = decoder.readBuffer(withFrames: frames, format: format, looping: loop, rms: &rms) else { return nil }
                return (buffer, rms)
            case .file(let file):
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
                do {
                    try file.read(into: buffer, frameCount: frames)
                } catch {
                    return nil
                }
                guard buffer.frameLength > 0 else { return nil }
                var sum: Float = 0
                if let channel = buffer.floatChannelData?[0] {
                    for i in 0..<Int(buffer.frameLength) { sum += channel[i] * channel[i] }
                }
                return (buffer, (sum / Float(buffer.frameLength)).squareRoot())
            }
        }
    }

    init(archive: DSLArchive) {
        self.archive = archive
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        cacheFolder = caches.appendingPathComponent("DieselAudio", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            self?.rebuildPlayback()
        })
        let session = AVAudioSession.sharedInstance()
        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.interrupted = true
                self.suspendPlayback()
            case .ended:
                self.interrupted = false
                let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    self.resumePlayback()
                } else {
                    self.waitForUser()
                }
            @unknown default: break
            }
        })
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] note in
            guard let self, let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            switch reason {
            case .oldDeviceUnavailable:
                self.suspendPlayback()
                self.waitForUser()
            case .newDeviceAvailable, .routeConfigurationChange, .override:
                self.rebuildPlayback()
            default: break
            }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        engine.stop()
    }

    private func ensureEngine() -> Bool {
        guard !suspended else { return false }
        if engineReady && engine.isRunning { return true }
        let session = AVAudioSession.sharedInstance()
        engine.mainMixerNode.outputVolume = muted ? 0 : 1
        do {
            if session.category != .playback { try session.setCategory(.playback, mode: .default) }
            try session.setActive(true)
            guard engine.outputNode.outputFormat(forBus: 0).sampleRate > 0 else { return false }
            engine.prepare()
            try engine.start()
            engineReady = true
        } catch {
            engineReady = false
        }
        return engineReady
    }

    private func suspendPlayback() {
        // Hardware changes invalidate scheduled buffers. Restore the last completed
        // chunk, never the decoder's read-ahead position or a stale callback.
        for voice in voices.values where voice.playing {
            voice.generation += 1
            voice.player.stop()
            voice.pending.removeAll()
            voice.exhausted = false
            voice.needsStart = true
            voice.amplitude = 0
            voice.seek(voice.positionFrames)
        }
        engine.pause()
        engineReady = false
    }

    private func waitForUser() {
        guard voices.values.contains(where: { $0.playing }) else { return }
        awaitingUser = true
        onNeedsResume?()
    }

    func resumeFromUser() {
        awaitingUser = false
        resumePlayback()
    }

    private func rebuildPlayback() {
        suspendPlayback()
        resumePlayback()
    }

    private func resumePlayback() {
        guard !suspended, voices.values.contains(where: { $0.playing && !$0.paused }) else { return }
        guard ensureEngine() else {
            waitForUser()
            return
        }
        for voice in voices.values where voice.playing && !voice.paused {
            if voice.pending.isEmpty {
                for _ in 0..<Self.chunksAhead { schedule(voice) }
            }
            if voice.playing && !voice.player.isPlaying { voice.player.play() }
            voice.needsStart = false
        }
    }

    // MARK: commands

    func handle(_ command: DSLMediaCommand) {
        switch command.op {
        case .load:
            load(id: command.mediaId, path: command.path)
        case .play:
            play(id: command.mediaId)
        case .stop:
            stop(id: command.mediaId)
        case .pause:
            if let voice = voices[command.mediaId], voice.playing {
                voice.paused = true
                voice.player.pause()
            }
        case .resume:
            if let voice = voices[command.mediaId], voice.paused {
                voice.paused = false
                voice.needsStart = true
            }
        case .seek:
            if let voice = materialize(id: command.mediaId) {
                let requested = command.valueMs / 1000 * voice.format.sampleRate
                guard requested.isFinite else { break }
                let frame = Int64(min(Double(voice.totalFrames), max(0, requested.rounded())))
                let wasPlaying = voice.playing
                let wasPaused = voice.paused
                stop(id: voice.id)
                if !voice.seek(frame) { voice.seek(0) }
                voice.positionFrames = voice.readPosition
                if wasPlaying { start(voice) }
                voice.paused = wasPaused
            }
        case .unload:
            unload(id: command.mediaId)
        case .preload:
            if preloaded[command.path] == nil, let data = archive.data(forPath: command.path), data.count < 4 << 20 {
                preloaded[command.path] = data
            }
        @unknown default:
            break
        }
    }

    private func source(for path: String) -> (Source, AVAudioFormat)? {
        guard let entry = archive.entry(forPath: path) else { return nil }
        let data = preloaded[path] ?? archive.data(for: entry)
        guard let data = data else { return nil }
        if entry.realFormat == "ogg" || data.prefix(4) == Data("OggS".utf8) {
            guard let decoder = DSLVorbisDecoder(data: data), decoder.channels > 0,
                  let format = AVAudioFormat(standardFormatWithSampleRate: decoder.sampleRate,
                                             channels: AVAudioChannelCount(min(decoder.channels, 2))) else { return nil }
            return (.vorbis(decoder), format)
        }
        // AVAudioFile needs a URL: payloads are copied once into Caches.
        let name = entry.key.replacingOccurrences(of: "/", with: "_")
        let url = cacheFolder.appendingPathComponent("\(archive.fileSize)_\(name)")
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                return nil
            }
        }
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        return (.file(file), file.processingFormat)
    }

    private func load(id: UInt32, path: String) {
        unload(id: id)
        // Defer decoding and AVAudioNode attachment until play/seek so bulk boot preloads
        // (e.g. dozens of full-length BGMs) never stall the main thread or waste memory.
        pendingPaths[id] = path
    }

    private func materialize(id: UInt32) -> Voice? {
        if let existing = voices[id] { return existing }
        guard let path = pendingPaths[id], let loaded = source(for: path) else { return nil }
        let format = loaded.1
        let voice = Voice(id: id, path: path, source: loaded.0, format: format)
        engine.attach(voice.player)
        engine.attach(voice.varispeed)
        engine.attach(voice.delay)
        engine.attach(voice.reverb)
        engine.connect(voice.player, to: voice.varispeed, format: format)
        engine.connect(voice.varispeed, to: voice.delay, format: format)
        engine.connect(voice.delay, to: voice.reverb, format: format)
        engine.connect(voice.reverb, to: engine.mainMixerNode, format: format)
        voice.delay.bypass = true
        voice.reverb.bypass = true
        voices[id] = voice
        return voice
    }

    private func unload(id: UInt32) {
        pendingPaths.removeValue(forKey: id)
        failedPlays.remove(id)
        guard let voice = voices.removeValue(forKey: id) else { return }
        voice.generation += 1
        voice.player.stop()
        for node in [voice.player, voice.varispeed, voice.delay, voice.reverb] as [AVAudioNode] {
            engine.detach(node)
        }
    }

    private func play(id: UInt32) {
        guard let voice = materialize(id: id) else {
            failedPlays.insert(id)
            return
        }
        failedPlays.remove(id)
        stop(id: id)
        voice.seek(0)
        voice.positionFrames = 0
        start(voice)
    }

    private func start(_ voice: Voice) {
        voice.playing = true
        voice.paused = false
        voice.finished = false
        voice.exhausted = false
        voice.pending.removeAll()
        // update() applies loop metadata and the resolved mix after the full
        // load/play/seek/pause batch, before the first sample is scheduled.
        voice.needsStart = true
    }

    private func stop(id: UInt32) {
        failedPlays.remove(id)
        guard let voice = voices[id] else { return }
        voice.generation += 1
        voice.player.stop()
        voice.pending.removeAll()
        voice.playing = false
        voice.paused = false
        voice.needsStart = false
        voice.finished = false
        voice.amplitude = 0
    }

    private func schedule(_ voice: Voice) {
        guard voice.playing, !voice.exhausted else { return }
        var chunk = voice.read(maxFrames: DieselAudioManager.chunkFrames)
        if chunk == nil, voice.loop, case .file = voice.source {
            voice.seek(0)
            chunk = voice.read(maxFrames: DieselAudioManager.chunkFrames)
        }
        guard let next = chunk else {
            voice.exhausted = true
            if voice.pending.isEmpty { finish(voice) }
            return
        }
        let buffer = next.0
        let rms = next.1
        voice.pending.append((voice.readPosition, rms))
        let generation = voice.generation
        let id = voice.id
        voice.player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, weak voice] _ in
            DispatchQueue.main.async {
                guard let voice, self?.voices[id] === voice else { return }
                self?.consumed(id: id, generation: generation)
            }
        }
    }

    private func consumed(id: UInt32, generation: Int) {
        guard let voice = voices[id], voice.generation == generation, !voice.pending.isEmpty else { return }
        let done = voice.pending.removeFirst()
        voice.positionFrames = done.end
        voice.amplitude = voice.pending.first?.rms ?? 0
        schedule(voice)
        if voice.exhausted && voice.pending.isEmpty { finish(voice) }
    }

    private func finish(_ voice: Voice) {
        voice.playing = false
        voice.finished = true
        voice.amplitude = 0
    }

    // MARK: per frame

    private static let reverbPresets: [AVAudioUnitReverbPreset] = [
        .smallRoom, .mediumRoom, .largeRoom, .mediumHall, .largeHall, .plate, .mediumChamber, .largeChamber,
        .cathedral, .largeRoom2, .mediumHall2, .mediumHall3, .largeHall2,
    ]

    /// Applies DieselCore's resolved state and reports playback back to it.
    func update(engine dsl: DSLEngine) {
        var count = 0
        var shouldStart = false
        if let states = dsl.mediaStates(withCount: &count) {
            for i in 0..<count {
                let state = states[i]
                guard state.movie == 0, let voice = voices[state.id] else { continue }
                voice.loop = state.loop != 0
                if voice.needsStart && !voice.paused { shouldStart = true }
                voice.player.volume = max(0, min(1, state.volume))
                voice.player.pan = max(-1, min(1, state.pan))
                voice.varispeed.rate = max(0.25, min(4, state.rate))
                if Int(state.reverbPreset) != voice.reverbPreset {
                    voice.reverbPreset = Int(state.reverbPreset)
                    if state.reverbPreset >= 0 {
                        let index = min(Int(state.reverbPreset), DieselAudioManager.reverbPresets.count - 1)
                        voice.reverb.loadFactoryPreset(DieselAudioManager.reverbPresets[index])
                        voice.reverb.wetDryMix = 40
                        voice.reverb.bypass = false
                    } else {
                        voice.reverb.bypass = true
                    }
                }
                if state.echoMix > 0 {
                    voice.delay.bypass = false
                    voice.delay.delayTime = TimeInterval(max(0, min(2000, state.echoDelayMs)) / 1000)
                    voice.delay.feedback = max(-100, min(100, state.echoFeedback * 100))
                    voice.delay.wetDryMix = max(0, min(100, state.echoMix * 100))
                } else {
                    voice.delay.bypass = true
                }
            }
        }
        if shouldStart { resumePlayback() }
        for voice in voices.values where voice.playing || voice.finished {
            let rate = voice.format.sampleRate
            let total = Double(voice.totalFrames) / rate * 1000
            let position = Double(voice.positionFrames) / rate * 1000
            dsl.reportMedia(voice.id, movie: false, playing: voice.playing && !voice.paused && !suspended, finished: voice.finished,
                            positionMs: position, durationMs: total, amplitude: voice.amplitude,
                            pulse: voice.amplitude > 0.05 ? 1 : 0)
            voice.finished = false
        }
        if !failedPlays.isEmpty {
            for id in failedPlays {
                dsl.reportMedia(id, movie: false, playing: false, finished: true,
                                positionMs: 0, durationMs: 0, amplitude: 0, pulse: 0)
            }
            failedPlays.removeAll()
        }
    }

    func pauseAll() {
        inBackground = true
        suspendPlayback()
    }

    func resumeAll() {
        inBackground = false
        resumePlayback()
    }

    func purgePreloads() {
        preloaded.removeAll()
    }

    func shutdown() {
        awaitingUser = false
        purgePreloads()
        pendingPaths.removeAll()
        failedPlays.removeAll()
        for id in Array(voices.keys) { unload(id: id) }
        engine.stop()
        engineReady = false
    }
}
