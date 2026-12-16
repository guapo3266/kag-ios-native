import AVFoundation
import Foundation
import UIKit

/// Sound for Diesel games on AVAudioEngine. Each SQSound is a voice: player → varispeed (pitch /
/// frequency) → delay (echo) → reverb (preset) → main mixer. Ogg Vorbis is decoded with
/// stb_vorbis (DSLVorbisDecoder) in small chunks, honouring LOOPSTART/LOOPLENGTH; AAC/MP3/WAV go
/// through AVAudioFile. Volumes arrive already resolved by DieselCore (fades, type and group
/// volumes, master volume); this layer only reports position, end of playback and RMS level.
///
/// Everything here runs on the main thread except the blocking work done on `loadQueue`:
/// reading a payload from the archive, opening the decoder / AVAudioFile, creating the voice's
/// nodes, `.preload` reads and the audio session warm-up. Results come back on the main queue.
/// When audio may play (background, interruptions, waiting for the player) is decided by
/// `DieselAudioGate`, which also reclaims the session when iOS never ends an interruption.
final class DieselAudioManager {
    private let archive: DSLArchive
    private let engine = AVAudioEngine()
    private var voices: [UInt32: Voice] = [:]
    private var pendingPaths: [UInt32: String] = [:]
    /// Voices being opened on `loadQueue`, with the commands received for them meanwhile.
    private var loading: [UInt32: Loading] = [:]
    private let loadQueue = DispatchQueue(label: "diesel.audio.load", qos: .userInitiated)
    /// The engine of the last update(), to report a voice as soon as its background open finishes.
    private weak var reportTarget: DSLEngine?
    private var warmGeneration = 0
    private var engineReady = false
    private var observers: [NSObjectProtocol] = []
    private var gate = DieselAudioGate()
    private var suspended: Bool { gate.suspended }
    /// Session reactivation runs here, never behind a long decode on `loadQueue`.
    private let sessionQueue = DispatchQueue(label: "diesel.audio.session", qos: .userInitiated)
    var onNeedsResume: (() -> Void)?
    private let cacheFolder: URL
    private var preloaded: [String: Data] = [:]
    private var preloading: Set<String> = []
    private var preloadGeneration = 0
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

    /// A voice whose file is being opened in the background. Commands for it (play, seek, pause,
    /// resume, stop) are kept in order and replayed once it is ready; unload, a new load of the
    /// same id or shutdown() cancel it.
    private final class Loading {
        var commands: [DSLMediaCommand] = []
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
        var loopSettings: (Int32, Int32, Int32)?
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
                self.gate.interruptionBegan()
                self.suspendPlayback()
            case .ended:
                self.gate.interruptionEnded()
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
        // A `.began` can arrive with no `.ended` ever after it (another app kept the audio while
        // the game was away): becoming active again is the moment to take the session back.
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reclaimSession(force: true)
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

    /// Session start: loads the effect Audio Units and activates the audio session in the
    /// background, then starts the engine on the main thread while the game is still booting, so
    /// the first sound of the game does not pay for any of it in the middle of a frame.
    func prewarm() {
        warmGeneration &+= 1
        let generation = warmGeneration
        loadQueue.async { [weak self] in
            // The first instance of each Audio Unit type is the slow one; later voices reuse it.
            _ = (AVAudioUnitVarispeed(), AVAudioUnitDelay(), AVAudioUnitReverb())
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback { try? session.setCategory(.playback, mode: .default) }
            try? session.setActive(true)
            DispatchQueue.main.async {
                guard let self, self.warmGeneration == generation else { return }  // shut down meanwhile
                _ = self.ensureEngine()
            }
        }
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
        gate.waitForUser()
        onNeedsResume?()
    }

    /// "Reanudar audio" or "Silencio" turned off: the player wants sound now, so a stale
    /// interruption is reclaimed without waiting for the retry interval.
    func resumeFromUser() {
        gate.userResumed()
        reclaimSession(force: true)
        resumePlayback()
    }

    /// Reactivates the audio session while an interruption is still flagged (see
    /// `DieselAudioGate`). Activation runs off the main thread; if it succeeds and no newer
    /// interruption began meanwhile, playback resumes from the last completed chunk.
    private func reclaimSession(force: Bool) {
        guard let token = gate.reclaimToken(now: CACurrentMediaTime(), force: force) else { return }
        sessionQueue.async { [weak self] in
            let session = AVAudioSession.sharedInstance()
            var activated = true
            do {
                if session.category != .playback { try session.setCategory(.playback, mode: .default) }
                try session.setActive(true)
            } catch {
                activated = false  // another app still holds the audio (a call): try again later
            }
            DispatchQueue.main.async {
                guard let self, self.gate.reclaimFinished(token: token, activated: activated) else { return }
                self.resumePlayback()
            }
        }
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
        let id = command.mediaId
        switch command.op {
        case .load:
            load(id: id, path: command.path)
        case .unload:
            unload(id: id)
        case .preload:
            preload(path: command.path)
        default:
            // play and seek need the opened source: open it off the main thread first.
            if command.op == .play || command.op == .seek, voices[id] == nil, loading[id] == nil,
               let path = pendingPaths[id] {
                if archive.entry(forPath: path) != nil {
                    beginLoading(id: id, path: path)
                } else {
                    pendingPaths.removeValue(forKey: id)  // missing file: fails right away, as before
                }
            }
            if let pending = loading[id] {
                pending.commands.append(command)  // replayed in order once the voice is ready
            } else {
                apply(command)
            }
        }
    }

    /// Runs a voice command once the voice is open (or known to be unavailable).
    private func apply(_ command: DSLMediaCommand) {
        switch command.op {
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
            if let voice = voices[command.mediaId] {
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
        default:
            break
        }
    }

    /// Background (`loadQueue`): reads the payload, opens the decoder or AVAudioFile and creates
    /// the voice's nodes. Attaching them to the engine is left to the main thread.
    private static func openVoice(id: UInt32, path: String, archive: DSLArchive, cacheFolder: URL,
                                  preloaded: Data?) -> Voice? {
        guard let entry = archive.entry(forPath: path),
              let data = preloaded ?? archive.data(for: entry) else { return nil }
        let source: Source
        let format: AVAudioFormat
        if entry.realFormat == "ogg" || data.prefix(4) == Data("OggS".utf8) {
            guard let decoder = DSLVorbisDecoder(data: data), decoder.channels > 0,
                  let vorbisFormat = AVAudioFormat(standardFormatWithSampleRate: decoder.sampleRate,
                                                   channels: AVAudioChannelCount(min(decoder.channels, 2))) else { return nil }
            _ = decoder.totalFrames  // computed lazily by scanning to the last Ogg page: do it here
            source = .vorbis(decoder)
            format = vorbisFormat
        } else {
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
            source = .file(file)
            format = file.processingFormat
        }
        let voice = Voice(id: id, path: path, source: source, format: format)
        voice.delay.bypass = true
        voice.reverb.bypass = true
        return voice
    }

    /// Opens `path` on `loadQueue`; back on the main thread the voice is attached and the commands
    /// received meanwhile are replayed in order. Until then DieselCore keeps its own state for the
    /// sound (playing, position 0) and no report is sent for it.
    private func beginLoading(id: UInt32, path: String) {
        let token = Loading()
        loading[id] = token
        let archive = self.archive
        let cacheFolder = self.cacheFolder
        let preloadedData = preloaded[path]
        loadQueue.async { [weak self] in
            let voice = DieselAudioManager.openVoice(id: id, path: path, archive: archive,
                                                     cacheFolder: cacheFolder, preloaded: preloadedData)
            DispatchQueue.main.async {
                // Unloaded, loaded again or shut down meanwhile: drop the result.
                guard let self, self.loading[id] === token else { return }
                self.loading.removeValue(forKey: id)
                if let voice {
                    self.attachVoice(voice)
                } else {
                    self.pendingPaths.removeValue(forKey: id)  // a replayed play reports "finished"
                }
                for command in token.commands { self.apply(command) }
                // Duration and state reach DieselCore before its next tick, as with a synchronous open.
                if let dsl = self.reportTarget, let ready = self.voices[id], ready.playing || ready.finished {
                    self.report(ready, to: dsl)
                }
            }
        }
    }

    private func attachVoice(_ voice: Voice) {
        let format = voice.format
        engine.attach(voice.player)
        engine.attach(voice.varispeed)
        engine.attach(voice.delay)
        engine.attach(voice.reverb)
        engine.connect(voice.player, to: voice.varispeed, format: format)
        engine.connect(voice.varispeed, to: voice.delay, format: format)
        engine.connect(voice.delay, to: voice.reverb, format: format)
        engine.connect(voice.reverb, to: engine.mainMixerNode, format: format)
        voices[voice.id] = voice
    }

    /// `.preload` keeps small payloads in memory for a quick first play. The read happens on
    /// `loadQueue`, so a burst of preloads never stalls a frame.
    private func preload(path: String) {
        guard preloaded[path] == nil, !preloading.contains(path) else { return }
        preloading.insert(path)
        let archive = self.archive
        let generation = preloadGeneration
        loadQueue.async { [weak self] in
            let data = DieselAudioManager.preloadData(path: path, archive: archive)
            DispatchQueue.main.async {
                guard let self, self.preloadGeneration == generation else { return }  // purged meanwhile
                self.preloading.remove(path)
                if let data { self.preloaded[path] = data }
            }
        }
    }

    private static func preloadData(path: String, archive: DSLArchive) -> Data? {
        let limit = 4 << 20
        guard let entry = archive.entry(forPath: path), entry.length < UInt64(limit),
              let data = archive.data(for: entry), data.count < limit else { return nil }
        return data
    }

    private func load(id: UInt32, path: String) {
        unload(id: id)
        // Defer decoding and AVAudioNode attachment until play/seek so bulk boot preloads
        // (e.g. dozens of full-length BGMs) never stall the main thread or waste memory.
        pendingPaths[id] = path
    }

    private func unload(id: UInt32) {
        pendingPaths.removeValue(forKey: id)
        loading.removeValue(forKey: id)  // cancels a background open and its queued commands
        failedPlays.remove(id)
        guard let voice = voices.removeValue(forKey: id) else { return }
        voice.generation += 1
        voice.player.stop()
        for node in [voice.player, voice.varispeed, voice.delay, voice.reverb] as [AVAudioNode] {
            engine.detach(node)
        }
    }

    private func play(id: UInt32) {
        guard let voice = voices[id] else {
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
        voice.loopSettings = nil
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

    private func report(_ voice: Voice, to dsl: DSLEngine) {
        let rate = voice.format.sampleRate
        let total = Double(voice.totalFrames) / rate * 1000
        let position = Double(voice.positionFrames) / rate * 1000
        dsl.reportMedia(voice.id, movie: false, playing: voice.playing && !voice.paused && !suspended, finished: voice.finished,
                        positionMs: position, durationMs: total, amplitude: voice.amplitude,
                        pulse: voice.amplitude > 0.05 ? 1 : 0)
        voice.finished = false
    }

    /// Applies DieselCore's resolved state and reports playback back to it.
    func update(engine dsl: DSLEngine) {
        reportTarget = dsl
        var count = 0
        var shouldStart = false
        if let states = dsl.mediaStates(withCount: &count) {
            for i in 0..<count {
                let state = states[i]
                guard state.movie == 0, let voice = voices[state.id] else { continue }
                voice.loop = state.loop != 0
                if case .vorbis(let decoder) = voice.source {
                    let settings = (state.playCount, state.loopStartMs, state.loopEndMs)
                    if voice.loopSettings == nil || voice.loopSettings! != settings {
                        decoder.setLoop(count: settings.0, startMs: settings.1, endMs: settings.2)
                        voice.loopSettings = settings
                    }
                }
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
        if shouldStart {
            reclaimSession(force: false)  // rate-limited retry while an interruption never ended
            resumePlayback()
        }
        for voice in voices.values where voice.playing || voice.finished {
            report(voice, to: dsl)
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
        gate.enterBackground()
        suspendPlayback()
    }

    func resumeAll() {
        gate.enterForeground()
        reclaimSession(force: true)
        resumePlayback()
    }

    func purgePreloads() {
        preloadGeneration &+= 1  // reads still in flight are discarded
        preloading.removeAll()
        preloaded.removeAll()
    }

    func shutdown() {
        gate.userResumed()
        warmGeneration &+= 1  // a pending prewarm() must not restart the engine
        purgePreloads()
        pendingPaths.removeAll()
        loading.removeAll()
        failedPlays.removeAll()
        for id in Array(voices.keys) { unload(id: id) }
        engine.stop()
        engineReady = false
    }
}
