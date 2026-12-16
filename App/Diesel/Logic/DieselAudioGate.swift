import Foundation

/// When Diesel audio may play. Kept apart from AVFoundation so the rules can be tested without
/// audio hardware (Swift package target `DieselAppLogic`); `DieselAudioManager` owns one.
///
/// iOS does not promise an interruption `.ended` for every `.began` (Apple's AVAudioSession
/// documentation says so). When the player switches to an app that plays sound and then comes
/// back, the `.ended` can be missing, and an interruption that only `.ended` clears would leave
/// the game silent for good. So the session is also reclaimed directly:
/// * when the app returns to the foreground or becomes active,
/// * when the player asks for sound ("Reanudar audio", or turning "Silencio" off),
/// * at most every `reclaimInterval` seconds while a sound is waiting to play.
/// If another app still holds the audio (a phone call), activation fails and the interruption
/// stays in force until its `.ended` or the next attempt.
public struct DieselAudioGate {
    public static let reclaimInterval: Double = 1.5

    public private(set) var inBackground = false
    public private(set) var interrupted = false
    /// Waiting for "Reanudar audio": headphones were unplugged, or an interruption ended without
    /// permission to resume while a sound was playing.
    public private(set) var awaitingUser = false
    /// Bumped by every interruption `.began`, so an activation that raced with a newer
    /// interruption does not clear it.
    private var serial = 0
    private var reclaimInFlight = false
    private var lastReclaim = -Double.infinity

    public init() {}

    public var suspended: Bool { inBackground || interrupted || awaitingUser }

    public mutating func enterBackground() {
        inBackground = true
    }

    public mutating func enterForeground() {
        inBackground = false
    }

    public mutating func interruptionBegan() {
        interrupted = true
        serial &+= 1
    }

    public mutating func interruptionEnded() {
        interrupted = false
    }

    /// Transient audio engine start failure (e.g. sample rate unavailable mid-route change):
    /// schedules the same rate-limited session reclaim without requiring manual user resume.
    public mutating func transientStartFailed() {
        interrupted = true
        serial &+= 1
    }

    public mutating func waitForUser() {
        awaitingUser = true
    }

    /// Converts normalized RMS amplitude (0..1) into 16-bit PCM scale (0..32767) expected by lip-sync scripts.
    public static func pulseLevel(forAmplitude amplitude: Float) -> Float {
        guard amplitude.isFinite, amplitude > 0 else { return 0 }
        return min(1, amplitude) * 32767.0
    }

    /// "Reanudar audio", "Silencio" turned off, or a session shutdown.
    public mutating func userResumed() {
        awaitingUser = false
    }

    /// A token when the audio session should be reactivated now: only while an interruption is
    /// flagged, in the foreground and with no attempt in flight. `force` (foreground return, app
    /// active, player action) skips the rate limit that applies to the per-frame retry.
    public mutating func reclaimToken(now: Double, force: Bool) -> Int? {
        guard interrupted, !inBackground, !reclaimInFlight else { return nil }
        guard force || now - lastReclaim >= Self.reclaimInterval else { return nil }
        reclaimInFlight = true
        lastReclaim = now
        return serial
    }

    /// The activation attempt for `token` finished. True when playback should resume: activation
    /// worked, no newer interruption began meanwhile and the app is still in the foreground.
    public mutating func reclaimFinished(token: Int, activated: Bool) -> Bool {
        reclaimInFlight = false
        guard activated, token == serial, interrupted, !inBackground else { return false }
        interrupted = false
        return true
    }
}
