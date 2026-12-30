import XCTest
import Foundation
@testable import LanClipboardCore

final class StateMachineTests: XCTestCase {
    func testLanGateFailFastAndHysteresisAndExpiry() {
        var gate = LanGateStateMachine(awayThreshold: 4, inLanThreshold: 2, defaultOverrideMinutes: 120, maxOverrideMinutes: 480)
        // Needs 2 in_lan samples to enter LAN
        _ = gate.ingestSample(isTrustedLan: true, nowSec: 0)
        XCTAssertEqual(gate.stableLan, .away)
        XCTAssertFalse(gate.canSendClipboard(nowSec: 0))

        _ = gate.ingestSample(isTrustedLan: true, nowSec: 5)
        XCTAssertEqual(gate.stableLan, .inLan)
        XCTAssertTrue(gate.canSendClipboard(nowSec: 5))

        // First away sample FREEZES outbound immediately, while tunnel stays up during hysteresis
        let r1 = gate.ingestSample(isTrustedLan: false, nowSec: 10)
        XCTAssertEqual(gate.stableLan, .inLan)
        XCTAssertFalse(gate.canSendClipboard(nowSec: 10))
        XCTAssertFalse(r1.tearDownTunnel)

        _ = gate.ingestSample(isTrustedLan: false, nowSec: 15)
        _ = gate.ingestSample(isTrustedLan: false, nowSec: 20)
        XCTAssertEqual(gate.stableLan, .inLan)
        let r4 = gate.ingestSample(isTrustedLan: false, nowSec: 25)
        XCTAssertEqual(gate.stableLan, .away)
        XCTAssertTrue(r4.tearDownTunnel)

        // allow-remote on 1 keeps tunnel up until deadline
        let pol = gate.setRemoteOverride(minutes: 1, nowSec: 30)
        XCTAssertEqual(pol.mode, .remoteOverride)
        XCTAssertTrue(gate.wantTunnel(nowSec: 89))
        let exp = gate.evaluateExpiry(nowSec: 91)
        XCTAssertTrue(exp.didExpire)
        XCTAssertFalse(exp.switchToLanMode)
        XCTAssertFalse(gate.wantTunnel(nowSec: 91))
    }

    func testAllowRemoteExpiresInLanSwitchesModeWithoutTearDown() {
        var gate = LanGateStateMachine()
        _ = gate.ingestSample(isTrustedLan: true, nowSec: 0)
        _ = gate.ingestSample(isTrustedLan: true, nowSec: 5)
        _ = gate.setRemoteOverride(minutes: 1, nowSec: 10)
        let exp = gate.evaluateExpiry(nowSec: 71)
        XCTAssertTrue(exp.didExpire)
        XCTAssertTrue(exp.switchToLanMode)
        XCTAssertTrue(gate.wantTunnel(nowSec: 71))
    }

    func testPauseCoordinatorMultiHolderAndResumeHandshake() {
        var pc = PauseCoordinator()
        let t1 = pc.addToken("cli-1", ttlSec: 60, nowSec: 0)
        XCTAssertTrue(t1.enteredPause)
        XCTAssertEqual(t1.pauseGen, 1)

        // Task lock held + dirty flag present
        _ = pc.updateExternalGuards(lockHeld: true, dirtyPresent: true, nowSec: 5)
        // Releasing CLI token MUST NOT release lock/dirty
        let rem1 = pc.removeToken("cli-1", nowSec: 6)
        XCTAssertTrue(rem1.stillPaused)

        // Releasing lock MUST NOT release dirty flag
        let rem2 = pc.updateExternalGuards(lockHeld: false, dirtyPresent: true, nowSec: 7)
        XCTAssertFalse(rem2.readyToResume)
        XCTAssertTrue(pc.isPaused)

        // Clearing dirty flag finally triggers RESUME proposal
        let rem3 = pc.updateExternalGuards(lockHeld: false, dirtyPresent: false, nowSec: 8)
        XCTAssertTrue(rem3.readyToResume)
        let prop = pc.beginResumeHandshake(currentSessionGen: 5)!
        XCTAssertEqual(prop.currentSessionGen, 5)
        XCTAssertEqual(prop.nextSessionGen, 6)

        // Re-pause mid-handshake aborts switch and bumps pauseGen!
        let midPause = pc.updateExternalGuards(lockHeld: true, dirtyPresent: false, nowSec: 9)
        XCTAssertTrue(midPause.enteredPause)
        XCTAssertNil(pc.completeResumeHandshake(ackSessionGen: 5, ackNextSessionGen: 6))

        // Unlock again and complete handshake cleanly
        let ready2 = pc.updateExternalGuards(lockHeld: false, dirtyPresent: false, nowSec: 10)
        XCTAssertTrue(ready2.readyToResume)
        let prop2 = pc.beginResumeHandshake(currentSessionGen: 5)!
        XCTAssertEqual(pc.completeResumeHandshake(ackSessionGen: prop2.currentSessionGen, ackNextSessionGen: prop2.nextSessionGen), 6)
    }

    func testLoopGuardAndConcurrencyArbiter() {
        let lg = LoopGuard(windowSeconds: 5.0)
        lg.switchSessionGen(1)
        XCTAssertTrue(lg.shouldAcceptIncoming(sessionGen: 1, origin: "responder", seq: 1, fingerprint: "h1", nowSec: 0))
        // Stale gen & duplicate rejected
        XCTAssertFalse(lg.shouldAcceptIncoming(sessionGen: 0, origin: "responder", seq: 2, fingerprint: "h2", nowSec: 0))
        XCTAssertFalse(lg.shouldAcceptIncoming(sessionGen: 1, origin: "responder", seq: 1, fingerprint: "h1", nowSec: 0))
        // Within 5s local resend of same fingerprint blocked
        XCTAssertFalse(lg.shouldSendLocal(fingerprint: "h1", nowSec: 4.0))
        // After 5s allowed
        XCTAssertTrue(lg.shouldSendLocal(fingerprint: "h1", nowSec: 5.1))
        // Session switch clears idempotency keys
        lg.switchSessionGen(2)
        XCTAssertTrue(lg.shouldAcceptIncoming(sessionGen: 2, origin: "responder", seq: 1, fingerprint: "h1", nowSec: 6.0))

        XCTAssertTrue(ConcurrencyArbiter.shouldAcceptIncomingOverLocalChange(localRole: .initiator, incomingOrigin: "responder"))
        XCTAssertFalse(ConcurrencyArbiter.shouldAcceptIncomingOverLocalChange(localRole: .responder, incomingOrigin: "initiator"))
    }
}
