import Foundation

public enum StableLanState: String, Equatable, Sendable {
    case inLan = "in_lan"
    case away
}

/// Level-triggered LAN gate + fail-fast outbound freeze + hysteresis + `allow-remote` override.
public struct LanGateStateMachine: Equatable, Sendable {
    public private(set) var stableLan: StableLanState = .away
    public private(set) var awayStreak: Int = 0
    public private(set) var inLanStreak: Int = 0
    public private(set) var remoteOverrideActive: Bool = false
    public private(set) var overrideDeadlineSec: Double? = nil
    public private(set) var lastSampleInLan: Bool = false

    public let awayThreshold: Int
    public let inLanThreshold: Int
    public let defaultOverrideMinutes: Int
    public let maxOverrideMinutes: Int

    public init(
        awayThreshold: Int = 4,
        inLanThreshold: Int = 2,
        defaultOverrideMinutes: Int = 120,
        maxOverrideMinutes: Int = 480
    ) {
        self.awayThreshold = awayThreshold
        self.inLanThreshold = inLanThreshold
        self.defaultOverrideMinutes = defaultOverrideMinutes
        self.maxOverrideMinutes = maxOverrideMinutes
    }

    public mutating func ingestSample(isTrustedLan: Bool, nowSec: Double) -> (lanChanged: Bool, resetBackoff: Bool, tearDownTunnel: Bool) {
        let prevStable = stableLan
        lastSampleInLan = isTrustedLan

        if isTrustedLan {
            awayStreak = 0
            inLanStreak += 1
            if stableLan == .away && inLanStreak >= inLanThreshold {
                stableLan = .inLan
            }
        } else {
            inLanStreak = 0
            awayStreak += 1
            if stableLan == .inLan && awayStreak >= awayThreshold {
                stableLan = .away
            }
        }

        let lanChanged = (prevStable != stableLan)
        let resetBackoff = (prevStable == .away && stableLan == .inLan)
        let want = wantTunnel(nowSec: nowSec)
        return (lanChanged, resetBackoff, !want)
    }

    public mutating func setRemoteOverride(minutes: Int?, nowSec: Double) -> (mode: PolicyMode, remainingSec: Int) {
        let rawMin = minutes ?? defaultOverrideMinutes
        let clampedMin = max(1, min(rawMin, maxOverrideMinutes))
        remoteOverrideActive = true
        overrideDeadlineSec = nowSec + Double(clampedMin * 60)
        return (.remoteOverride, clampedMin * 60)
    }

    public mutating func clearRemoteOverride() -> (mode: PolicyMode, remainingSec: Int) {
        remoteOverrideActive = false
        overrideDeadlineSec = nil
        return (.lan, 0)
    }

    /// Evaluates deadline expiry.
    /// Returns `(didExpire, switchToLanMode)` where `switchToLanMode == true` means peer is still in LAN
    /// and should receive `POLICY_UPDATE(policy_mode="lan", 0)` without tearing down the tunnel.
    public mutating func evaluateExpiry(nowSec: Double) -> (didExpire: Bool, switchToLanMode: Bool) {
        guard remoteOverrideActive, let deadline = overrideDeadlineSec else {
            return (false, false)
        }
        if nowSec >= deadline {
            remoteOverrideActive = false
            overrideDeadlineSec = nil
            return (true, stableLan == .inLan)
        }
        return (false, false)
    }

    public func remainingOverrideSec(nowSec: Double) -> Int {
        guard remoteOverrideActive, let deadline = overrideDeadlineSec else { return 0 }
        let rem = deadline - nowSec
        return rem > 0 ? Int(ceil(rem)) : 0
    }

    public func currentPolicy(nowSec: Double) -> (mode: PolicyMode, remainingSec: Int) {
        let rem = remainingOverrideSec(nowSec: nowSec)
        if remoteOverrideActive && rem > 0 {
            return (.remoteOverride, rem)
        }
        return (.lan, 0)
    }

    /// Level-triggered tunnel decision:
    /// `want_tunnel = (stable_lan == in_lan) || (remote_override_active && now < override_deadline)`
    public func wantTunnel(nowSec: Double) -> Bool {
        if stableLan == .inLan { return true }
        if remoteOverrideActive, let deadline = overrideDeadlineSec, nowSec < deadline {
            return true
        }
        return false
    }

    /// Fail-fast outbound gate: freezes outbound immediately on the FIRST away sample (`awayStreak >= 1`)
    /// unless an unexpired `remote_override` is active.
    public func canSendClipboard(nowSec: Double) -> Bool {
        if remoteOverrideActive, let deadline = overrideDeadlineSec, nowSec < deadline {
            return true
        }
        return stableLan == .inLan && awayStreak == 0 && lastSampleInLan
    }
}

public struct PauseTokenState: Equatable, Sendable {
    public let token: String
    public let deadlineSec: Double
}

public struct ResumeProposal: Equatable, Sendable {
    public let currentSessionGen: UInt64
    public let nextSessionGen: UInt64
}

/// Multi-holder pause semantics + `task-pause.lock` + `task-dirty.flag` + deadlock-free `RESUME` handshake.
public struct PauseCoordinator: Sendable {
    public private(set) var taskLockHeld: Bool = false
    public private(set) var dirtyFlagPresent: Bool = false
    public private(set) var activeTokens: [String: Double] = [:] // token -> deadlineSec
    public private(set) var pauseGen: UInt64 = 0
    public private(set) var pendingResume: ResumeProposal? = nil

    public init() {}

    public var isPaused: Bool {
        return taskLockHeld || dirtyFlagPresent || !activeTokens.isEmpty
    }

    /// True while paused or while awaiting `ACK_RESUME` and generation switch.
    public var isTrafficBlocked: Bool {
        return isPaused || pendingResume != nil
    }

    public mutating func pruneExpiredTokens(nowSec: Double) {
        activeTokens = activeTokens.filter { $0.value > nowSec }
    }

    /// Updates external lock/flag state. Returns `true` if transitioning into paused (must bump `pauseGen` and send `PAUSE`).
    public mutating func updateExternalGuards(lockHeld: Bool, dirtyPresent: Bool, nowSec: Double) -> (enteredPause: Bool, readyToResume: Bool) {
        let wasPaused = isPaused
        self.taskLockHeld = lockHeld
        self.dirtyFlagPresent = dirtyPresent
        pruneExpiredTokens(nowSec: nowSec)
        let nowPaused = isPaused

        if !wasPaused && nowPaused {
            pauseGen &+= 1
            pendingResume = nil
            return (true, false)
        }
        if nowPaused && pendingResume != nil {
            // Re-paused during RESUME handshake: abort switch and bump pauseGen!
            pauseGen &+= 1
            pendingResume = nil
            return (true, false)
        }
        if wasPaused && !nowPaused && pendingResume == nil {
            return (false, true)
        }
        return (false, false)
    }

    public mutating func addToken(_ token: String, ttlSec: Double, nowSec: Double) -> (enteredPause: Bool, pauseGen: UInt64) {
        let wasPaused = isPaused
        activeTokens[token] = nowSec + max(1.0, ttlSec)
        let abortedResume = (pendingResume != nil)
        if !wasPaused || abortedResume {
            pauseGen &+= 1
            pendingResume = nil
            return (true, pauseGen)
        }
        return (false, pauseGen)
    }

    /// Removes only the specified token (or all tokens if nil); NEVER clears `task-pause.lock` or `task-dirty.flag`.
    public mutating func removeToken(_ token: String?, nowSec: Double) -> (stillPaused: Bool, readyToResume: Bool) {
        if let token {
            activeTokens.removeValue(forKey: token)
        } else {
            activeTokens.removeAll()
        }
        pruneExpiredTokens(nowSec: nowSec)
        let still = isPaused
        return (still, !still && pendingResume == nil)
    }

    public mutating func beginResumeHandshake(currentSessionGen: UInt64) -> ResumeProposal? {
        guard !isPaused else { return nil }
        let prop = ResumeProposal(currentSessionGen: currentSessionGen, nextSessionGen: currentSessionGen &+ 1)
        pendingResume = prop
        return prop
    }

    /// Completes handshake only if no new pause occurred and ACK matches both current & next generation.
    public mutating func completeResumeHandshake(ackSessionGen: UInt64, ackNextSessionGen: UInt64) -> UInt64? {
        guard !isPaused, let prop = pendingResume else { return nil }
        guard ackSessionGen == prop.currentSessionGen, ackNextSessionGen == prop.nextSessionGen else {
            return nil
        }
        pendingResume = nil
        return prop.nextSessionGen
    }

    public mutating func cancelResumeHandshake() {
        pendingResume = nil
    }
}

public struct DedupKey: Hashable, Sendable {
    public let sessionGen: UInt64
    public let origin: String
    public let seq: UInt64
}

/// Idempotency cache `(session_gen, origin, seq)` + 5s monotonic canonical fingerprint window.
public final class LoopGuard: @unchecked Sendable {
    public let windowSeconds: Double
    private var currentSessionGen: UInt64 = 0
    private var seenKeys: Set<DedupKey> = []
    private var recentFingerprints: [String: Double] = [:] // sha256 -> expiry monotonic sec
    private let lock = NSLock()

    public init(windowSeconds: Double = 5.0) {
        self.windowSeconds = windowSeconds
    }

    public func switchSessionGen(_ newGen: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        if newGen != currentSessionGen {
            currentSessionGen = newGen
            seenKeys.removeAll()
        }
    }

    public func shouldAcceptIncoming(sessionGen: UInt64, origin: String, seq: UInt64, fingerprint: String, nowSec: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(nowSec: nowSec)
        if sessionGen != currentSessionGen { return false }
        let key = DedupKey(sessionGen: sessionGen, origin: origin, seq: seq)
        if seenKeys.contains(key) { return false }
        seenKeys.insert(key)
        recentFingerprints[fingerprint] = nowSec + windowSeconds
        return true
    }

    public func shouldSendLocal(fingerprint: String, nowSec: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(nowSec: nowSec)
        if let exp = recentFingerprints[fingerprint], nowSec < exp {
            return false
        }
        recentFingerprints[fingerprint] = nowSec + windowSeconds
        return true
    }

    public func recordLocalApplied(fingerprint: String, nowSec: Double) {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(nowSec: nowSec)
        recentFingerprints[fingerprint] = nowSec + windowSeconds
    }

    private func pruneLocked(nowSec: Double) {
        recentFingerprints = recentFingerprints.filter { $0.value > nowSec }
    }
}

public enum ConcurrencyArbiter {
    /// Deterministic tie-break when local copy occurred before `CLIP_BEGIN` finished: `responder` wins over `initiator`.
    public static func shouldAcceptIncomingOverLocalChange(localRole: DeviceRole, incomingOrigin: String) -> Bool {
        if incomingOrigin == "responder" && localRole == .initiator {
            return true
        }
        return false
    }
}

public enum ReconnectBackoff {
    public static let scheduleSeconds: [Double] = [2.0, 5.0, 15.0, 60.0]

    public static func delay(attempt: Int) -> Double {
        let idx = max(0, min(attempt, scheduleSeconds.count - 1))
        return scheduleSeconds[idx]
    }
}

public enum MonotonicTime {
    public static func nowSeconds() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }
}
