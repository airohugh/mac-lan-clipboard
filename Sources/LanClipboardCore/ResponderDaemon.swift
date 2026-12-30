import Foundation
import AppKit
import Darwin

/// Responder Aqua LaunchAgent daemon:
/// - Event-driven via `DispatchSource.makeReadSource` on `responder.sock` and `responder-ctrl.sock`.
/// - ZERO polling timer wakeups when no bridge is connected (battery & Low Power Mode friendly).
/// - Independent monotonic countdown for `remote_override` lease; tears down bridge immediately on expiry.
public final class ResponderDaemon: @unchecked Sendable {
    public let config: AppConfig
    public let log: StructuredLog
    private let supportDir: String
    private let daemonLock: DaemonLock
    private let bridgeSocketPath: String
    private let ctrlSocketPath: String
    private let staging: IncomingStagingManager

    private let stateQueue = DispatchQueue(label: "dev.mac-lan-clipboard.responder.state")
    private var bridgeListenFD: Int32 = -1
    private var ctrlListenFD: Int32 = -1
    private var bridgeSource: DispatchSourceRead? = nil
    private var ctrlSource: DispatchSourceRead? = nil

    // Active only while a bridge is connected
    private var activeSession: ClipboardSessionHandler? = nil
    private var pollTimer: DispatchSourceTimer? = nil
    private var leaseAndHeartbeatTimer: DispatchSourceTimer? = nil
    private var cleanupTimer: DispatchSourceTimer? = nil

    private var remotePaused = false
    private var pauseCoord = PauseCoordinator()
    private var lastAppliedPolicySeq: UInt64 = 0
    private var systemSleeping = false
    private var sessionInactive = false
    private var screenSharingPaused = false
    private var screenSharingClearSince: Double? = nil
    private var policyMode: PolicyMode = .lan
    private var overrideDeadlineSec: Double? = nil
    private var lastObservedChangeCount: Int = 0

    public init(config: AppConfig, log: StructuredLog) {
        self.config = config
        self.log = log
        self.supportDir = config.resolvedSupportDir()
        self.daemonLock = DaemonLock(path: (supportDir as NSString).appendingPathComponent("daemon.lock"))
        self.bridgeSocketPath = (supportDir as NSString).appendingPathComponent("responder.sock")
        self.ctrlSocketPath = (supportDir as NSString).appendingPathComponent("responder-ctrl.sock")
        self.staging = IncomingStagingManager(
            rootDir: config.resolvedDownloadsDir(),
            maxDirBytes: config.maxDirBytes,
            minFreeDiskBytes: config.minFreeDiskBytes,
            referencedPathsProvider: { PasteboardEngine.currentReferencedFilePaths() }
        )
    }

    public func run() throws -> Never {
        try SupportDirGuard.ensureSecureDir(supportDir)
        try daemonLock.acquireAndWritePID()
        log.emit(.daemonStart)

        _ = staging.cleanupOrphanIncompleteBatches(maxAgeSeconds: 0)

        bridgeListenFD = try UnixSocket.listen(path: bridgeSocketPath)
        UnixSocket.setNonBlocking(fd: bridgeListenFD)
        ctrlListenFD = try UnixSocket.listen(path: ctrlSocketPath)
        UnixSocket.setNonBlocking(fd: ctrlListenFD)

        lastObservedChangeCount = NSPasteboard.general.changeCount
        startBridgeListener()
        startControlListener()
        registerWorkspaceObservers()

        // Note: NO polling timer scheduled at idle -> 0 wakeups/sec on battery!
        RunLoop.main.run()
        exit(0)
    }

    private func startBridgeListener() {
        let src = DispatchSource.makeReadSource(fileDescriptor: bridgeListenFD, queue: .global(qos: .userInitiated))
        src.setEventHandler { [weak self] in
            guard let self else { return }
            while true {
                let cfd = accept(self.bridgeListenFD, nil, nil)
                if cfd < 0 { break }
                _ = fcntl(cfd, F_SETFD, FD_CLOEXEC)
                guard UnixSocket.verifyPeerUID(fd: cfd) else {
                    close(cfd)
                    self.log.emit(.socketReject, reason: .uidMismatch)
                    continue
                }
                self.acceptBridgeConnection(fd: cfd)
            }
        }
        src.resume()
        bridgeSource = src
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
        var buf = [UInt8](repeating: 0, count: 1024)
        let n = read(fd, &buf, buf.count)
        guard n > 0, let cmd = String(bytes: buf[0..<n], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        let parts = cmd.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        let verb = parts.first ?? ""
        let reply: String
        if verb == "STATUS" {
            reply = stateQueue.sync {
                let now = MonotonicTime.nowSeconds()
                pauseCoord.pruneExpiredTokens(nowSec: now)
                let rem = overrideDeadlineSec.map { max(0, Int(ceil($0 - now))) } ?? 0
                let dict: [String: Any] = [
                    "role": "responder",
                    "connected": activeSession != nil,
                    "policy_mode": policyMode.rawValue,
                    "remote_override_remaining_sec": rem,
                    "remote_paused": remotePaused,
                    "local_paused": pauseCoord.isPaused,
                    "paused": remotePaused || pauseCoord.isPaused,
                    "active_pause_tokens": pauseCoord.activeTokens.count,
                    "system_sleeping": systemSleeping,
                    "screen_sharing_paused": screenSharingPaused,
                    "polling_active": pollTimer != nil,
                ]
                guard let data = try? JSONSerialization.data(withJSONObject: dict),
                      let s = String(data: data, encoding: .utf8) else { return "{}" }
                return s
            }
        } else if verb == "PAUSE_REQ" {
            let token = parts.count >= 2 ? parts[1] : UUID().uuidString.lowercased()
            let ttl = parts.count >= 3 ? (Double(parts[2]) ?? 3600.0) : 3600.0
            let session: ClipboardSessionHandler? = stateQueue.sync {
                _ = pauseCoord.addToken(token, ttlSec: ttl, nowSec: MonotonicTime.nowSeconds())
                return activeSession
            }
            session?.cancelAllInFlight(reason: .paused)
            log.emit(.pauseEnter, gen: 0, seq: 0)
            reply = "{\"ok\":true,\"status\":\"PAUSED\",\"token\":\"\(token)\"}"
        } else if verb == "RESUME_REQ" {
            let token = parts.count >= 2 ? parts[1] : nil
            let (stillPaused, session): (Bool, ClipboardSessionHandler?) = stateQueue.sync {
                let res = pauseCoord.removeToken(token, nowSec: MonotonicTime.nowSeconds())
                return (res.stillPaused, activeSession)
            }
            if !stillPaused {
                let baseline = NSPasteboard.general.changeCount
                stateQueue.sync { lastObservedChangeCount = baseline }
                session?.updateLocalBaseline(baseline)
                reply = "{\"ok\":true,\"status\":\"RESUMED\"}"
            } else {
                reply = "{\"ok\":true,\"status\":\"STILL_PAUSED\"}"
            }
        } else if verb == "ALLOW_REMOTE_ON" {
            // Responder cannot self-authorize remote tunneling; authorization comes from initiator policy.
            reply = "{\"ok\":false,\"error\":\"responder_cannot_self_authorize\"}"
        } else {
            reply = "{\"ok\":false,\"error\":\"unsupported_on_responder\"}"
        }
        let out = Array((reply + "\n").utf8)
        _ = out.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    }

    private func acceptBridgeConnection(fd: Int32) {
        // Single active bridge preemption
        let prev = stateQueue.sync { activeSession }
        if let prev {
            log.emit(.peerPreempted)
            prev.conn.close()
            prev.cancelAllInFlight(reason: .superseded, notifyPeer: false)
            prev.clearCallbacks()
        }

        let conn = FrameConnection(fd: fd)
        let session = ClipboardSessionHandler(role: .responder, config: config, log: log, staging: staging, conn: conn)

        session.canOperateClipboard = { [weak self] in
            guard let self else { return false }
            return self.stateQueue.sync {
                if self.systemSleeping || self.sessionInactive || self.screenSharingPaused { return false }
                if self.policyMode == .remoteOverride {
                    guard let dl = self.overrideDeadlineSec, MonotonicTime.nowSeconds() < dl else {
                        return false
                    }
                }
                return true
            }
        }
        session.isPaused = { [weak self] in
            guard let self else { return true }
            return self.stateQueue.sync {
                self.pauseCoord.pruneExpiredTokens(nowSec: MonotonicTime.nowSeconds())
                return self.remotePaused || self.pauseCoord.isPaused
            }
        }
        // Weak-capture `conn` and `session` across callbacks to avoid retain cycles.
        session.onHelloReceived = { [weak self, weak conn] h in
            guard let self, let conn else { return }
            self.stateQueue.sync {
                self.lastAppliedPolicySeq = 0
                self.policyMode = h.policy_mode
                if h.policy_mode == .remoteOverride && h.remote_override_remaining_sec > 0 {
                    self.overrideDeadlineSec = MonotonicTime.nowSeconds() + Double(h.remote_override_remaining_sec)
                } else {
                    self.overrideDeadlineSec = nil
                }
                self.lastObservedChangeCount = NSPasteboard.general.changeCount
            }
            try? conn.sendFrame(type: .hello, header: HelloHeader(
                device_id: "responder",
                session_gen: h.session_gen,
                max_text_bytes: self.config.maxTextBytes,
                max_image_bytes: self.config.maxImageBytes,
                max_file_bytes: self.config.maxFileBytes,
                policy_mode: h.policy_mode,
                remote_override_remaining_sec: h.remote_override_remaining_sec
            ), timeoutSeconds: 2.0)
        }
        session.onPauseReceived = { [weak self, weak conn] h in
            guard let self, let conn else { return }
            self.stateQueue.sync { self.remotePaused = true }
            try? conn.sendFrame(type: .ackPaused, header: PauseHeader(session_gen: h.session_gen, pause_gen: h.pause_gen), timeoutSeconds: 2.0)
            self.log.emit(.pauseAck, gen: h.session_gen, seq: h.pause_gen)
        }
        session.onResumeReceived = { [weak self, weak conn, weak session] h in
            guard let self, let conn, let session else { return }
            let baseline = NSPasteboard.general.changeCount
            self.stateQueue.sync {
                self.remotePaused = false
                self.lastObservedChangeCount = baseline
            }
            session.updateLocalBaseline(baseline)
            try? conn.sendFrame(type: .ackResume, header: ResumeHeader(session_gen: h.session_gen, next_session_gen: h.next_session_gen), timeoutSeconds: 2.0)
            session.setSessionGen(h.next_session_gen)
            self.log.emit(.resumeDone, gen: h.next_session_gen)
        }
        session.onPolicyUpdateReceived = { [weak self, weak conn] h in
            guard let self, let conn else { return }
            let applied = self.stateQueue.sync { () -> Bool in
                guard h.policy_seq > self.lastAppliedPolicySeq else { return false }
                self.lastAppliedPolicySeq = h.policy_seq
                self.policyMode = h.policy_mode
                if h.policy_mode == .remoteOverride && h.remote_override_remaining_sec > 0 {
                    self.overrideDeadlineSec = MonotonicTime.nowSeconds() + Double(h.remote_override_remaining_sec)
                } else {
                    self.overrideDeadlineSec = nil
                }
                return true
            }
            if applied {
                try? conn.sendFrame(type: .ackPolicy, header: PolicyAckHeader(session_gen: h.session_gen, policy_seq: h.policy_seq), timeoutSeconds: 2.0)
                self.log.emit(.policyAck, gen: h.session_gen, seq: h.policy_seq)
            }
        }
        session.onLocalCommitted = { [weak self] claimed in
            guard let self else { return }
            self.stateQueue.sync {
                self.lastObservedChangeCount = claimed
            }
        }

        stateQueue.sync {
            activeSession = session
            remotePaused = false
            lastObservedChangeCount = NSPasteboard.general.changeCount
            startActiveTimersLocked()
        }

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
            self?.stateQueue.sync {
                if self?.activeSession === session {
                    self?.activeSession = nil
                    self?.stopActiveTimersLocked()
                }
            }
            self?.log.emit(.sessionClosed)
        }
    }

    private func startActiveTimersLocked() {
        stopActiveTimersLocked()

        let pt = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        pt.schedule(deadline: .now() + .milliseconds(config.pollMs), repeating: .milliseconds(config.pollMs))
        pt.setEventHandler { [weak self] in self?.pollClipboardOnce() }
        pt.resume()
        pollTimer = pt

        let ht = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        ht.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        ht.setEventHandler { [weak self] in self?.leaseAndHeartbeatTick() }
        ht.resume()
        leaseAndHeartbeatTimer = ht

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

    private func stopActiveTimersLocked() {
        pollTimer?.cancel()
        pollTimer = nil
        leaseAndHeartbeatTimer?.cancel()
        leaseAndHeartbeatTimer = nil
        cleanupTimer?.cancel()
        cleanupTimer = nil
    }

    private func leaseAndHeartbeatTick() {
        let now = MonotonicTime.nowSeconds()
        let ssActive = ScreenSharingDetector.isNativeScreenSharingActive()
        let (session, expired): (ClipboardSessionHandler?, Bool) = stateQueue.sync {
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
            let exp = (policyMode == .remoteOverride && overrideDeadlineSec != nil && now >= overrideDeadlineSec!)
            return (activeSession, exp)
        }
        guard let session else { return }
        if expired {
            log.emit(.tunnelStop, reason: .remoteExpired)
            session.conn.close()
            session.cancelAllInFlight(reason: .remoteExpired, notifyPeer: false)
            return
        }
        if session.secondsSinceLastFrame() >= 15.0 {
            log.emit(.sessionClosed, reason: .timeout)
            session.conn.close()
            return
        }
        session.checkIncomingStall(timeoutSec: 30.0)
    }

    private func pollClipboardOnce() {
        let (canPoll, session): (Bool, ClipboardSessionHandler?) = stateQueue.sync {
            pauseCoord.pruneExpiredTokens(nowSec: MonotonicTime.nowSeconds())
            if remotePaused || pauseCoord.isPaused || systemSleeping || sessionInactive || screenSharingPaused { return (false, nil) }
            if policyMode == .remoteOverride {
                guard let dl = overrideDeadlineSec, MonotonicTime.nowSeconds() < dl else {
                    return (false, nil)
                }
            }
            return (activeSession != nil, activeSession)
        }
        guard canPoll, let session else { return }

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
        // Keep session's local change count synchronized so future peer updates aren't wrongly superseded.
        session.updateLocalObserved(c0)
        switch content {
        case .text, .image, .files:
            session.sendLocalClipboard(content)
        case .skippedSensitive:
            log.emit(.clipSkip, direction: .send, reason: .sensitiveSkipped)
        default:
            break
        }
    }

    private func registerWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let markInactive: () -> Void = { [weak self] in
            self?.stateQueue.sync { self?.sessionInactive = true }
            self?.activeSession?.cancelAllInFlight(reason: .systemSleep)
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
            self?.activeSession?.conn.close()
            self?.activeSession?.cancelAllInFlight(reason: .systemSleep, notifyPeer: false)
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let baseline = NSPasteboard.general.changeCount
            self.stateQueue.sync {
                self.systemSleeping = false
                self.lastObservedChangeCount = baseline
            }
        }
        // Screen sleep and active-session switch observers.
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { _ in markInactive() }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in markActive() }
        nc.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { _ in markInactive() }
        nc.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { _ in markActive() }
    }
}
