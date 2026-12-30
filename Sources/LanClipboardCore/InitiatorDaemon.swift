import Foundation
import AppKit
import Darwin

public final class InitiatorDaemon: @unchecked Sendable {
    public let config: AppConfig
    public let log: StructuredLog
    private let supportDir: String
    private let daemonLock: DaemonLock
    private let ctrlSocketPath: String
    private let taskLockPath: String
    private let dirtyFlagPath: String
    private let staging: IncomingStagingManager

    private let stateQueue = DispatchQueue(label: "dev.mac-lan-clipboard.initiator.state")
    private var lanGate: LanGateStateMachine
    private var pauseCoord = PauseCoordinator()
    private var sessionGen: UInt64 = 1
    private var policySeq: UInt64 = 0
    private var reconnectAttempt: Int = 0
    private var nextReconnectSec: Double = 0
    private var screenSharingPaused = false
    private var screenSharingClearSince: Double? = nil
    private var systemSleeping = false
    private var lastObservedChangeCount: Int = 0

    private var activeSSH: ManagedProcess? = nil
    private var activeSession: ClipboardSessionHandler? = nil
    private var ctrlListenFD: Int32 = -1
    private var ctrlSource: DispatchSourceRead? = nil
    private var pollTimer: DispatchSourceTimer? = nil
    private var lockMonitorTimer: DispatchSourceTimer? = nil
    private var probeTimer: DispatchSourceTimer? = nil
    private var heartbeatTimer: DispatchSourceTimer? = nil
    private var cleanupTimer: DispatchSourceTimer? = nil
    private var overrideExpiryTimer: DispatchSourceTimer? = nil
    private var sessionInactive = false

    private var pendingPauseWaiters: [(pauseGen: UInt64, sem: DispatchSemaphore)] = []
    private var pendingResumeWaiter: (nextGen: UInt64, sem: DispatchSemaphore)? = nil
    private var pendingPolicyWaiters: [UInt64: DispatchSemaphore] = [:]

    public init(config: AppConfig, log: StructuredLog) {
        self.config = config
        self.log = log
        self.supportDir = config.resolvedSupportDir()
        self.daemonLock = DaemonLock(path: (supportDir as NSString).appendingPathComponent("daemon.lock"))
        self.ctrlSocketPath = (supportDir as NSString).appendingPathComponent("initiator-ctrl.sock")
        self.taskLockPath = (supportDir as NSString).appendingPathComponent("task-pause.lock")
        self.dirtyFlagPath = (supportDir as NSString).appendingPathComponent("task-dirty.flag")
        self.lanGate = LanGateStateMachine(
            defaultOverrideMinutes: config.allowRemoteDefaultMin,
            maxOverrideMinutes: config.allowRemoteMaxMin
        )
        self.staging = IncomingStagingManager(
            rootDir: config.resolvedDownloadsDir(),
            maxDirBytes: config.maxDirBytes,
            minFreeDiskBytes: config.minFreeDiskBytes,
            referencedPathsProvider: { PasteboardEngine.currentReferencedFilePaths() }
        )
    }

    public func run() throws -> Never {
        // Strict cold-start order:
        // 1) flock daemon.lock -> 2) bind initiator-ctrl.sock -> 3) probe task-pause.lock & task-dirty.flag
        // -> 4) sample baseline changeCount -> 5) start timers
        try SupportDirGuard.ensureSecureDir(supportDir)
        try daemonLock.acquireAndWritePID()
        log.emit(.daemonStart)

        _ = staging.cleanupOrphanIncompleteBatches(maxAgeSeconds: 0)

        ctrlListenFD = try UnixSocket.listen(path: ctrlSocketPath)
        UnixSocket.setNonBlocking(fd: ctrlListenFD)
        startControlListener()

        stateQueue.sync {
            let lockHeld = TaskPauseProbe.isTaskLockHeld(at: taskLockPath)
            let dirty = TaskPauseProbe.isDirtyFlagPresent(at: dirtyFlagPath)
            _ = pauseCoord.updateExternalGuards(lockHeld: lockHeld, dirtyPresent: dirty, nowSec: MonotonicTime.nowSeconds())
            lastObservedChangeCount = NSPasteboard.general.changeCount
            if dirty {
                StaticNotifier.notify(.taskDirtyHolding, log: log)
            }
        }

        registerWorkspaceObservers()
        startTimers()

        RunLoop.main.run()
        exit(0)
    }

    private func startControlListener() {
        let src = DispatchSource.makeReadSource(fileDescriptor: ctrlListenFD, queue: .global(qos: .userInitiated))
        src.setEventHandler { [weak self] in
            guard let self else { return }
            while true {
                let cfd = accept(self.ctrlListenFD, nil, nil)
                if cfd < 0 { break }
                _ = fcntl(cfd, F_SETFD, FD_CLOEXEC)
                guard UnixSocket.verifyPeerUID(fd: cfd) else {
                    close(cfd)
                    self.log.emit(.socketReject, reason: .uidMismatch)
                    continue
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleControlClient(fd: cfd)
                }
            }
        }
        src.resume()
        ctrlSource = src
    }

    private func handleControlClient(fd: Int32) {
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = read(fd, &buf, buf.count)
        guard n > 0, let cmdLine = String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return
        }
        let parts = cmdLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let verb = parts.first else { return }
        let reply: String

        switch verb {
        case "STATUS":
            reply = buildStatusJSON()
        case "PAUSE_REQ":
            let token = parts.count >= 2 ? parts[1] : UUID().uuidString.lowercased()
            let ttl = parts.count >= 3 ? (Double(parts[2]) ?? 3600.0) : 3600.0
            let ok = enterPauseBarrier(token: token, ttlSec: ttl)
            reply = ok ? "{\"ok\":true,\"status\":\"PAUSED\",\"token\":\"\(token)\"}" : "{\"ok\":false,\"status\":\"ERROR\"}"
        case "TASK_PAUSE_BARRIER":
            reply = enterTaskLockPauseBarrier()
        case "RESUME_REQ":
            let token = parts.count >= 2 ? parts[1] : nil
            let msg = handleResumeRequest(token: token)
            reply = msg
        case "TASK_DONE":
            stateQueue.async { [weak self] in
                self?.checkExternalGuardsAndMaybeResume()
            }
            reply = "{\"ok\":true}"
        case "CLEAR_DIRTY":
            let ok = TaskPauseProbe.clearDirtyFlag(at: dirtyFlagPath)
            if ok {
                log.emit(.dirtyCleared)
                stateQueue.async { [weak self] in
                    self?.checkExternalGuardsAndMaybeResume()
                }
            }
            reply = "{\"ok\":\(ok ? "true" : "false")}"
        case "ALLOW_REMOTE_ON":
            let mins = parts.count >= 2 ? Int(parts[1]) : nil
            reply = handleAllowRemoteOn(minutes: mins)
        case "ALLOW_REMOTE_OFF":
            reply = handleAllowRemoteOff()
        default:
            reply = "{\"ok\":false,\"error\":\"unknown_command\"}"
        }

        let out = Array((reply + "\n").utf8)
        _ = out.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    }

    private func buildStatusJSON() -> String {
        return stateQueue.sync {
            let now = MonotonicTime.nowSeconds()
            let pol = lanGate.currentPolicy(nowSec: now)
            let dict: [String: Any] = [
                "role": "initiator",
                "connected": activeSession != nil,
                "stable_lan": lanGate.stableLan.rawValue,
                "away_streak": lanGate.awayStreak,
                "policy_mode": pol.mode.rawValue,
                "remote_override_remaining_sec": pol.remainingSec,
                "paused": pauseCoord.isPaused,
                "task_lock_held": pauseCoord.taskLockHeld,
                "dirty_flag_present": pauseCoord.dirtyFlagPresent,
                "active_pause_tokens": pauseCoord.activeTokens.count,
                "session_gen": sessionGen,
                "screen_sharing_paused": screenSharingPaused,
                "system_sleeping": systemSleeping,
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: dict),
                  let str = String(data: data, encoding: .utf8) else { return "{}" }
            return str
        }
    }

    private func enterTaskLockPauseBarrier() -> String {
        guard TaskPauseProbe.isTaskLockHeld(at: taskLockPath) else {
            return "{\"ok\":false,\"status\":\"LOCK_NOT_HELD\"}"
        }
        let (pGen, session): (UInt64, ClipboardSessionHandler?) = stateQueue.sync {
            let dirty = TaskPauseProbe.isDirtyFlagPresent(at: dirtyFlagPath)
            _ = pauseCoord.updateExternalGuards(lockHeld: true, dirtyPresent: dirty, nowSec: MonotonicTime.nowSeconds())
            return (pauseCoord.pauseGen, activeSession)
        }
        log.emit(.pauseEnter, reason: .lockHeld, gen: sessionGen, seq: pGen)
        if let session {
            session.cancelAllInFlight(reason: .paused)
            let sem = DispatchSemaphore(value: 0)
            stateQueue.sync {
                pendingPauseWaiters.append((pauseGen: pGen, sem: sem))
            }
            var acked = false
            do {
                try session.conn.sendFrame(type: .pause, header: PauseHeader(session_gen: sessionGen, pause_gen: pGen))
                acked = (sem.wait(timeout: .now() + .seconds(2)) == .success)
            } catch {
                acked = false
            }
            if !acked {
                // Tear down the active bridge so the peer cannot remain unpaused while local task holds the lock.
                tearDownTunnel(reason: .timeout, notifyPeer: false)
            }
        }
        return "{\"ok\":true,\"status\":\"PAUSED\"}"
    }

    private func enterPauseBarrier(token: String, ttlSec: Double) -> Bool {
        let (pGen, session, wasPendingResume): (UInt64, ClipboardSessionHandler?, Bool) = stateQueue.sync {
            let pending = (pendingResumeWaiter != nil)
            if pending { pendingResumeWaiter = nil }
            let r = pauseCoord.addToken(token, ttlSec: ttlSec, nowSec: MonotonicTime.nowSeconds())
            return (r.pauseGen, activeSession, pending)
        }
        log.emit(.pauseEnter, gen: sessionGen, seq: pGen)
        if wasPendingResume {
            // Re-pause during RESUME handshake closes and rebuilds tunnel so generations cannot diverge.
            tearDownTunnel(reason: .paused, notifyPeer: false)
            return true
        }
        guard let session else { return true }
        session.cancelAllInFlight(reason: .paused)
        let sem = DispatchSemaphore(value: 0)
        stateQueue.sync {
            pendingPauseWaiters.append((pauseGen: pGen, sem: sem))
        }
        var acked = false
        do {
            try session.conn.sendFrame(type: .pause, header: PauseHeader(session_gen: sessionGen, pause_gen: pGen))
            acked = (sem.wait(timeout: .now() + .seconds(2)) == .success)
        } catch {
            acked = false
        }
        if !acked {
            tearDownTunnel(reason: .timeout, notifyPeer: false)
        }
        return true
    }

    private func handleResumeRequest(token: String?) -> String {
        let res = stateQueue.sync { () -> (stillPaused: Bool, readyToResume: Bool) in
            pauseCoord.removeToken(token, nowSec: MonotonicTime.nowSeconds())
        }
        if res.stillPaused {
            return "{\"ok\":true,\"status\":\"STILL_PAUSED\"}"
        }
        if res.readyToResume {
            // Dispatch handshake off `stateQueue` to avoid self-deadlock.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.performResumeHandshake()
            }
        }
        return "{\"ok\":true,\"status\":\"RESUMING\"}"
    }

    private func handleAllowRemoteOn(minutes: Int?) -> String {
        // Do not activate remote_override in `lanGate` until `ACK_POLICY` matches.
        let rawMin = minutes ?? config.allowRemoteDefaultMin
        let clampedMin = max(1, min(rawMin, config.allowRemoteMaxMin))
        let remSec = clampedMin * 60
        let (session, curGen, seq) = stateQueue.sync { () -> (ClipboardSessionHandler?, UInt64, UInt64) in
            policySeq &+= 1
            return (activeSession, sessionGen, policySeq)
        }
        if let session {
            let sem = DispatchSemaphore(value: 0)
            stateQueue.sync { pendingPolicyWaiters[seq] = sem }
            do {
                try session.conn.sendFrame(type: .policyUpdate, header: PolicyUpdateHeader(
                    session_gen: curGen,
                    policy_seq: seq,
                    policy_mode: .remoteOverride,
                    remote_override_remaining_sec: remSec
                ), timeoutSeconds: 2.0)
            } catch {
                _ = stateQueue.sync { pendingPolicyWaiters.removeValue(forKey: seq) }
                return "{\"ok\":false,\"reason\":\"policy_unacked\"}"
            }
            let waited = sem.wait(timeout: .now() + .seconds(2))
            _ = stateQueue.sync { pendingPolicyWaiters.removeValue(forKey: seq) }
            if waited == .timedOut {
                // Close connection so responder cannot stay authorized while initiator refused
                tearDownTunnel(reason: .policyUnacked, notifyPeer: false)
                log.emit(.policyUpdate, reason: .policyUnacked, gen: curGen, seq: seq)
                return "{\"ok\":false,\"reason\":\"policy_unacked\"}"
            }
        }
        let applyNow = MonotonicTime.nowSeconds()
        let applied = stateQueue.sync { () -> Bool in
            // Reject stale `on` responses superseded by a newer `off`/`on` or generation change.
            guard self.policySeq == seq && (session == nil || self.sessionGen == curGen) else {
                return false
            }
            _ = lanGate.setRemoteOverride(minutes: clampedMin, nowSec: applyNow)
            scheduleOverrideExpiryTimerLocked(remainingSec: Double(remSec))
            return true
        }
        guard applied else {
            return "{\"ok\":false,\"reason\":\"superseded\"}"
        }
        if session == nil {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.runLanProbeAndTunnelTick()
            }
        }
        log.emit(.policyUpdate, gen: curGen, seq: seq)
        return "{\"ok\":true,\"policy_mode\":\"remote_override\",\"remaining_sec\":\(remSec)}"
    }

    private func handleAllowRemoteOff() -> String {
        let (session, curGen, seq, shouldTearDown) = stateQueue.sync { () -> (ClipboardSessionHandler?, UInt64, UInt64, Bool) in
            _ = lanGate.clearRemoteOverride()
            overrideExpiryTimer?.cancel()
            overrideExpiryTimer = nil
            policySeq &+= 1
            return (activeSession, sessionGen, policySeq, !lanGate.wantTunnel(nowSec: MonotonicTime.nowSeconds()))
        }
        // Wait for ACK_POLICY on revocation; close connection on timeout or failure.
        if let session {
            let sem = DispatchSemaphore(value: 0)
            stateQueue.sync { pendingPolicyWaiters[seq] = sem }
            do {
                try session.conn.sendFrame(type: .policyUpdate, header: PolicyUpdateHeader(
                    session_gen: curGen,
                    policy_seq: seq,
                    policy_mode: .lan,
                    remote_override_remaining_sec: 0
                ), timeoutSeconds: 2.0)
                let waited = sem.wait(timeout: .now() + .seconds(2))
                _ = stateQueue.sync { pendingPolicyWaiters.removeValue(forKey: seq) }
                if waited == .timedOut {
                    tearDownTunnel(reason: .policyUnacked, notifyPeer: false)
                }
            } catch {
                _ = stateQueue.sync { pendingPolicyWaiters.removeValue(forKey: seq) }
                tearDownTunnel(reason: .policyUnacked, notifyPeer: false)
            }
        }
        if shouldTearDown {
            tearDownTunnel(reason: .remoteExpired, notifyPeer: false)
        }
        return "{\"ok\":true,\"policy_mode\":\"lan\",\"remaining_sec\":0}"
    }

    private func scheduleOverrideExpiryTimerLocked(remainingSec: Double) {
        overrideExpiryTimer?.cancel()
        overrideExpiryTimer = nil
        // Schedule switch-to-lan 2s early while still in LAN so responder does not drop the tunnel first.
        let lead = max(0.2, remainingSec - 2.0)
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        t.schedule(deadline: .now() + .milliseconds(Int(lead * 1000)))
        t.setEventHandler { [weak self] in
            self?.runLanProbeAndTunnelTick()
        }
        t.resume()
        overrideExpiryTimer = t
    }

    private func startTimers() {
        // 1) Clipboard poll timer (stops work when paused/away/sleeping)
        let pt = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        pt.schedule(deadline: .now() + .milliseconds(config.pollMs), repeating: .milliseconds(config.pollMs))
        pt.setEventHandler { [weak self] in self?.pollClipboardOnce() }
        pt.resume()
        pollTimer = pt

        // 2) Independent 500ms lock/dirty-flag monitor (runs even while clipboard polling is paused!)
        let lt = DispatchSource.makeTimerSource(queue: stateQueue)
        lt.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
        lt.setEventHandler { [weak self] in self?.checkExternalGuardsAndMaybeResume() }
        lt.resume()
        lockMonitorTimer = lt

        // 3) Tailscale LAN probe + level-triggered tunnel control (every 5s)
        let prt = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        prt.schedule(deadline: .now() + .milliseconds(200), repeating: .seconds(5))
        prt.setEventHandler { [weak self] in self?.runLanProbeAndTunnelTick() }
        prt.resume()
        probeTimer = prt

        // 4) Heartbeat PING / 15s idle disconnect / 30s chunk stall sweep (every 5s)
        let ht = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        ht.schedule(deadline: .now() + .seconds(5), repeating: .seconds(5))
        ht.setEventHandler { [weak self] in self?.heartbeatTick() }
        ht.resume()
        heartbeatTimer = ht

        // 5) Orphan staging cleanup (every 10m)
        let ct = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        ct.schedule(deadline: .now() + .seconds(600), repeating: .seconds(600))
        ct.setEventHandler { [weak self] in
            guard let self else { return }
            let n = self.staging.cleanupOrphanIncompleteBatches(maxAgeSeconds: 24 * 3600)
            if n > 0 { self.log.emit(.stagingCleanup, count: n) }
        }
        ct.resume()
        cleanupTimer = ct
    }

    private func checkExternalGuardsAndMaybeResume() {
        let now = MonotonicTime.nowSeconds()
        let lockHeld = TaskPauseProbe.isTaskLockHeld(at: taskLockPath)
        let dirty = TaskPauseProbe.isDirtyFlagPresent(at: dirtyFlagPath)
        let res = pauseCoord.updateExternalGuards(lockHeld: lockHeld, dirtyPresent: dirty, nowSec: now)
        if res.enteredPause {
            let pGen = pauseCoord.pauseGen
            let s = activeSession
            let g = sessionGen
            let wasPendingResume = (pendingResumeWaiter != nil)
            pendingResumeWaiter = nil
            log.emit(.pauseEnter, reason: dirty ? .dirtyFlag : (lockHeld ? .lockHeld : .paused), gen: g, seq: pGen)
            if wasPendingResume {
                // Re-pause during RESUME handshake closes and rebuilds tunnel so generations cannot diverge.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.tearDownTunnel(reason: .paused, notifyPeer: false)
                }
            } else if let s {
                DispatchQueue.global(qos: .userInitiated).async {
                    s.cancelAllInFlight(reason: .paused)
                    try? s.conn.sendFrame(type: .pause, header: PauseHeader(session_gen: g, pause_gen: pGen), timeoutSeconds: 1.0)
                }
            }
        } else if res.readyToResume {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.performResumeHandshake()
            }
        }
    }

    private func performResumeHandshake() {
        let (proposal, session) = stateQueue.sync { () -> (ResumeProposal?, ClipboardSessionHandler?) in
            guard !pauseCoord.isPaused else { return (nil, nil) }
            let prop = pauseCoord.beginResumeHandshake(currentSessionGen: sessionGen)
            return (prop, activeSession)
        }
        guard let proposal else { return }
        let baseline = NSPasteboard.general.changeCount
        stateQueue.sync { lastObservedChangeCount = baseline }
        session?.updateLocalBaseline(baseline)

        guard let session else {
            stateQueue.sync {
                if let next = pauseCoord.completeResumeHandshake(ackSessionGen: proposal.currentSessionGen, ackNextSessionGen: proposal.nextSessionGen) {
                    sessionGen = next
                }
            }
            return
        }

        let sem = DispatchSemaphore(value: 0)
        stateQueue.sync { pendingResumeWaiter = (nextGen: proposal.nextSessionGen, sem: sem) }
        log.emit(.resumeStart, gen: proposal.currentSessionGen, seq: proposal.nextSessionGen)
        do {
            try session.conn.sendFrame(type: .resume, header: ResumeHeader(
                session_gen: proposal.currentSessionGen,
                next_session_gen: proposal.nextSessionGen
            ), timeoutSeconds: 2.0)
            let waited = sem.wait(timeout: .now() + .seconds(2))
            if waited == .timedOut {
                stateQueue.sync {
                    pauseCoord.cancelResumeHandshake()
                    pendingResumeWaiter = nil
                }
                log.emit(.resumeAbort, reason: .timeout, gen: proposal.currentSessionGen)
                // Close and rebuild tunnel on unconfirmed RESUME so peers never diverge on session_gen.
                tearDownTunnel(reason: .timeout, notifyPeer: false)
            }
        } catch {
            stateQueue.sync {
                pauseCoord.cancelResumeHandshake()
                pendingResumeWaiter = nil
            }
            tearDownTunnel(reason: .ioError, notifyPeer: false)
        }
    }

    private func pollClipboardOnce() {
        // Probe and transition strictly inside `stateQueue`, reusing the full pause/resume flow.
        let canPoll: Bool = stateQueue.sync {
            checkExternalGuardsAndMaybeResume()
            let now = MonotonicTime.nowSeconds()
            if pauseCoord.isTrafficBlocked || systemSleeping || sessionInactive || screenSharingPaused { return false }
            if !lanGate.canSendClipboard(nowSec: now) { return false }
            return activeSession != nil
        }
        guard canPoll else { return }

        let current = NSPasteboard.general.changeCount
        let prev = stateQueue.sync { lastObservedChangeCount }
        guard current != prev else { return }

        let (c0, content) = PasteboardEngine.readStableClipboard(pb: .general, stableDelayMs: config.stableDelayMs)
        // Never advance baseline on `.changedDuringRead`.
        if case .changedDuringRead = content {
            return
        }
        stateQueue.sync {
            if c0 > lastObservedChangeCount { lastObservedChangeCount = c0 }
        }
        let session = stateQueue.sync { activeSession }
        session?.updateLocalObserved(c0)
        switch content {
        case .text, .image, .files:
            session?.sendLocalClipboard(content)
        case .skippedSensitive:
            log.emit(.clipSkip, direction: .send, reason: .sensitiveSkipped)
        default:
            break
        }
    }

    private func runLanProbeAndTunnelTick() {
        let curIP = TailscaleProbe.queryPeerCurAddrIP(peerTailscaleIP: config.peerTailscaleIP)
        let isTrusted = curIP.map { config.isTrustedLanIP($0) } ?? false
        let now = MonotonicTime.nowSeconds()

        // Screen sharing check with 3s debounce
        let ssActive = ScreenSharingDetector.isNativeScreenSharingActive()
        stateQueue.sync {
            if ssActive {
                screenSharingPaused = true
                screenSharingClearSince = nil
            } else if screenSharingPaused {
                if let since = screenSharingClearSince {
                    if now - since >= 3.0 {
                        screenSharingPaused = false
                        screenSharingClearSince = nil
                        lastObservedChangeCount = NSPasteboard.general.changeCount
                    }
                } else {
                    screenSharingClearSince = now
                }
            }
        }

        let (lanChanged, _, expired, switchToLan, wantTunnel, shouldDial) = stateQueue.sync { () -> (Bool, Bool, Bool, Bool, Bool, Bool) in
            let res = lanGate.ingestSample(isTrustedLan: isTrusted, nowSec: now)
            let exp = lanGate.evaluateExpiry(nowSec: now)
            if res.resetBackoff {
                reconnectAttempt = 0
                nextReconnectSec = 0
            }
            let want = lanGate.wantTunnel(nowSec: now)
            let dial = want && activeSession == nil && !systemSleeping && now >= nextReconnectSec
            return (res.lanChanged, res.resetBackoff, exp.didExpire, exp.switchToLanMode, want, dial)
        }

        if lanChanged {
            log.emit(.lanStateChange, reason: isTrusted ? .ok : .awayFrozen)
        }
        if expired && switchToLan {
            if let s = stateQueue.sync(execute: { activeSession }) {
                let (gen, seq) = stateQueue.sync { () -> (UInt64, UInt64) in
                    policySeq &+= 1
                    return (sessionGen, policySeq)
                }
                try? s.conn.sendFrame(type: .policyUpdate, header: PolicyUpdateHeader(session_gen: gen, policy_seq: seq, policy_mode: .lan, remote_override_remaining_sec: 0))
            }
        }
        if expired && !switchToLan {
            StaticNotifier.notify(.remoteOverrideExpired, log: log)
        }

        if !wantTunnel {
            tearDownTunnel(reason: expired ? .remoteExpired : .awayFrozen)
            return
        }
        if shouldDial {
            startSSHTunnel()
        }
    }

    private func startSSHTunnel() {
        let args = SSHCommandBuilder.arguments(for: config)
        do {
            let proc = try SubprocessLauncher.spawn(
                executable: "/usr/bin/ssh",
                arguments: args,
                pipeStdin: true,
                pipeStdout: true,
                pipeStderr: true
            )
            guard let inFD = proc.stdinFD, let outFD = proc.stdoutFD else {
                proc.terminateProcessGroup(graceSeconds: 1.0)
                scheduleReconnect()
                return
            }
            if let errFD = proc.stderrFD {
                drainStderrAsync(fd: errFD)
            }

            let conn = FrameConnection(readFD: outFD, writeFD: inFD, ownsFDs: true)
            let session = ClipboardSessionHandler(role: .initiator, config: config, log: log, staging: staging, conn: conn)
            let (gen, pol) = stateQueue.sync { () -> (UInt64, (mode: PolicyMode, remainingSec: Int)) in
                sessionGen &+= 1
                activeSSH = proc
                activeSession = session
                session.setSessionGen(sessionGen)
                return (sessionGen, lanGate.currentPolicy(nowSec: MonotonicTime.nowSeconds()))
            }

            session.canOperateClipboard = { [weak self] in
                guard let self else { return false }
                return self.stateQueue.sync {
                    !self.systemSleeping && !self.sessionInactive && !self.screenSharingPaused && self.lanGate.canSendClipboard(nowSec: MonotonicTime.nowSeconds())
                }
            }
            session.isPaused = { [weak self] in
                guard let self else { return true }
                return self.stateQueue.sync { self.pauseCoord.isTrafficBlocked }
            }
            session.onPauseAckReceived = { [weak self] h in
                guard let self else { return }
                self.stateQueue.sync {
                    let matched = self.pendingPauseWaiters.filter { $0.pauseGen == h.pause_gen }
                    self.pendingPauseWaiters.removeAll { $0.pauseGen <= h.pause_gen }
                    for w in matched { w.sem.signal() }
                }
            }
            // Weak-capture `session` and apply `setSessionGen` outside `stateQueue` to avoid cycles and lock inversions.
            session.onResumeAckReceived = { [weak self, weak session] h in
                guard let self else { return }
                let nextGen: UInt64? = self.stateQueue.sync {
                    let next = self.pauseCoord.completeResumeHandshake(ackSessionGen: h.session_gen, ackNextSessionGen: h.next_session_gen)
                    if let next {
                        self.sessionGen = next
                        self.log.emit(.resumeDone, gen: next)
                    }
                    if let w = self.pendingResumeWaiter, w.nextGen == h.next_session_gen {
                        self.pendingResumeWaiter = nil
                        w.sem.signal()
                    }
                    return next
                }
                if let nextGen {
                    session?.setSessionGen(nextGen)
                }
            }
            session.onPolicyAckReceived = { [weak self] h in
                guard let self else { return }
                self.stateQueue.sync {
                    if let sem = self.pendingPolicyWaiters.removeValue(forKey: h.policy_seq) {
                        sem.signal()
                    }
                }
                self.log.emit(.policyAck, gen: h.session_gen, seq: h.policy_seq)
            }
            session.onLocalCommitted = { [weak self] claimed in
                guard let self else { return }
                self.stateQueue.sync {
                    self.lastObservedChangeCount = claimed
                }
            }

            log.emit(.tunnelStart, gen: gen)

            // Send initial HELLO (initiator is sole session_gen allocator on active bridge)
            try conn.sendFrame(type: .hello, header: HelloHeader(
                device_id: "initiator",
                session_gen: gen,
                max_text_bytes: config.maxTextBytes,
                max_image_bytes: config.maxImageBytes,
                max_file_bytes: config.maxFileBytes,
                policy_mode: pol.mode,
                remote_override_remaining_sec: pol.remainingSec
            ))

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                while !conn.isClosed {
                    do {
                        let frame = try conn.readNextFrame()
                        session.handleFrame(frame)
                    } catch {
                        break
                    }
                }
                conn.close()
                session.cancelAllInFlight(reason: .cancelled, notifyPeer: false)
                session.clearCallbacks()
                proc.terminateProcessGroup(graceSeconds: 1.0)
                self?.stateQueue.sync {
                    if self?.activeSession === session {
                        self?.activeSession = nil
                        self?.activeSSH = nil
                    }
                }
                self?.log.emit(.sessionClosed, gen: gen)
                self?.scheduleReconnect()
            }
        } catch {
            log.emit(.tunnelStop, reason: .sshExit)
            scheduleReconnect()
        }
    }

    private func drainStderrAsync(fd: Int32) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { close(fd) }
            var acc = Data()
            var buf = [UInt8](repeating: 0, count: 1024)
            while true {
                let n = read(fd, &buf, buf.count)
                if n <= 0 { break }
                let remain = 4096 - acc.count
                if remain > 0 { acc.append(contentsOf: buf[0..<min(n, remain)]) }
            }
            if !acc.isEmpty {
                let reason = SSHCommandBuilder.mapStderrReason(acc)
                self?.log.emit(.tunnelStop, reason: reason)
            }
        }
    }

    private func tearDownTunnel(reason: LogReason, notifyPeer: Bool = true) {
        let (session, proc) = stateQueue.sync { () -> (ClipboardSessionHandler?, ManagedProcess?) in
            let s = activeSession
            let p = activeSSH
            activeSession = nil
            activeSSH = nil
            return (s, p)
        }
        if session != nil || proc != nil {
            // Close and shut down the transport first so a blocked peer write never stalls teardown.
            session?.conn.close()
            session?.cancelAllInFlight(reason: reason, notifyPeer: false)
            session?.clearCallbacks()
            proc?.terminateProcessGroup(graceSeconds: 2.0)
            log.emit(.tunnelStop, reason: reason)
        }
    }

    private func scheduleReconnect() {
        stateQueue.sync {
            let d = ReconnectBackoff.delay(attempt: reconnectAttempt)
            reconnectAttempt += 1
            nextReconnectSec = MonotonicTime.nowSeconds() + d
        }
    }

    private func heartbeatTick() {
        guard let session = stateQueue.sync(execute: { activeSession }) else { return }
        if session.secondsSinceLastFrame() >= 15.0 {
            tearDownTunnel(reason: .timeout)
            return
        }
        session.checkIncomingStall(timeoutSec: 30.0)
        let gen = stateQueue.sync { sessionGen }
        try? session.conn.sendFrame(type: .ping, header: SessionOnlyHeader(session_gen: gen))
    }

    private func registerWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let markInactive: (LogReason) -> Void = { [weak self] reason in
            self?.stateQueue.sync { self?.sessionInactive = true }
            self?.activeSession?.cancelAllInFlight(reason: reason)
        }
        let markActive: () -> Void = { [weak self] in
            guard let self else { return }
            let baseline = NSPasteboard.general.changeCount
            let s = self.stateQueue.sync { () -> ClipboardSessionHandler? in
                self.sessionInactive = false
                self.lastObservedChangeCount = baseline
                return self.activeSession
            }
            s?.updateLocalBaseline(baseline)
        }
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.stateQueue.sync { self?.systemSleeping = true }
            self?.log.emit(.sleepEvent, reason: .systemSleep)
            self?.tearDownTunnel(reason: .systemSleep, notifyPeer: false)
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let baseline = NSPasteboard.general.changeCount
            self.stateQueue.sync {
                self.systemSleeping = false
                self.lastObservedChangeCount = baseline
                self.reconnectAttempt = 0
                self.nextReconnectSec = 0
            }
            self.log.emit(.sleepEvent, reason: .ok)
        }
        // Screen sleep and active-session switch observers.
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in markInactive(.systemSleep) }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in markActive() }
        nc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { _ in markInactive(.systemSleep) }
        nc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { _ in markActive() }
    }
}
