import XCTest
@testable import DieselAppLogic

final class DieselAudioGateTests: XCTestCase {
    /// Another app takes the audio while the game is away and iOS never sends `.ended`: coming
    /// back must reclaim the session instead of staying silent for good.
    func testInterruptionWithoutEndIsReclaimedOnReturn() {
        var gate = DieselAudioGate()
        gate.enterBackground()
        gate.interruptionBegan()
        XCTAssertNil(gate.reclaimToken(now: 10, force: true), "never while in the background")
        gate.enterForeground()
        XCTAssertTrue(gate.suspended, "still interrupted until the session is active again")
        guard let token = gate.reclaimToken(now: 11, force: true) else { return XCTFail("no reclaim on return") }
        XCTAssertTrue(gate.reclaimFinished(token: token, activated: true))
        XCTAssertFalse(gate.interrupted)
        XCTAssertFalse(gate.suspended)
    }

    /// A phone call still holds the audio: activation fails, the interruption stays, and the
    /// per-frame retry waits `reclaimInterval` before trying again.
    func testFailedActivationKeepsInterruptionAndRetriesAtInterval() {
        var gate = DieselAudioGate()
        gate.interruptionBegan()
        guard let first = gate.reclaimToken(now: 100, force: false) else { return XCTFail("first retry") }
        XCTAssertNil(gate.reclaimToken(now: 100.1, force: true), "one attempt at a time")
        XCTAssertFalse(gate.reclaimFinished(token: first, activated: false))
        XCTAssertTrue(gate.interrupted)
        XCTAssertNil(gate.reclaimToken(now: 100 + DieselAudioGate.reclaimInterval / 2, force: false))
        XCTAssertNotNil(gate.reclaimToken(now: 100 + DieselAudioGate.reclaimInterval, force: false))
    }

    /// Player actions and foreground returns skip the rate limit.
    func testForcedReclaimSkipsInterval() {
        var gate = DieselAudioGate()
        gate.interruptionBegan()
        guard let first = gate.reclaimToken(now: 5, force: false) else { return XCTFail("first retry") }
        _ = gate.reclaimFinished(token: first, activated: false)
        XCTAssertNotNil(gate.reclaimToken(now: 5.01, force: true))
    }

    /// A newer interruption that begins while an activation is in flight is not cleared by it.
    func testNewerInterruptionSurvivesRacingActivation() {
        var gate = DieselAudioGate()
        gate.interruptionBegan()
        guard let token = gate.reclaimToken(now: 1, force: true) else { return XCTFail("reclaim") }
        gate.interruptionBegan()
        XCTAssertFalse(gate.reclaimFinished(token: token, activated: true))
        XCTAssertTrue(gate.interrupted)
    }

    /// Going back to the background before the activation returns leaves it for the next return.
    func testActivationFinishingInBackgroundDoesNotResume() {
        var gate = DieselAudioGate()
        gate.interruptionBegan()
        guard let token = gate.reclaimToken(now: 1, force: true) else { return XCTFail("reclaim") }
        gate.enterBackground()
        XCTAssertFalse(gate.reclaimFinished(token: token, activated: true))
        XCTAssertTrue(gate.interrupted)
        gate.enterForeground()
        XCTAssertNotNil(gate.reclaimToken(now: 2, force: true))
    }

    /// No interruption flagged: nothing to reclaim; a normal `.ended` clears it directly.
    func testNoReclaimWithoutInterruptionAndEndedClears() {
        var gate = DieselAudioGate()
        XCTAssertNil(gate.reclaimToken(now: 0, force: true))
        gate.interruptionBegan()
        gate.interruptionEnded()
        XCTAssertFalse(gate.suspended)
        XCTAssertNil(gate.reclaimToken(now: 1, force: true))
    }

    /// Waiting for "Reanudar audio" is a separate state that only the player (or a shutdown) clears.
    func testAwaitingUserClearedByPlayerOnly() {
        var gate = DieselAudioGate()
        gate.waitForUser()
        gate.enterBackground()
        gate.enterForeground()
        XCTAssertTrue(gate.suspended)
        gate.userResumed()
        XCTAssertFalse(gate.suspended)
    }

    /// A transient engine start failure enters the rate-limited retry path without locking into awaitingUser.
    func testTransientStartFailureRetriesWithoutAwaitingUser() {
        var gate = DieselAudioGate()
        gate.transientStartFailed()
        XCTAssertTrue(gate.suspended)
        XCTAssertFalse(gate.awaitingUser)
        guard let token = gate.reclaimToken(now: 10, force: false) else { return XCTFail("expected reclaim token") }
        XCTAssertTrue(gate.reclaimFinished(token: token, activated: true))
        XCTAssertFalse(gate.suspended)
        XCTAssertFalse(gate.awaitingUser)
    }

    /// Lip-sync pulse maps normalized RMS amplitude (0..1) to 16-bit PCM scale (0..32767).
    func testPulseLevelScaling() {
        XCTAssertEqual(DieselAudioGate.pulseLevel(forAmplitude: 0), 0)
        XCTAssertEqual(DieselAudioGate.pulseLevel(forAmplitude: -0.5), 0)
        XCTAssertEqual(DieselAudioGate.pulseLevel(forAmplitude: .nan), 0)
        XCTAssertEqual(DieselAudioGate.pulseLevel(forAmplitude: 1.0), 32767.0, accuracy: 0.01)
        XCTAssertEqual(DieselAudioGate.pulseLevel(forAmplitude: 2.0), 32767.0, accuracy: 0.01)
        XCTAssertGreaterThan(DieselAudioGate.pulseLevel(forAmplitude: 0.1), 3000.0)
        XCTAssertGreaterThan(DieselAudioGate.pulseLevel(forAmplitude: 0.02), 600.0)
    }
}
