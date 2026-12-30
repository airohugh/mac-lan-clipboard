import Foundation
import Darwin

public enum LogRole: String, Sendable {
    case initiator
    case responder
    case bridge
    case cli
}

public enum LogDirection: String, Sendable {
    case local
    case send
    case recv
    case none
}

public enum LogClipKind: String, Sendable {
    case text
    case image
    case files
    case none
}

public enum LogReason: String, Sendable {
    case ok
    case invalidFrame = "invalid_frame"
    case headerTooLarge = "header_too_large"
    case payloadTooLarge = "payload_too_large"
    case sessionMismatch = "session_mismatch"
    case paused
    case dirtyFlag = "dirty_flag"
    case lockHeld = "lock_held"
    case awayFrozen = "away_frozen"
    case remoteExpired = "remote_expired"
    case sensitiveSkipped = "sensitive_skipped"
    case quotaExceeded = "quota_exceeded"
    case lowDisk = "low_disk"
    case nameCollision = "name_collision"
    case notRegularFile = "not_regular_file"
    case directoryRejected = "directory_rejected"
    case fileChanged = "file_changed"
    case fileTooLarge = "file_too_large"
    case tooManyFiles = "too_many_files"
    case imageBomb = "image_bomb"
    case imageTranscodeFailed = "image_transcode_failed"
    case hashMismatch = "hash_mismatch"
    case lengthMismatch = "length_mismatch"
    case manifestMismatch = "manifest_mismatch"
    case chunkOutOfOrder = "chunk_out_of_order"
    case cancelled
    case superseded
    case deduped
    case timeout
    case probeFailed = "probe_failed"
    case sshExit = "ssh_exit"
    case sshTimeout = "ssh_timeout"
    case sshAuthFailed = "ssh_auth_failed"
    case sshHostKeyFailed = "ssh_host_key_failed"
    case sshNetworkFailed = "ssh_network_failed"
    case uidMismatch = "uid_mismatch"
    case ioError = "io_error"
    case screenSharingActive = "screen_sharing_active"
    case systemSleep = "system_sleep"
    case policyUnacked = "policy_unacked"
    case clipboardConflict = "clipboard_conflict"
    case internalError = "internal_error"
}

public enum LogEvent: String, Sendable {
    case daemonStart = "daemon_start"
    case daemonStop = "daemon_stop"
    case configReady = "config_loaded"
    case lockBusy = "lock_busy"
    case socketReady = "socket_ready"
    case socketReject = "socket_reject"
    case peerPreempted = "peer_preempted"
    case sessionHello = "session_hello"
    case sessionClosed = "session_closed"
    case tunnelStart = "tunnel_start"
    case tunnelStop = "tunnel_stop"
    case lanStateChange = "lan_state_change"
    case policyUpdate = "policy_update"
    case policyAck = "policy_ack"
    case pauseEnter = "pause_enter"
    case pauseAck = "pause_ack"
    case resumeStart = "resume_start"
    case resumeDone = "resume_done"
    case resumeAbort = "resume_abort"
    case dirtyCleared = "dirty_cleared"
    case clipBegin = "clip_begin"
    case clipDone = "clip_done"
    case clipReject = "clip_reject"
    case clipCancel = "clip_cancel"
    case clipSkip = "clip_skip"
    case clipApplied = "clip_applied"
    case clipDeduped = "clip_deduped"
    case clipSuperseded = "clip_superseded"
    case clipConflict = "clip_conflict"
    case stagingCleanup = "staging_cleanup"
    case lruEvict = "lru_evict"
    case notifySent = "notify_sent"
    case sleepEvent = "sleep_event"
    case screenSharing = "screen_sharing"
    case protocolError = "protocol_error"
    case probeResult = "probe_result"
}

/// Strictly zero-privacy structured logger.
/// API intentionally accepts only closed enums and integer metrics so free-form strings,
/// file names, URLs, SHA-256 digests, Error descriptions, or clipboard payloads cannot leak.
public final class StructuredLog: @unchecked Sendable {
    public static let maxFileBytes: Int64 = 5 * 1024 * 1024

    private let path: String
    private let role: LogRole
    private let lock = NSLock()

    public init(path: String, role: LogRole) {
        self.path = path
        self.role = role
    }

    public static func defaultPath() -> String {
        return (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/lan-clipboard.log")
    }

    public func emit(
        _ event: LogEvent,
        direction: LogDirection = .none,
        kind: LogClipKind = .none,
        reason: LogReason = .ok,
        bytes: Int64? = nil,
        count: Int? = nil,
        ms: Int? = nil,
        gen: UInt64? = nil,
        seq: UInt64? = nil
    ) {
        var parts: [String] = []
        parts.reserveCapacity(12)
        parts.append("ts=\(Int64(Date().timeIntervalSince1970))")
        parts.append("role=\(role.rawValue)")
        parts.append("event=\(event.rawValue)")
        if direction != .none { parts.append("dir=\(direction.rawValue)") }
        if kind != .none { parts.append("kind=\(kind.rawValue)") }
        if reason != .ok { parts.append("reason=\(reason.rawValue)") }
        if let bytes { parts.append("bytes=\(bytes)") }
        if let count { parts.append("count=\(count)") }
        if let ms { parts.append("ms=\(ms)") }
        if let gen { parts.append("gen=\(gen)") }
        if let seq { parts.append("seq=\(seq)") }
        let line = parts.joined(separator: " ") + "\n"

        lock.lock()
        defer { lock.unlock() }
        writeLineLocked(line)
    }

    private func writeLineLocked(_ line: String) {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        var st = stat()
        if lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) != S_IFREG {
                return
            }
            if st.st_size >= Self.maxFileBytes {
                let oldPath = path + ".old"
                _ = unlink(oldPath)
                _ = rename(path, oldPath)
            }
        }

        let fd = open(path, O_CREAT | O_APPEND | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = fchmod(fd, 0o600)

        let bytes = Array(line.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes.withUnsafeBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                return write(fd, base.advanced(by: offset), buf.count - offset)
            }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                break
            }
            offset += n
        }
    }
}
