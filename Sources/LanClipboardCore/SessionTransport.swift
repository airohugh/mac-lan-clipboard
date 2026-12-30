import Foundation
import AppKit
import CryptoKit
import Darwin

/// Blocking-safe framed stream reader/writer over non-blocking or blocking POSIX fds.
/// Uses a dedicated write lock so control frames (`PING`/`PONG`/`PAUSE`/`POLICY_UPDATE`) can interleave
/// cleanly between 256KB `CLIP_CHUNK` frames without deadlocking or tripping the 15s heartbeat timeout.
public final class FrameConnection: @unchecked Sendable {
    public let readFD: Int32
    public let writeFD: Int32
    private let ownsReadFD: Bool
    private let ownsWriteFD: Bool
    private let writeLock = NSLock()
    private let closeLock = NSLock()
    private var closed = false
    public var onClosed: (() -> Void)?

    public init(fd: Int32) {
        self.readFD = fd
        self.writeFD = fd
        self.ownsReadFD = true
        self.ownsWriteFD = false
    }

    public init(readFD: Int32, writeFD: Int32, ownsFDs: Bool = true) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.ownsReadFD = ownsFDs
        self.ownsWriteFD = ownsFDs
    }

    public var isClosed: Bool {
        closeLock.lock()
        defer { closeLock.unlock() }
        return closed
    }

    public func close() {
        closeLock.lock()
        if closed {
            closeLock.unlock()
            return
        }
        closed = true
        let cb = onClosed
        onClosed = nil
        closeLock.unlock()

        // Wake any blocked read/write immediately before closing fds.
        if readFD >= 0 { _ = Darwin.shutdown(readFD, SHUT_RDWR) }
        if writeFD >= 0 && writeFD != readFD { _ = Darwin.shutdown(writeFD, SHUT_RDWR) }
        if ownsReadFD && readFD >= 0 { Darwin.close(readFD) }
        if ownsWriteFD && writeFD >= 0 && writeFD != readFD { Darwin.close(writeFD) }
        cb?()
    }

    public func sendFrame<H: Encodable>(type: FrameType, header: H, payload: Data = Data(), timeoutSeconds: Double = 5.0) throws {
        let raw = try FrameCodec.encodeFrame(type: type, header: header, payload: payload)
        writeLock.lock()
        defer { writeLock.unlock() }
        guard !isClosed else { throw ProtocolError.truncated }
        try writeAll(fd: writeFD, data: raw, timeoutSeconds: timeoutSeconds)
    }

    public func readNextFrame() throws -> WireFrame {
        let prefixBytes = try readExact(fd: readFD, count: FrameProtocol.prefixLength)
        let prefix = try FrameCodec.parsePrefix(prefixBytes)
        let headerBytes = prefix.headerLength > 0 ? Data(try readExact(fd: readFD, count: prefix.headerLength)) : Data()
        let payload = prefix.payloadLength > 0 ? Data(try readExact(fd: readFD, count: prefix.payloadLength)) : Data()
        return WireFrame(type: prefix.type, headerBytes: headerBytes, payload: payload)
    }

    private func readExact(fd: Int32, count: Int) throws -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: count)
        var offset = 0
        while offset < count {
            if isClosed { throw ProtocolError.truncated }
            let n = buf.withUnsafeMutableBufferPointer { ptr -> Int in
                guard let base = ptr.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: offset), count - offset)
            }
            if n == 0 {
                throw ProtocolError.truncated
            }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    _ = poll(&pfd, 1, 100)
                    continue
                }
                throw ProtocolError.truncated
            }
            offset += n
        }
        return buf
    }

    private func writeAll(fd: Int32, data: Data, timeoutSeconds: Double = 5.0) throws {
        let deadline = MonotonicTime.nowSeconds() + timeoutSeconds
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                if isClosed || MonotonicTime.nowSeconds() >= deadline {
                    throw ProtocolError.truncated
                }
                let n = Darwin.write(fd, base.advanced(by: off), raw.count - off)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let rc = poll(&pfd, 1, 100)
                        if rc < 0 && errno != EINTR { throw ProtocolError.truncated }
                        continue
                    }
                    throw ProtocolError.truncated
                }
                off += n
            }
        }
    }
}

/// Shared session engine handling chunked streaming, cancellation, strict `session_gen` validation,
/// incoming file staging, image budget enforcement, and local pasteboard commits.
public final class ClipboardSessionHandler: @unchecked Sendable {
    public let role: DeviceRole
    public let config: AppConfig
    public let log: StructuredLog
    public let staging: IncomingStagingManager
    public let loopGuard = LoopGuard(windowSeconds: 5.0)
    public let conn: FrameConnection

    private let stateLock = NSLock()
    public private(set) var sessionGen: UInt64 = 0
    public private(set) var peerMaxTextBytes: Int64 = HardCaps.maxTextBytes
    public private(set) var peerMaxImageBytes: Int64 = HardCaps.maxImageBytes
    public private(set) var peerMaxFileBytes: Int64 = HardCaps.maxFileBytes
    private var localSeq: UInt64 = 0
    private var lastFrameReceivedSec: Double = MonotonicTime.nowSeconds()

    // Outgoing single in-flight slot
    private var activeSendMsgID: String? = nil
    private var cancelSendRequested: Bool = false

    // Incoming single in-flight slot
    private struct IncomingTransfer {
        let begin: ClipBeginHeader
        var expectedChunkIndex: Int64
        var receivedBytes: Int64
        var lastProgressSec: Double
        var textOrImageTempPath: String?
        var textOrImageFD: Int32
        var totalHasher: CryptoSHA256Box
        var batchWriter: IncomingBatchWriter?
        var localChangeCountAtBegin: Int
    }
    private var incoming: IncomingTransfer? = nil
    private var cancelledMsgIDs: Set<String> = []
    private var lastKnownLocalChangeCount: Int = 0
    private var lastWrittenChangeCount: Int? = nil
    private let commitLock = NSLock()
    private var pendingCommitMsgID: String? = nil
    private var cancelPendingCommit: Bool = false

    // Callbacks provided by daemon owner
    public var canOperateClipboard: () -> Bool = { true }
    public var isPaused: () -> Bool = { false }
    public var onPauseReceived: (PauseHeader) -> Void = { _ in }
    public var onPauseAckReceived: (PauseHeader) -> Void = { _ in }
    public var onResumeReceived: (ResumeHeader) -> Void = { _ in }
    public var onResumeAckReceived: (ResumeHeader) -> Void = { _ in }
    public var onPolicyUpdateReceived: (PolicyUpdateHeader) -> Void = { _ in }
    public var onPolicyAckReceived: (PolicyAckHeader) -> Void = { _ in }
    public var onHelloReceived: (HelloHeader) -> Void = { _ in }
    public var onLocalCommitted: (Int) -> Void = { _ in }

    public init(
        role: DeviceRole,
        config: AppConfig,
        log: StructuredLog,
        staging: IncomingStagingManager,
        conn: FrameConnection
    ) {
        self.role = role
        self.config = config
        self.log = log
        self.staging = staging
        self.conn = conn
        self.lastKnownLocalChangeCount = NSPasteboard.general.changeCount
    }

    public func setSessionGen(_ gen: UInt64) {
        stateLock.lock()
        sessionGen = gen
        loopGuard.switchSessionGen(gen)
        // Clear any stale in-flight incoming on gen switch
        cleanupIncomingLocked()
        stateLock.unlock()
    }

    public func updateLocalBaseline(_ count: Int) {
        stateLock.lock()
        lastKnownLocalChangeCount = count
        lastWrittenChangeCount = nil
        stateLock.unlock()
    }

    /// Advances observed local changeCount after the daemon reads or handles a local copy.
    /// Clears stale `lastWrittenChangeCount` so `baseline` never stays stuck behind the local copy.
    public func updateLocalObserved(_ count: Int) {
        stateLock.lock()
        if count > lastKnownLocalChangeCount {
            lastKnownLocalChangeCount = count
        }
        if let lw = lastWrittenChangeCount, count > lw {
            lastWrittenChangeCount = nil
        }
        stateLock.unlock()
    }

    public func markLastFrameNow() {
        stateLock.lock()
        lastFrameReceivedSec = MonotonicTime.nowSeconds()
        stateLock.unlock()
    }

    public func secondsSinceLastFrame() -> Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return MonotonicTime.nowSeconds() - lastFrameReceivedSec
    }

    public func checkIncomingStall(timeoutSec: Double = 30.0) {
        stateLock.lock()
        guard let inc = incoming else {
            stateLock.unlock()
            return
        }
        let elapsed = MonotonicTime.nowSeconds() - inc.lastProgressSec
        if elapsed >= timeoutSec {
            let msgID = inc.begin.msg_id
            let gen = sessionGen
            cancelledMsgIDs.insert(msgID)
            cleanupIncomingLocked()
            stateLock.unlock()
            log.emit(.clipCancel, direction: .recv, reason: .timeout, gen: gen)
            try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: gen, msg_id: msgID, reason_code: LogReason.timeout.rawValue))
            return
        }
        stateLock.unlock()
    }

    public func cancelAllInFlight(reason: LogReason, notifyPeer: Bool = true) {
        stateLock.lock()
        cancelSendRequested = true
        cancelPendingCommit = true
        let sendMsg = activeSendMsgID
        let recvMsg = incoming?.begin.msg_id
        if let recvMsg { cancelledMsgIDs.insert(recvMsg) }
        if let pending = pendingCommitMsgID { cancelledMsgIDs.insert(pending) }
        cleanupIncomingLocked()
        let gen = sessionGen
        stateLock.unlock()

        // Wait briefly for any active pasteboard commit section to exit before returning the pause barrier.
        commitLock.lock()
        commitLock.unlock()

        guard notifyPeer, !conn.isClosed else { return }
        if let sendMsg {
            try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: gen, msg_id: sendMsg, reason_code: reason.rawValue), timeoutSeconds: 0.5)
        }
        if let recvMsg {
            try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: gen, msg_id: recvMsg, reason_code: reason.rawValue), timeoutSeconds: 0.5)
        }
    }

    public func applyPeerHello(_ hello: HelloHeader) {
        stateLock.lock()
        peerMaxTextBytes = min(config.maxTextBytes, min(HardCaps.maxTextBytes, hello.max_text_bytes))
        peerMaxImageBytes = min(config.maxImageBytes, min(HardCaps.maxImageBytes, hello.max_image_bytes))
        peerMaxFileBytes = min(config.maxFileBytes, min(HardCaps.maxFileBytes, hello.max_file_bytes))
        if sessionGen == 0 {
            sessionGen = hello.session_gen
            loopGuard.switchSessionGen(hello.session_gen)
        }
        stateLock.unlock()
        onHelloReceived(hello)
    }

    public func handleFrame(_ frame: WireFrame) {
        markLastFrameNow()
        let decoder = JSONDecoder()

        do {
            switch frame.type {
            case .hello:
                let h = try decoder.decode(HelloHeader.self, from: frame.headerBytes)
                guard h.proto_ver == 1 else {
                    conn.close()
                    return
                }
                applyPeerHello(h)
                log.emit(.sessionHello, gen: h.session_gen)

            case .ping:
                let h = try decoder.decode(SessionOnlyHeader.self, from: frame.headerBytes)
                guard verifySessionGen(h.session_gen) else { return }
                try? conn.sendFrame(type: .pong, header: SessionOnlyHeader(session_gen: h.session_gen))

            case .pong:
                let h = try decoder.decode(SessionOnlyHeader.self, from: frame.headerBytes)
                _ = verifySessionGen(h.session_gen)

            case .pause:
                let h = try decoder.decode(PauseHeader.self, from: frame.headerBytes)
                guard verifySessionGen(h.session_gen) else { return }
                cancelAllInFlight(reason: .paused)
                onPauseReceived(h)

            case .ackPaused:
                let h = try decoder.decode(PauseHeader.self, from: frame.headerBytes)
                guard verifySessionGen(h.session_gen) else { return }
                onPauseAckReceived(h)

            case .resume:
                let h = try decoder.decode(ResumeHeader.self, from: frame.headerBytes)
                guard verifySessionGen(h.session_gen) else { return }
                onResumeReceived(h)

            case .ackResume:
                let h = try decoder.decode(ResumeHeader.self, from: frame.headerBytes)
                guard verifySessionGen(h.session_gen) else { return }
                onResumeAckReceived(h)

            case .policyUpdate:
                let h = try decoder.decode(PolicyUpdateHeader.self, from: frame.headerBytes)
                guard verifySessionGen(h.session_gen) else { return }
                onPolicyUpdateReceived(h)

            case .ackPolicy:
                let h = try decoder.decode(PolicyAckHeader.self, from: frame.headerBytes)
                guard verifySessionGen(h.session_gen) else { return }
                onPolicyAckReceived(h)

            case .clipBegin:
                let begin = try FrameCodec.decodeClipBeginStrict(frame.headerBytes)
                handleClipBegin(begin)

            case .clipChunk:
                let chunk = try decoder.decode(ClipChunkHeader.self, from: frame.headerBytes)
                handleClipChunk(chunk, payload: frame.payload)

            case .clipEnd:
                let end = try decoder.decode(ClipEndHeader.self, from: frame.headerBytes)
                handleClipEnd(end)

            case .clipCancel:
                let cancel = try decoder.decode(ClipCancelHeader.self, from: frame.headerBytes)
                guard verifySessionGen(cancel.session_gen) else { return }
                stateLock.lock()
                cancelledMsgIDs.insert(cancel.msg_id)
                if incoming?.begin.msg_id == cancel.msg_id {
                    cleanupIncomingLocked()
                }
                if pendingCommitMsgID == cancel.msg_id {
                    cancelPendingCommit = true
                }
                // Also stop the matching outgoing send slot.
                if activeSendMsgID == cancel.msg_id {
                    cancelSendRequested = true
                }
                stateLock.unlock()
                log.emit(.clipCancel, direction: .recv, reason: .cancelled, gen: cancel.session_gen)

            case .ack, .reject:
                break
            }
        } catch {
            log.emit(.protocolError, reason: .invalidFrame, gen: sessionGen)
            conn.close()
        }
    }

    private func verifySessionGen(_ gen: UInt64) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if gen != sessionGen {
            log.emit(.protocolError, reason: .sessionMismatch, gen: gen)
            return false
        }
        return true
    }

    private func effectiveLimit(for kind: ClipKind) -> Int64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        switch kind {
        case .text: return peerMaxTextBytes
        case .image: return peerMaxImageBytes
        case .files: return peerMaxFileBytes
        }
    }

    private func handleClipBegin(_ begin: ClipBeginHeader) {
        guard verifySessionGen(begin.session_gen) else { return }

        if isPaused() || !canOperateClipboard() {
            sendAck(msgID: begin.msg_id, status: .pausedDropped)
            return
        }

        let maxBytes = effectiveLimit(for: begin.kind)
        do {
            try FrameCodec.validateClipBegin(begin, maxBytes: maxBytes, maxFileCount: config.maxFileCount)
        } catch {
            sendReject(msgID: begin.msg_id, reason: .invalidFrame)
            return
        }

        stateLock.lock()
        if cancelledMsgIDs.contains(begin.msg_id) {
            stateLock.unlock()
            sendReject(msgID: begin.msg_id, reason: .cancelled)
            return
        }
        // Supersede previous incoming transfer cleanly
        if incoming != nil {
            cleanupIncomingLocked()
        }
        let localNow = NSPasteboard.general.changeCount
        let writer: IncomingBatchWriter?
        var tmpPath: String? = nil
        var tmpFD: Int32 = -1

        do {
            if begin.kind == .files, let files = begin.files {
                let w = try staging.reserveBatch(totalBytes: begin.total_bytes)
                try w.registerFiles(files)
                writer = w
            } else {
                writer = nil
                let ext = begin.kind == .image ? "png" : "txt"
                let p = (NSTemporaryDirectory() as NSString).appendingPathComponent("lclp-recv-\(UUID().uuidString.lowercased()).\(ext)")
                let fd = open(p, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw FileStagingError.ioFailed(errno) }
                tmpPath = p
                tmpFD = fd
            }
        } catch FileStagingError.quotaExceeded {
            stateLock.unlock()
            StaticNotifier.notify(.quotaExceeded, log: log)
            sendReject(msgID: begin.msg_id, reason: .quotaExceeded)
            return
        } catch FileStagingError.lowDisk {
            stateLock.unlock()
            StaticNotifier.notify(.quotaExceeded, log: log)
            sendReject(msgID: begin.msg_id, reason: .lowDisk)
            return
        } catch FileStagingError.nameCollision {
            stateLock.unlock()
            sendReject(msgID: begin.msg_id, reason: .nameCollision)
            return
        } catch {
            stateLock.unlock()
            sendReject(msgID: begin.msg_id, reason: .ioError)
            return
        }

        incoming = IncomingTransfer(
            begin: begin,
            expectedChunkIndex: 0,
            receivedBytes: 0,
            lastProgressSec: MonotonicTime.nowSeconds(),
            textOrImageTempPath: tmpPath,
            textOrImageFD: tmpFD,
            totalHasher: CryptoSHA256Box(),
            batchWriter: writer,
            localChangeCountAtBegin: localNow
        )
        stateLock.unlock()
        log.emit(.clipBegin, direction: .recv, kind: mapLogKind(begin.kind), bytes: begin.total_bytes, gen: begin.session_gen, seq: begin.seq)
    }

    private func handleClipChunk(_ chunk: ClipChunkHeader, payload: Data) {
        guard verifySessionGen(chunk.session_gen) else { return }

        stateLock.lock()
        if cancelledMsgIDs.contains(chunk.msg_id) {
            stateLock.unlock()
            return
        }
        guard var inc = incoming, inc.begin.msg_id == chunk.msg_id else {
            stateLock.unlock()
            sendReject(msgID: chunk.msg_id, reason: .chunkOutOfOrder)
            return
        }
        do {
            try FrameCodec.validateChunk(
                expectedIndex: inc.expectedChunkIndex,
                chunkIndex: chunk.chunk_index,
                payloadLength: payload.count,
                receivedSoFar: inc.receivedBytes,
                totalBytes: inc.begin.total_bytes
            )
            if let bw = inc.batchWriter, let files = inc.begin.files {
                try bw.appendStreamBytes(payload, manifest: files)
            } else if inc.textOrImageFD >= 0 {
                try writeAll(fd: inc.textOrImageFD, data: payload)
                inc.totalHasher.update(data: payload)
            } else {
                throw FileStagingError.ioFailed(EBADF)
            }
            inc.expectedChunkIndex += 1
            inc.receivedBytes += Int64(payload.count)
            inc.lastProgressSec = MonotonicTime.nowSeconds()
            incoming = inc
            stateLock.unlock()
        } catch {
            cleanupIncomingLocked()
            cancelledMsgIDs.insert(chunk.msg_id)
            stateLock.unlock()
            sendReject(msgID: chunk.msg_id, reason: .chunkOutOfOrder)
        }
    }

    private func handleClipEnd(_ end: ClipEndHeader) {
        guard verifySessionGen(end.session_gen) else { return }

        stateLock.lock()
        if cancelledMsgIDs.contains(end.msg_id) {
            stateLock.unlock()
            return
        }
        guard let inc = incoming, inc.begin.msg_id == end.msg_id else {
            stateLock.unlock()
            sendReject(msgID: end.msg_id, reason: .manifestMismatch)
            return
        }
        // Detach active slot and register pendingCommitMsgID so pause/preempt can still abort before commit.
        guard var inc = incoming, inc.begin.msg_id == end.msg_id else {
            stateLock.unlock()
            sendReject(msgID: end.msg_id, reason: .manifestMismatch)
            return
        }
        incoming = nil
        pendingCommitMsgID = end.msg_id
        cancelPendingCommit = false
        let lastKnown = lastKnownLocalChangeCount
        let lastWritten = lastWrittenChangeCount
        stateLock.unlock()
        defer {
            stateLock.lock()
            if pendingCommitMsgID == end.msg_id {
                pendingCommitMsgID = nil
                cancelPendingCommit = false
            }
            stateLock.unlock()
        }

        if isPaused() || !canOperateClipboard() {
            cleanupDetached(&inc)
            sendAck(msgID: end.msg_id, status: .pausedDropped)
            return
        }

        // Concurrency arbitration: check if local pasteboard changed since latest known/written version
        let currentPB = NSPasteboard.general.changeCount
        let baseline = max(lastWritten ?? 0, lastKnown)
        if currentPB != baseline && !PasteboardEngine.isSelfWrittenMarker(.general) {
            if !ConcurrencyArbiter.shouldAcceptIncomingOverLocalChange(localRole: role, incomingOrigin: inc.begin.origin) {
                cleanupDetached(&inc)
                log.emit(.clipSuperseded, direction: .recv, reason: .superseded, gen: end.session_gen, seq: end.msg_id.isEmpty ? nil : inc.begin.seq)
                sendAck(msgID: end.msg_id, status: .superseded)
                return
            }
        }

        func canCommitNow() -> Bool {
            if isPaused() || !canOperateClipboard() || conn.isClosed { return false }
            stateLock.lock()
            let ok = (sessionGen == end.session_gen && !cancelPendingCommit && !cancelledMsgIDs.contains(end.msg_id))
            stateLock.unlock()
            return ok
        }

        let nowSec = MonotonicTime.nowSeconds()
        do {
            switch inc.begin.kind {
            case .files:
                guard let bw = inc.batchWriter else { throw FileStagingError.manifestMismatch }
                let finalPaths = try bw.finalizeAndCommit(begin: inc.begin, end: end)
                let endMap = Dictionary(uniqueKeysWithValues: (end.files ?? []).map { ($0.id, $0.sha256) })
                let fpItems = (inc.begin.files ?? []).map { ($0.name, $0.size, endMap[$0.id] ?? "") }
                let fp = PasteboardEngine.canonicalFilesFingerprint(fpItems)
                guard loopGuard.shouldAcceptIncoming(sessionGen: end.session_gen, origin: inc.begin.origin, seq: inc.begin.seq, fingerprint: fp, nowSec: nowSec) else {
                    sendAck(msgID: end.msg_id, status: .deduped)
                    return
                }
                commitLock.lock()
                defer { commitLock.unlock() }
                guard canCommitNow() else {
                    sendAck(msgID: end.msg_id, status: .pausedDropped)
                    return
                }
                let (_, claimed) = PasteboardEngine.commitFilePaths(paths: finalPaths, origin: inc.begin.origin, seq: inc.begin.seq)
                recordCommit(claimed: claimed)

            case .text:
                if inc.textOrImageFD >= 0 { close(inc.textOrImageFD); inc.textOrImageFD = -1 }
                guard let p = inc.textOrImageTempPath else { throw FileStagingError.ioFailed(ENOENT) }
                defer { _ = unlink(p); inc.textOrImageTempPath = nil }
                let actualHash = inc.totalHasher.finalizeHex()
                try FrameCodec.validateClipEnd(begin: inc.begin, end: end, receivedTotal: inc.receivedBytes, actualFileSizes: [:], actualTotalSHA256: actualHash, actualFileSHA256s: [:])
                guard loopGuard.shouldAcceptIncoming(sessionGen: end.session_gen, origin: inc.begin.origin, seq: inc.begin.seq, fingerprint: actualHash, nowSec: nowSec) else {
                    sendAck(msgID: end.msg_id, status: .deduped)
                    return
                }
                let textData = try Data(contentsOf: URL(fileURLWithPath: p))
                let text = String(data: textData, encoding: .utf8) ?? ""
                commitLock.lock()
                defer { commitLock.unlock() }
                guard canCommitNow() else {
                    sendAck(msgID: end.msg_id, status: .pausedDropped)
                    return
                }
                let (_, claimed) = PasteboardEngine.commitText(text: text, origin: inc.begin.origin, seq: inc.begin.seq)
                recordCommit(claimed: claimed)

            case .image:
                if inc.textOrImageFD >= 0 { close(inc.textOrImageFD); inc.textOrImageFD = -1 }
                guard let p = inc.textOrImageTempPath else { throw FileStagingError.ioFailed(ENOENT) }
                defer { _ = unlink(p); inc.textOrImageTempPath = nil }
                let actualHash = inc.totalHasher.finalizeHex()
                try FrameCodec.validateClipEnd(begin: inc.begin, end: end, receivedTotal: inc.receivedBytes, actualFileSizes: [:], actualTotalSHA256: actualHash, actualFileSHA256s: [:])
                // Never trust peer `is_passthrough_png`; always probe actual PNG format and hard limits via file URL.
                let (dims, detectedUTI) = try ImageProcessor.probeDimensions(fileURL: URL(fileURLWithPath: p))
                guard detectedUTI == "public.png" else { throw ImageError.invalidImage }
                let maxSide = max(dims.width, dims.height)
                if maxSide > HardCaps.maxImagePassthroughDimension || dims.pixels > HardCaps.maxImagePassthroughPixels || inc.receivedBytes > HardCaps.maxImageBytes {
                    throw ImageError.dimensionsExceeded(width: dims.width, height: dims.height)
                }
                guard loopGuard.shouldAcceptIncoming(sessionGen: end.session_gen, origin: inc.begin.origin, seq: inc.begin.seq, fingerprint: actualHash, nowSec: nowSec) else {
                    sendAck(msgID: end.msg_id, status: .deduped)
                    return
                }
                let tiffPreview: String?
                if inc.begin.is_passthrough_png == true {
                    tiffPreview = nil
                } else {
                    tiffPreview = try ImageProcessor.shared.createTIFFPreviewIfAllowed(pngPath: p, pngByteSize: inc.receivedBytes)
                }
                defer { if let tiffPreview { _ = unlink(tiffPreview) } }
                commitLock.lock()
                defer { commitLock.unlock() }
                guard canCommitNow() else {
                    sendAck(msgID: end.msg_id, status: .pausedDropped)
                    return
                }
                let (_, claimed) = PasteboardEngine.commitImageFiles(pngPath: p, tiffPreviewPath: tiffPreview, origin: inc.begin.origin, seq: inc.begin.seq)
                recordCommit(claimed: claimed)
            }
            log.emit(.clipApplied, direction: .recv, kind: mapLogKind(inc.begin.kind), bytes: inc.receivedBytes, gen: end.session_gen, seq: inc.begin.seq)
            sendAck(msgID: end.msg_id, status: .applied)
        } catch {
            cleanupDetached(&inc)
            log.emit(.clipReject, direction: .recv, kind: mapLogKind(inc.begin.kind), reason: .hashMismatch, gen: end.session_gen, seq: inc.begin.seq)
            sendReject(msgID: end.msg_id, reason: .hashMismatch)
        }
    }

    private func recordCommit(claimed: Int?) {
        stateLock.lock()
        if let claimed {
            lastWrittenChangeCount = claimed
            lastKnownLocalChangeCount = claimed
        } else {
            lastWrittenChangeCount = nil
            log.emit(.clipConflict, direction: .recv, reason: .clipboardConflict)
        }
        stateLock.unlock()
        if let claimed {
            onLocalCommitted(claimed)
        }
    }

    // MARK: - Outgoing Streaming

    public func sendLocalClipboard(_ content: ClassifiedClipboard) {
        if isPaused() || !canOperateClipboard() { return }
        let nowSec = MonotonicTime.nowSeconds()

        switch content {
        case .text(let text):
            let data = Data(text.utf8)
            guard Int64(data.count) <= effectiveLimit(for: .text) else { return }
            let hash = PasteboardEngine.sha256Hex(of: data)
            guard loopGuard.shouldSendLocal(fingerprint: hash, nowSec: nowSec) else {
                log.emit(.clipDeduped, direction: .send, kind: .text)
                return
            }
            streamMemory(kind: .text, data: data, sha256: hash, isPassthroughPNG: false)

        case .image(let rawData, let sourceIsPNG):
            do {
                let prepared = try ImageProcessor.shared.prepareOutgoingPNG(rawData: rawData, sourceIsPNG: sourceIsPNG)
                defer { prepared.cleanupIfTemporary() }
                guard prepared.byteSize <= effectiveLimit(for: .image) else {
                    StaticNotifier.notify(.imageRejectedTooLarge, log: log)
                    return
                }
                let (hash, _) = try PasteboardEngine.sha256HexOfFile(path: prepared.path)
                guard loopGuard.shouldSendLocal(fingerprint: hash, nowSec: nowSec) else {
                    log.emit(.clipDeduped, direction: .send, kind: .image)
                    return
                }
                streamSingleFile(kind: .image, path: prepared.path, size: prepared.byteSize, sha256: hash, isPassthroughPNG: prepared.isPassthroughPNG)
            } catch ImageError.dimensionsExceeded, ImageError.inputTooLarge, ImageError.outputTooLarge {
                StaticNotifier.notify(.imageRejectedTooLarge, log: log)
                log.emit(.clipSkip, direction: .send, kind: .image, reason: .imageBomb)
            } catch {
                log.emit(.clipSkip, direction: .send, kind: .image, reason: .imageTranscodeFailed)
            }

        case .files(let paths):
            do {
                let batch = try OutgoingFileValidator.prepareBatch(paths: paths, maxFileBytes: effectiveLimit(for: .files), maxFileCount: config.maxFileCount)
                let manifest = batch.files.map { ClipBeginFile(id: $0.id, name: $0.safeName, size: $0.size, offset: $0.offset) }
                streamFileBatch(files: batch.files, manifest: manifest, totalBytes: batch.totalBytes)
            } catch FileStagingError.directoryRejected {
                StaticNotifier.notify(.directorySkipped, log: log)
                log.emit(.clipSkip, direction: .send, kind: .files, reason: .directoryRejected)
            } catch FileStagingError.fileTooLarge, FileStagingError.tooManyFiles {
                StaticNotifier.notify(.fileRejectedTooLarge, log: log)
                log.emit(.clipSkip, direction: .send, kind: .files, reason: .fileTooLarge)
            } catch {
                log.emit(.clipSkip, direction: .send, kind: .files, reason: .notRegularFile)
            }

        default:
            break
        }
    }

    private func nextSendSlot() -> (gen: UInt64, seq: UInt64, msgID: String, prevMsgID: String?) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let prev = activeSendMsgID
        localSeq &+= 1
        let msgID = UUID().uuidString.lowercased()
        activeSendMsgID = msgID
        cancelSendRequested = false
        return (sessionGen, localSeq, msgID, prev)
    }

    private func clearActiveSendSlot(msgID: String) {
        stateLock.lock()
        if activeSendMsgID == msgID {
            activeSendMsgID = nil
            cancelSendRequested = false
        }
        stateLock.unlock()
    }

    private func isSendCancelled(msgID: String) -> Bool {
        // Never call daemon callbacks (`isPaused`/`canOperateClipboard`) while holding `stateLock`.
        stateLock.lock()
        let locallyCancelled = cancelSendRequested || activeSendMsgID != msgID
        stateLock.unlock()
        if locallyCancelled { return true }
        return isPaused() || !canOperateClipboard()
    }

    private func streamMemory(kind: ClipKind, data: Data, sha256: String, isPassthroughPNG: Bool) {
        let slot = nextSendSlot()
        defer { clearActiveSendSlot(msgID: slot.msgID) }
        if let prev = slot.prevMsgID {
            try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: slot.gen, msg_id: prev, reason_code: LogReason.superseded.rawValue))
        }
        let begin = ClipBeginHeader(session_gen: slot.gen, msg_id: slot.msgID, origin: role.rawValue, seq: slot.seq, kind: kind, total_bytes: Int64(data.count), is_passthrough_png: isPassthroughPNG)
        do {
            try conn.sendFrame(type: .clipBegin, header: begin)
            var off = 0
            var idx: Int64 = 0
            while off < data.count {
                if isSendCancelled(msgID: slot.msgID) {
                    try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: slot.gen, msg_id: slot.msgID, reason_code: LogReason.cancelled.rawValue))
                    return
                }
                let end = min(off + HardCaps.maxChunkPayloadBytes, data.count)
                let slice = data.subdata(in: off..<end)
                try conn.sendFrame(type: .clipChunk, header: ClipChunkHeader(session_gen: slot.gen, msg_id: slot.msgID, chunk_index: idx), payload: slice)
                off = end
                idx += 1
            }
            try conn.sendFrame(type: .clipEnd, header: ClipEndHeader(session_gen: slot.gen, msg_id: slot.msgID, sha256: sha256))
            log.emit(.clipDone, direction: .send, kind: mapLogKind(kind), bytes: Int64(data.count), gen: slot.gen, seq: slot.seq)
        } catch {
            log.emit(.clipCancel, direction: .send, kind: mapLogKind(kind), reason: .ioError, gen: slot.gen)
        }
    }

    private func streamSingleFile(kind: ClipKind, path: String, size: Int64, sha256: String, isPassthroughPNG: Bool) {
        let slot = nextSendSlot()
        defer { clearActiveSendSlot(msgID: slot.msgID) }
        if let prev = slot.prevMsgID {
            try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: slot.gen, msg_id: prev, reason_code: LogReason.superseded.rawValue))
        }
        guard let (fd, _) = try? OutgoingFileValidator.openAndStatRegularFile(path: path) else { return }
        defer { close(fd) }

        let begin = ClipBeginHeader(session_gen: slot.gen, msg_id: slot.msgID, origin: role.rawValue, seq: slot.seq, kind: kind, total_bytes: size, is_passthrough_png: isPassthroughPNG)
        do {
            try conn.sendFrame(type: .clipBegin, header: begin)
            var buf = [UInt8](repeating: 0, count: HardCaps.maxChunkPayloadBytes)
            var idx: Int64 = 0
            while true {
                if isSendCancelled(msgID: slot.msgID) {
                    try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: slot.gen, msg_id: slot.msgID, reason_code: LogReason.cancelled.rawValue))
                    return
                }
                let n = read(fd, &buf, buf.count)
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileStagingError.ioFailed(errno)
                }
                try conn.sendFrame(type: .clipChunk, header: ClipChunkHeader(session_gen: slot.gen, msg_id: slot.msgID, chunk_index: idx), payload: Data(buf[0..<n]))
                idx += 1
            }
            try conn.sendFrame(type: .clipEnd, header: ClipEndHeader(session_gen: slot.gen, msg_id: slot.msgID, sha256: sha256))
            log.emit(.clipDone, direction: .send, kind: mapLogKind(kind), bytes: size, gen: slot.gen, seq: slot.seq)
        } catch {
            try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: slot.gen, msg_id: slot.msgID, reason_code: LogReason.ioError.rawValue))
            log.emit(.clipCancel, direction: .send, kind: mapLogKind(kind), reason: .ioError, gen: slot.gen)
        }
    }

    private func streamFileBatch(files: [OpenedOutgoingFile], manifest: [ClipBeginFile], totalBytes: Int64) {
        let slot = nextSendSlot()
        defer { clearActiveSendSlot(msgID: slot.msgID) }
        if let prev = slot.prevMsgID {
            try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: slot.gen, msg_id: prev, reason_code: LogReason.superseded.rawValue))
        }
        let begin = ClipBeginHeader(session_gen: slot.gen, msg_id: slot.msgID, origin: role.rawValue, seq: slot.seq, kind: .files, total_bytes: totalBytes, files: manifest)
        do {
            try conn.sendFrame(type: .clipBegin, header: begin)
            let totalHasher = CryptoSHA256Box()
            var endFiles: [ClipEndFile] = []
            var pendingBuf = Data()
            var idx: Int64 = 0

            for file in files {
                let fileHash = try OutgoingFileValidator.streamFile(file) { chunk in
                    if isSendCancelled(msgID: slot.msgID) {
                        throw FileStagingError.fileChangedDuringRead
                    }
                    totalHasher.update(data: chunk)
                    pendingBuf.append(chunk)
                    while pendingBuf.count >= HardCaps.maxChunkPayloadBytes {
                        let slice = pendingBuf.prefix(HardCaps.maxChunkPayloadBytes)
                        try conn.sendFrame(type: .clipChunk, header: ClipChunkHeader(session_gen: slot.gen, msg_id: slot.msgID, chunk_index: idx), payload: Data(slice))
                        pendingBuf.removeFirst(HardCaps.maxChunkPayloadBytes)
                        idx += 1
                    }
                }
                endFiles.append(ClipEndFile(id: file.id, sha256: fileHash))
            }
            if !pendingBuf.isEmpty {
                try conn.sendFrame(type: .clipChunk, header: ClipChunkHeader(session_gen: slot.gen, msg_id: slot.msgID, chunk_index: idx), payload: pendingBuf)
            }
            // Deduplicate file batches using canonical fingerprint before committing via CLIP_END.
            let fileHashMap = Dictionary(uniqueKeysWithValues: endFiles.map { ($0.id, $0.sha256) })
            let fpItems = files.map { ($0.safeName, $0.size, fileHashMap[$0.id] ?? "") }
            let fp = PasteboardEngine.canonicalFilesFingerprint(fpItems)
            guard loopGuard.shouldSendLocal(fingerprint: fp, nowSec: MonotonicTime.nowSeconds()) else {
                try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: slot.gen, msg_id: slot.msgID, reason_code: LogReason.deduped.rawValue))
                log.emit(.clipDeduped, direction: .send, kind: .files, gen: slot.gen, seq: slot.seq)
                return
            }
            let totalHash = totalHasher.finalizeHex()
            try conn.sendFrame(type: .clipEnd, header: ClipEndHeader(session_gen: slot.gen, msg_id: slot.msgID, sha256: totalHash, files: endFiles))
            log.emit(.clipDone, direction: .send, kind: .files, bytes: totalBytes, count: files.count, gen: slot.gen, seq: slot.seq)
        } catch {
            try? conn.sendFrame(type: .clipCancel, header: ClipCancelHeader(session_gen: slot.gen, msg_id: slot.msgID, reason_code: LogReason.fileChanged.rawValue))
            log.emit(.clipCancel, direction: .send, kind: .files, reason: .fileChanged, gen: slot.gen)
        }
    }

    private func sendAck(msgID: String, status: AckStatus) {
        stateLock.lock()
        let gen = sessionGen
        stateLock.unlock()
        try? conn.sendFrame(type: .ack, header: AckHeader(session_gen: gen, msg_id: msgID, status: status))
    }

    private func sendReject(msgID: String, reason: LogReason) {
        stateLock.lock()
        let gen = sessionGen
        stateLock.unlock()
        try? conn.sendFrame(type: .reject, header: RejectHeader(session_gen: gen, msg_id: msgID, reason_code: reason.rawValue))
    }

    private func cleanupIncomingLocked() {
        if var inc = incoming {
            cleanupDetached(&inc)
            incoming = nil
        }
    }

    private func cleanupDetached(_ inc: inout IncomingTransfer) {
        if inc.textOrImageFD >= 0 {
            close(inc.textOrImageFD)
            inc.textOrImageFD = -1
        }
        if let p = inc.textOrImageTempPath {
            _ = unlink(p)
            inc.textOrImageTempPath = nil
        }
        inc.batchWriter?.abortAndDelete()
    }

    public func clearCallbacks() {
        onPauseReceived = { _ in }
        onPauseAckReceived = { _ in }
        onResumeReceived = { _ in }
        onResumeAckReceived = { _ in }
        onPolicyUpdateReceived = { _ in }
        onPolicyAckReceived = { _ in }
        onHelloReceived = { _ in }
        onLocalCommitted = { _ in }
        canOperateClipboard = { false }
        isPaused = { true }
    }

    private func mapLogKind(_ k: ClipKind) -> LogClipKind {
        switch k {
        case .text: return .text
        case .image: return .image
        case .files: return .files
        }
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < raw.count {
                let n = write(fd, base.advanced(by: off), raw.count - off)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    throw FileStagingError.ioFailed(errno)
                }
                off += n
            }
        }
    }
}

private final class CryptoSHA256Box {
    private var hasher = SHA256()
    func update(data: Data) { hasher.update(data: data) }
    func finalizeHex() -> String {
        hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
