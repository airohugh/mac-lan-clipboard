import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import Darwin
import LanClipboardCore

// Standalone zero-dependency test runner (runs on macOS CommandLineTools without Xcode XCTest.framework).

private var passed = 0
private var failed = 0

private func check(_ cond: @autoclosure () throws -> Bool, _ msg: String, line: Int = #line) rethrows {
    if try cond() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [L\(line)]: \(msg)\n", stderr)
    }
}

private func checkThrows(_ block: () throws -> Void, _ msg: String, line: Int = #line) {
    do {
        try block()
        failed += 1
        fputs("FAIL [L\(line)]: expected throw — \(msg)\n", stderr)
    } catch {
        passed += 1
    }
}

private func validConfigJSON(overrides: [String: Any] = [:]) -> Data {
    var d: [String: Any] = [
        "role": "initiator",
        "mode": "lan_only",
        "peer_tailscale_ip": "203.0.113.2",
        "peer_user": "peeruser",
        "identity_file": "/tmp/fake_key",
        "known_hosts_file": "/tmp/fake_known_hosts",
        "host_key_alias": "responder",
        "trusted_lan_cidrs": ["192.0.2.0/24"],
        "remote_bin": "/Users/peeruser/bin/lan-clipboard",
        "allow_remote_default_min": 120,
        "allow_remote_max_min": 480,
        "poll_ms": 250,
        "stable_delay_ms": 250,
        "max_text_mb": 10,
        "max_image_mb": 50,
        "max_file_mb": 100,
        "max_file_count": 200,
        "downloads_subdir": "Downloads/lan-clipboard",
        "max_dir_mb": 500,
        "min_free_disk_gb": 5,
        "support_subdir": "Library/Application Support/lan-clipboard",
    ]
    for (k, v) in overrides { d[k] = v }
    return try! JSONSerialization.data(withJSONObject: d)
}

func runConfigAndNetworkTests() throws {
    let cfg = try AppConfig.parse(data: validConfigJSON(), home: "/Users/test", checkSymlinksOnSSHFiles: false)
    check(cfg.isTrustedLanIP("192.0.2.10"), "trusted LAN IP accepted")
    check(!cfg.isTrustedLanIP("198.51.100.20"), "unconfigured subnet rejected")
    check(!cfg.isTrustedLanIP("203.0.113.10"), "public IP rejected")

    checkThrows({ _ = try AppConfig.parse(data: validConfigJSON(overrides: ["peer_tailscale_ip": "-oProxyCommand=id"]), home: "/Users/test", checkSymlinksOnSSHFiles: false) }, "leading dash IP")
    checkThrows({ _ = try AppConfig.parse(data: validConfigJSON(overrides: ["peer_user": "-root"]), home: "/Users/test", checkSymlinksOnSSHFiles: false) }, "leading dash user")
    checkThrows({ _ = try AppConfig.parse(data: validConfigJSON(overrides: ["downloads_subdir": "../escape"]), home: "/Users/test", checkSymlinksOnSSHFiles: false) }, "path traversal")
    checkThrows({ _ = try AppConfig.parse(data: validConfigJSON(overrides: ["downloads_subdir": "/tmp/abs"]), home: "/Users/test", checkSymlinksOnSSHFiles: false) }, "absolute subdir")
    checkThrows({ _ = try AppConfig.parse(data: validConfigJSON(overrides: ["max_file_mb": 200]), home: "/Users/test", checkSymlinksOnSSHFiles: false) }, "over hard cap file mb")
    checkThrows({ _ = try AppConfig.parse(data: validConfigJSON(overrides: ["max_file_count": 201]), home: "/Users/test", checkSymlinksOnSSHFiles: false) }, "over hard cap file count")
    checkThrows({ _ = try AppConfig.parse(data: validConfigJSON(overrides: ["allow_remote_max_min": 500]), home: "/Users/test", checkSymlinksOnSSHFiles: false) }, "over hard cap allow_remote")

    let args = SSHCommandBuilder.arguments(for: cfg)
    check(args.first == "-F" && args[1] == "/dev/null", "ssh isolates config with -F /dev/null")
    check(args.contains("ProxyCommand=none") && args.contains("ProxyJump=none") && args.contains("RemoteCommand=none"), "ssh disables proxy/remote exec")
    check(args.contains("UserKnownHostsFile=/tmp/fake_known_hosts"), "ssh pins known_hosts")
    check(Array(args.suffix(4)) == ["--", "203.0.113.2", "'/Users/peeruser/bin/lan-clipboard'", "--bridge"], "ssh target pinned and remote_bin quoted")

    let j1 = #"{"Peer":{"n":{"TailscaleIPs":["203.0.113.2"],"CurAddr":"192.0.2.10:41641","Online":true}}}"#.data(using: .utf8)!
    check(TailscaleProbe.extractPeerCurAddrIP(jsonData: j1, peerTailscaleIP: "203.0.113.2") == "192.0.2.10", "extract IPv4 CurAddr")
    let jOff = #"{"Peer":{"n":{"TailscaleIPs":["203.0.113.2"],"CurAddr":"192.0.2.10:41641","Online":false}}}"#.data(using: .utf8)!
    check(TailscaleProbe.extractPeerCurAddrIP(jsonData: jOff, peerTailscaleIP: "203.0.113.2") == nil, "offline peer nil")
    let j6 = #"{"Peer":{"n":{"TailscaleIPs":["203.0.113.2"],"CurAddr":"[2001:db8::1]:41641","Online":true}}}"#.data(using: .utf8)!
    check(TailscaleProbe.extractPeerCurAddrIP(jsonData: j6, peerTailscaleIP: "203.0.113.2") == "2001:db8::1", "extract IPv6 CurAddr")
}

func runProtocolTests() throws {
    var beginFiles: [ClipBeginFile] = []
    var endFiles: [ClipEndFile] = []
    var offset: Int64 = 0
    let fakeHash = String(repeating: "a", count: 64)
    let longName = String(repeating: "x", count: 255)
    for i in 0..<200 {
        beginFiles.append(ClipBeginFile(id: "\(i)", name: longName, size: 10, offset: offset))
        endFiles.append(ClipEndFile(id: "\(i)", sha256: fakeHash))
        offset += 10
    }
    let begin = ClipBeginHeader(session_gen: 1, msg_id: "m1", origin: "initiator", seq: 1, kind: .files, total_bytes: offset, files: beginFiles)
    let beginFrame = try FrameCodec.encodeFrame(type: .clipBegin, header: begin)
    check(beginFrame.count > FrameProtocol.prefixLength && beginFrame.count < HardCaps.maxBeginHeaderBytes + 64, "200 long names fit BEGIN 256KB")
    try FrameCodec.validateClipBegin(begin, maxBytes: HardCaps.maxFileBytes, maxFileCount: 200)

    let end = ClipEndHeader(session_gen: 1, msg_id: "m1", sha256: fakeHash, files: endFiles)
    let endFrame = try FrameCodec.encodeFrame(type: .clipEnd, header: end)
    check(endFrame.count > 16_384 && endFrame.count < 65_536, "200 items END exceeds 16KB and fits 64KB")

    checkThrows({ _ = try FrameCodec.encodePrefix(type: .ping, headerLength: 16_385, payloadLength: 0) }, "control hdr > 16KB")
    checkThrows({ _ = try FrameCodec.encodePrefix(type: .ping, headerLength: 10, payloadLength: 1) }, "control payload != 0")
    checkThrows({ _ = try FrameCodec.encodePrefix(type: .clipBegin, headerLength: 10, payloadLength: 1) }, "begin payload != 0")
    checkThrows({ _ = try FrameCodec.encodePrefix(type: .clipEnd, headerLength: 65_537, payloadLength: 0) }, "end hdr > 64KB")
    checkThrows({ _ = try FrameCodec.encodePrefix(type: .clipChunk, headerLength: 10, payloadLength: 262_145) }, "chunk > 256KB")

    var bad = try FrameCodec.encodePrefix(type: .ping, headerLength: 10, payloadLength: 0)
    bad[0] = 0x00
    checkThrows({ _ = try FrameCodec.parsePrefix(bad) }, "bad magic rejected")

    let floatJSON = #"{"session_gen":1,"msg_id":"m","origin":"initiator","seq":1,"kind":"files","total_bytes":10.5,"files":[{"id":"0","name":"a.txt","size":10.5,"offset":0}]}"#.data(using: .utf8)!
    checkThrows({ _ = try FrameCodec.decodeClipBeginStrict(floatJSON) }, "float size rejected")
    let negJSON = #"{"session_gen":1,"msg_id":"m","origin":"initiator","seq":1,"kind":"files","total_bytes":-1,"files":[{"id":"0","name":"a.txt","size":-1,"offset":0}]}"#.data(using: .utf8)!
    checkThrows({ _ = try FrameCodec.decodeClipBeginStrict(negJSON) }, "negative size rejected")

    try FrameCodec.validateChunk(expectedIndex: 0, chunkIndex: 0, payloadLength: 262_144, receivedSoFar: 0, totalBytes: 300_000)
    checkThrows({ try FrameCodec.validateChunk(expectedIndex: 1, chunkIndex: 2, payloadLength: 100, receivedSoFar: 262_144, totalBytes: 300_000) }, "out-of-order chunk")
    checkThrows({ try FrameCodec.validateChunk(expectedIndex: 0, chunkIndex: 0, payloadLength: 100, receivedSoFar: 0, totalBytes: 300_000) }, "non-final short chunk")

    let h = String(repeating: "b", count: 64)
    let b2 = ClipBeginHeader(session_gen: 1, msg_id: "m1", origin: "initiator", seq: 1, kind: .files, total_bytes: 10, files: [
        ClipBeginFile(id: "0", name: "a.txt", size: 6, offset: 0),
        ClipBeginFile(id: "1", name: "b.txt", size: 4, offset: 6),
    ])
    let eGood = ClipEndHeader(session_gen: 1, msg_id: "m1", sha256: h, files: [ClipEndFile(id: "0", sha256: h), ClipEndFile(id: "1", sha256: h)])
    checkThrows({ try FrameCodec.validateClipEnd(begin: b2, end: eGood, receivedTotal: 9, actualFileSizes: ["0": 6, "1": 3], actualTotalSHA256: h, actualFileSHA256s: ["0": h, "1": h]) }, "short total rejected")
    let eDup = ClipEndHeader(session_gen: 1, msg_id: "m1", sha256: h, files: [ClipEndFile(id: "0", sha256: h), ClipEndFile(id: "0", sha256: h)])
    checkThrows({ try FrameCodec.validateClipEnd(begin: b2, end: eDup, receivedTotal: 10, actualFileSizes: ["0": 6, "1": 4], actualTotalSHA256: h, actualFileSHA256s: ["0": h, "1": h]) }, "dup END ID rejected")
    try FrameCodec.validateClipEnd(begin: b2, end: eGood, receivedTotal: 10, actualFileSizes: ["0": 6, "1": 4], actualTotalSHA256: h, actualFileSHA256s: ["0": h, "1": h])
    passed += 1
}

func runStateMachineTests() {
    var gate = LanGateStateMachine(awayThreshold: 4, inLanThreshold: 2, defaultOverrideMinutes: 120, maxOverrideMinutes: 480)
    _ = gate.ingestSample(isTrustedLan: true, nowSec: 0)
    check(gate.stableLan == .away && !gate.canSendClipboard(nowSec: 0), "1st lan sample still away")
    _ = gate.ingestSample(isTrustedLan: true, nowSec: 5)
    check(gate.stableLan == .inLan && gate.canSendClipboard(nowSec: 5), "2nd lan sample enters LAN")

    let r1 = gate.ingestSample(isTrustedLan: false, nowSec: 10)
    check(gate.stableLan == .inLan && !gate.canSendClipboard(nowSec: 10) && !r1.tearDownTunnel, "1st away freezes outbound immediately")
    _ = gate.ingestSample(isTrustedLan: false, nowSec: 15)
    _ = gate.ingestSample(isTrustedLan: false, nowSec: 20)
    let r4 = gate.ingestSample(isTrustedLan: false, nowSec: 25)
    check(gate.stableLan == .away && r4.tearDownTunnel, "4th away tears down tunnel")

    _ = gate.setRemoteOverride(minutes: 1, nowSec: 30)
    check(gate.wantTunnel(nowSec: 89), "override keeps tunnel up")
    let exp = gate.evaluateExpiry(nowSec: 91)
    check(exp.didExpire && !exp.switchToLanMode && !gate.wantTunnel(nowSec: 91), "override expiry tears down away tunnel")

    var g2 = LanGateStateMachine()
    _ = g2.ingestSample(isTrustedLan: true, nowSec: 0)
    _ = g2.ingestSample(isTrustedLan: true, nowSec: 5)
    _ = g2.setRemoteOverride(minutes: 1, nowSec: 10)
    let e2 = g2.evaluateExpiry(nowSec: 71)
    check(e2.didExpire && e2.switchToLanMode && g2.wantTunnel(nowSec: 71), "in-LAN expiry switches to lan mode")

    var pc = PauseCoordinator()
    let t1 = pc.addToken("cli-1", ttlSec: 60, nowSec: 0)
    check(t1.enteredPause && t1.pauseGen == 1, "enter pause bumps pauseGen")
    _ = pc.updateExternalGuards(lockHeld: true, dirtyPresent: true, nowSec: 5)
    check(pc.removeToken("cli-1", nowSec: 6).stillPaused, "token release keeps lock/dirty paused")
    check(!pc.updateExternalGuards(lockHeld: false, dirtyPresent: true, nowSec: 7).readyToResume, "unlock keeps dirty paused")
    check(pc.updateExternalGuards(lockHeld: false, dirtyPresent: false, nowSec: 8).readyToResume, "clearing dirty enables resume")

    let prop = pc.beginResumeHandshake(currentSessionGen: 5)!
    check(prop.currentSessionGen == 5 && prop.nextSessionGen == 6, "resume proposes next_session_gen")
    check(pc.isTrafficBlocked && !pc.isPaused, "traffic stays blocked while RESUME handshake pending")
    check(pc.updateExternalGuards(lockHeld: true, dirtyPresent: false, nowSec: 9).enteredPause, "re-pause aborts resume")
    check(pc.completeResumeHandshake(ackSessionGen: 5, ackNextSessionGen: 6) == nil, "stale resume ACK rejected")
    check(pc.updateExternalGuards(lockHeld: false, dirtyPresent: false, nowSec: 10).readyToResume, "ready after second unlock")
    let prop2 = pc.beginResumeHandshake(currentSessionGen: 5)!
    check(pc.completeResumeHandshake(ackSessionGen: prop2.currentSessionGen, ackNextSessionGen: prop2.nextSessionGen) == 6, "clean resume completes")

    // Pure task-lock pause barrier (TASK_PAUSE_BARRIER) adds no lingering token; unlock immediately triggers readyToResume
    var pcLockOnly = PauseCoordinator()
    let lp = pcLockOnly.updateExternalGuards(lockHeld: true, dirtyPresent: false, nowSec: 20)
    check(lp.enteredPause && pcLockOnly.activeTokens.isEmpty && pcLockOnly.isPaused, "pure task lock pause adds no token")
    let lu = pcLockOnly.updateExternalGuards(lockHeld: false, dirtyPresent: false, nowSec: 21)
    check(lu.readyToResume && !pcLockOnly.isPaused, "unlocking task lock immediately readies resume")

    let lg = LoopGuard(windowSeconds: 5.0)
    lg.switchSessionGen(1)
    check(lg.shouldAcceptIncoming(sessionGen: 1, origin: "responder", seq: 1, fingerprint: "h1", nowSec: 0), "accept valid incoming")
    check(!lg.shouldAcceptIncoming(sessionGen: 0, origin: "responder", seq: 2, fingerprint: "h2", nowSec: 0), "reject stale gen")
    check(!lg.shouldAcceptIncoming(sessionGen: 1, origin: "responder", seq: 1, fingerprint: "h1", nowSec: 0), "reject dup key")
    check(!lg.shouldSendLocal(fingerprint: "h1", nowSec: 4.0), "5s fingerprint dedup")
    check(lg.shouldSendLocal(fingerprint: "h1", nowSec: 5.1), "after 5s allowed")
    lg.switchSessionGen(2)
    check(lg.shouldAcceptIncoming(sessionGen: 2, origin: "responder", seq: 1, fingerprint: "h1", nowSec: 6.0), "session switch resets keys")
    check(ConcurrencyArbiter.shouldAcceptIncomingOverLocalChange(localRole: .initiator, incomingOrigin: "responder"), "responder beats initiator")
    check(!ConcurrencyArbiter.shouldAcceptIncomingOverLocalChange(localRole: .responder, incomingOrigin: "initiator"), "initiator loses to responder")
}

func runFileImageSecurityTests() throws {
    let tmpDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("lclp-st-\(UUID().uuidString.lowercased())")
    try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(atPath: tmpDir) }

    // FIFO rejected immediately without blocking
    let fifo = (tmpDir as NSString).appendingPathComponent("pipe.fifo")
    check(mkfifo(fifo, 0o600) == 0, "mkfifo created")
    let t0 = Date()
    checkThrows({ _ = try OutgoingFileValidator.openAndStatRegularFile(path: fifo) }, "FIFO rejected")
    check(Date().timeIntervalSince(t0) < 0.5, "FIFO rejection non-blocking")

    // Symlink & dir batch rejection
    let reg = (tmpDir as NSString).appendingPathComponent("real.txt")
    try "hello".write(toFile: reg, atomically: true, encoding: .utf8)
    let sym = (tmpDir as NSString).appendingPathComponent("link.txt")
    check(symlink(reg, sym) == 0, "symlink created")
    let sub = (tmpDir as NSString).appendingPathComponent("folder")
    try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)
    checkThrows({ _ = try OutgoingFileValidator.prepareBatch(paths: [reg, sym], maxFileBytes: 1024, maxFileCount: 10) }, "symlink cancels batch")
    checkThrows({ _ = try OutgoingFileValidator.prepareBatch(paths: [reg, sub], maxFileBytes: 1024, maxFileCount: 10) }, "dir cancels batch")

    // Reserved staging marker filenames must be rejected
    checkThrows({ _ = try OutgoingFileValidator.sanitizeFileName(".lclp-incomplete") }, "reject .lclp-incomplete filename")
    checkThrows({ _ = try OutgoingFileValidator.sanitizeFileName(".lclp-batch") }, "reject .lclp-batch filename")

    // Case & NFC/NFD collision
    check(OutgoingFileValidator.collisionKey("Report.txt") == OutgoingFileValidator.collisionKey("report.txt"), "case collision key")
    check(OutgoingFileValidator.collisionKey("caf\u{00e9}.txt") == OutgoingFileValidator.collisionKey("cafe\u{0301}.txt"), "NFC/NFD collision key")

    // Staging reservation + LRU + clipboard exemption + quarantine xattr + low disk
    let root = (tmpDir as NSString).appendingPathComponent("recv")
    var protectedPaths = Set<String>()
    var fakeFreeDisk: Int64 = 10 * 1024 * 1024 * 1024
    let mgr = IncomingStagingManager(rootDir: root, maxDirBytes: 100, minFreeDiskBytes: 5 * 1024 * 1024 * 1024, diskFreeProvider: { fakeFreeDisk }, referencedPathsProvider: { protectedPaths })
    func writeDone(_ name: String, _ payload: Data, _ bid: String) throws -> [String] {
        let h = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let b = ClipBeginHeader(session_gen: 1, msg_id: bid, origin: "responder", seq: 1, kind: .files, total_bytes: Int64(payload.count), files: [ClipBeginFile(id: "0", name: name, size: Int64(payload.count), offset: 0)])
        let w = try mgr.reserveBatch(totalBytes: Int64(payload.count), batchID: bid)
        try w.registerFiles(b.files!)
        try w.appendStreamBytes(payload, manifest: b.files!)
        let e = ClipEndHeader(session_gen: 1, msg_id: bid, sha256: h, files: [ClipEndFile(id: "0", sha256: h)])
        return try w.finalizeAndCommit(begin: b, end: e)
    }

    let b1 = try writeDone("first.bin", Data(repeating: 0x11, count: 60), "batch-1")
    var st = stat()
    check(lstat(b1[0], &st) == 0 && (st.st_mode & 0o777) == 0o600, "received file mode 0600")
    var qbuf = [CChar](repeating: 0, count: 128)
    let qlen = getxattr(b1[0], "com.apple.quarantine", &qbuf, qbuf.count, 0, 0)
    let qstr = String(cString: qbuf)
    check(qlen > 0 && qstr.hasPrefix("0081;") && qstr.contains(";lan-clipboard;"), "quarantine xattr valid")

    let b2 = try writeDone("second.bin", Data(repeating: 0x22, count: 50), "batch-2")
    check(!FileManager.default.fileExists(atPath: b1[0]) && FileManager.default.fileExists(atPath: b2[0]), "LRU evicted batch-1 on projected overflow")

    // Unmarked directory under rootDir must NEVER be evicted by LRU even when protectedPaths is set
    let foreignDir = (root as NSString).appendingPathComponent("user-dir")
    try FileManager.default.createDirectory(atPath: foreignDir, withIntermediateDirectories: true)
    let foreignFile = (foreignDir as NSString).appendingPathComponent("keep.txt")
    try Data(repeating: 0x33, count: 20).write(to: URL(fileURLWithPath: foreignFile))

    protectedPaths.insert(b2[0])
    checkThrows({ _ = try mgr.reserveBatch(totalBytes: 60, batchID: "batch-3") }, "protected batch blocks eviction -> quotaExceeded")
    check(FileManager.default.fileExists(atPath: foreignFile), "LRU never evicts unmarked directories")
    try? FileManager.default.removeItem(atPath: foreignDir)
    protectedPaths.removeAll()
    fakeFreeDisk = 4 * 1024 * 1024 * 1024
    checkThrows({ _ = try mgr.reserveBatch(totalBytes: 10, batchID: "batch-4") }, "low disk rejects")

    // Image classification + alpha-preserving file URL transcode
    try check(ImageProcessor.classifyImage(dimensions: ImageDimensions(width: 4096, height: 3072), isPNG: false, compressedBytes: 10_000_000) == .transcodeToPNG, "12M jpeg transcode allowed")
    checkThrows({ _ = try ImageProcessor.classifyImage(dimensions: ImageDimensions(width: 5000, height: 4000), isPNG: false, compressedBytes: 10_000_000) }, ">12M jpeg rejected")
    try check(ImageProcessor.classifyImage(dimensions: ImageDimensions(width: 6000, height: 4000), isPNG: true, compressedBytes: 30_000_000) == .passthroughPNG, "24M png passthrough allowed")
    checkThrows({ _ = try ImageProcessor.classifyImage(dimensions: ImageDimensions(width: 9000, height: 1000), isPNG: true, compressedBytes: 1_000_000) }, ">8192 png rejected")

    var px: [UInt8] = [255, 0, 0, 128, 0, 255, 0, 0, 0, 0, 255, 255, 255, 255, 255, 64]
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: &px, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let img = ctx.makeImage()!
    let tiffPath = (tmpDir as NSString).appendingPathComponent("alpha.tiff")
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: tiffPath) as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    check(CGImageDestinationFinalize(dest), "alpha tiff created")
    let out = try ImageProcessor(tempDir: tmpDir).prepareOutgoingPNG(rawData: try Data(contentsOf: URL(fileURLWithPath: tiffPath)), sourceIsPNG: false)
    defer { out.cleanupIfTemporary() }
    let (_, uti) = try ImageProcessor.probeDimensions(fileURL: URL(fileURLWithPath: out.path))
    check(uti == UTType.png.identifier && !out.isPassthroughPNG, "tiff transcoded to png via file URL")

    // Lock, zero-privacy log, dirty flag
    let support = (tmpDir as NSString).appendingPathComponent("sup")
    let l1 = DaemonLock(path: (support as NSString).appendingPathComponent("daemon.lock"))
    try l1.acquireAndWritePID(12345)
    let l2 = DaemonLock(path: (support as NSString).appendingPathComponent("daemon.lock"))
    checkThrows({ try l2.acquireAndWritePID(67890) }, "second daemon lock rejected")
    l1.release()

    let logPath = (tmpDir as NSString).appendingPathComponent("test.log")
    StructuredLog(path: logPath, role: .initiator).emit(.clipBegin, direction: .send, kind: .files, bytes: 1024, count: 2, gen: 3, seq: 7)
    let logStr = try String(contentsOfFile: logPath, encoding: .utf8)
    check(logStr.contains("role=initiator event=clip_begin dir=send kind=files bytes=1024 count=2 gen=3 seq=7"), "structured log format")

    let taskLock = (support as NSString).appendingPathComponent("task-pause.lock")
    let dirtyFlag = (support as NSString).appendingPathComponent("task-dirty.flag")
    check(!TaskPauseProbe.isTaskLockHeld(at: taskLock), "task lock free")
    let fd = open(taskLock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    check(flock(fd, LOCK_EX | LOCK_NB) == 0, "acquire task lock")
    check(TaskPauseProbe.isTaskLockHeld(at: taskLock), "task lock detected held")
    _ = flock(fd, LOCK_UN); close(fd)
    check(!TaskPauseProbe.isTaskLockHeld(at: taskLock), "task lock detected free")

    try "".write(toFile: dirtyFlag, atomically: true, encoding: .utf8)
    check(TaskPauseProbe.isDirtyFlagPresent(at: dirtyFlag), "dirty flag present")
    check(TaskPauseProbe.clearDirtyFlag(at: dirtyFlag) && !TaskPauseProbe.isDirtyFlagPresent(at: dirtyFlag), "dirty flag cleared")
}

do {
    try runConfigAndNetworkTests()
    try runProtocolTests()
    runStateMachineTests()
    try runFileImageSecurityTests()
    print("SWIFT_TESTS_SUMMARY passed=\(passed) failed=\(failed)")
    exit(failed == 0 ? 0 : 1)
} catch {
    fputs("FATAL TEST ERROR: \(error)\n", stderr)
    exit(2)
}
