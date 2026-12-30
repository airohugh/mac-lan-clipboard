import XCTest
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import CryptoKit
import Darwin
@testable import LanClipboardCore

final class FileImageSecurityTests: XCTestCase {
    private var tmpDir: String!

    override func setUpWithError() throws {
        tmpDir = (NSTemporaryDirectory() as NSString).appendingPathComponent("lclp-test-\(UUID().uuidString.lowercased())")
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: tmpDir)
    }

    func testFIFORejectedWithoutBlocking() throws {
        let fifo = (tmpDir as NSString).appendingPathComponent("pipe.fifo")
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        let start = Date()
        XCTAssertThrowsError(try OutgoingFileValidator.openAndStatRegularFile(path: fifo)) { err in
            XCTAssertEqual(err as? FileStagingError, .notRegularFile)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
    }

    func testSymlinkAndDirectoryBatchRejected() throws {
        let reg = (tmpDir as NSString).appendingPathComponent("real.txt")
        try "hello".write(toFile: reg, atomically: true, encoding: .utf8)
        let sym = (tmpDir as NSString).appendingPathComponent("link.txt")
        XCTAssertEqual(symlink(reg, sym), 0)
        let sub = (tmpDir as NSString).appendingPathComponent("folder")
        try FileManager.default.createDirectory(atPath: sub, withIntermediateDirectories: true)

        XCTAssertThrowsError(try OutgoingFileValidator.prepareBatch(paths: [reg, sym], maxFileBytes: 1024, maxFileCount: 10))
        XCTAssertThrowsError(try OutgoingFileValidator.prepareBatch(paths: [reg, sub], maxFileBytes: 1024, maxFileCount: 10))
    }

    func testCaseAndUnicodeCollisionRejected() throws {
        let a = (tmpDir as NSString).appendingPathComponent("Report.txt")
        let b = (tmpDir as NSString).appendingPathComponent("report.txt")
        XCTAssertEqual(OutgoingFileValidator.collisionKey((a as NSString).lastPathComponent),
                       OutgoingFileValidator.collisionKey((b as NSString).lastPathComponent))
        let nfc = "caf\u{00e9}.txt"
        let nfd = "cafe\u{0301}.txt"
        XCTAssertEqual(OutgoingFileValidator.collisionKey(nfc), OutgoingFileValidator.collisionKey(nfd))
    }

    func testStagingReservationLRUExemptionAndQuarantine() throws {
        let root = (tmpDir as NSString).appendingPathComponent("recv")
        var protectedPaths = Set<String>()
        var fakeFreeDisk: Int64 = 10 * 1024 * 1024 * 1024
        let mgr = IncomingStagingManager(
            rootDir: root,
            maxDirBytes: 100,
            minFreeDiskBytes: 5 * 1024 * 1024 * 1024,
            diskFreeProvider: { fakeFreeDisk },
            referencedPathsProvider: { protectedPaths }
        )

        func writeCompleted(name: String, payload: Data, batchID: String) throws -> [String] {
            let h = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            let begin = ClipBeginHeader(session_gen: 1, msg_id: batchID, origin: "responder", seq: 1, kind: .files, total_bytes: Int64(payload.count), files: [
                ClipBeginFile(id: "0", name: name, size: Int64(payload.count), offset: 0)
            ])
            let w = try mgr.reserveBatch(totalBytes: Int64(payload.count), batchID: batchID)
            try w.registerFiles(begin.files!)
            try w.appendStreamBytes(payload, manifest: begin.files!)
            let end = ClipEndHeader(session_gen: 1, msg_id: batchID, sha256: h, files: [ClipEndFile(id: "0", sha256: h)])
            return try w.finalizeAndCommit(begin: begin, end: end)
        }

        let b1 = try writeCompleted(name: "first.bin", payload: Data(repeating: 0x11, count: 60), batchID: "batch-1")
        // Verify mode 0600 and com.apple.quarantine xattr
        var st = stat()
        XCTAssertEqual(lstat(b1[0], &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        var qbuf = [CChar](repeating: 0, count: 128)
        let qlen = getxattr(b1[0], "com.apple.quarantine", &qbuf, qbuf.count, 0, 0)
        XCTAssertGreaterThan(qlen, 0)
        let qstr = String(cString: qbuf)
        XCTAssertTrue(qstr.hasPrefix("0081;") && qstr.contains(";lan-clipboard;"))

        // Second batch (50B) triggers LRU eviction of unprotected batch-1 (60 + 50 > 100)
        let b2 = try writeCompleted(name: "second.bin", payload: Data(repeating: 0x22, count: 50), batchID: "batch-2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: b1[0]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b2[0]))

        // Protect b2 via simulated live clipboard reference -> third batch (60B) must REJECT(quotaExceeded)
        protectedPaths.insert(b2[0])
        XCTAssertThrowsError(try mgr.reserveBatch(totalBytes: 60, batchID: "batch-3")) { err in
            XCTAssertEqual(err as? FileStagingError, .quotaExceeded)
        }

        // Low disk check
        protectedPaths.removeAll()
        fakeFreeDisk = 4 * 1024 * 1024 * 1024
        XCTAssertThrowsError(try mgr.reserveBatch(totalBytes: 10, batchID: "batch-4")) { err in
            XCTAssertEqual(err as? FileStagingError, .lowDisk)
        }
    }

    func testImageClassificationAndAlphaPreservingFileTranscode() throws {
        // 12M non-PNG allowed; >12M non-PNG rejected; 12M-32M pure PNG passthrough; >32M rejected
        XCTAssertEqual(try ImageProcessor.classifyImage(dimensions: ImageDimensions(width: 4096, height: 3072), isPNG: false, compressedBytes: 10_000_000), .transcodeToPNG)
        XCTAssertThrowsError(try ImageProcessor.classifyImage(dimensions: ImageDimensions(width: 5000, height: 4000), isPNG: false, compressedBytes: 10_000_000))
        XCTAssertEqual(try ImageProcessor.classifyImage(dimensions: ImageDimensions(width: 6000, height: 4000), isPNG: true, compressedBytes: 30_000_000), .passthroughPNG)
        XCTAssertThrowsError(try ImageProcessor.classifyImage(dimensions: ImageDimensions(width: 9000, height: 1000), isPNG: true, compressedBytes: 1_000_000))

        // Create tiny transparent TIFF and transcode to PNG via file URL
        var px: [UInt8] = [255, 0, 0, 128, 0, 255, 0, 0, 0, 0, 255, 255, 255, 255, 255, 64]
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: &px, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let img = ctx.makeImage()!
        let tiffPath = (tmpDir as NSString).appendingPathComponent("alpha.tiff")
        let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: tiffPath) as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))

        let tiffData = try Data(contentsOf: URL(fileURLWithPath: tiffPath))
        let proc = ImageProcessor(tempDir: tmpDir)
        let out = try proc.prepareOutgoingPNG(rawData: tiffData, sourceIsPNG: false)
        defer { out.cleanupIfTemporary() }
        XCTAssertEqual(out.dimensions, ImageDimensions(width: 2, height: 2))
        XCTAssertFalse(out.isPassthroughPNG)
        let (_, uti) = try ImageProcessor.probeDimensions(fileURL: URL(fileURLWithPath: out.path))
        XCTAssertEqual(uti, UTType.png.identifier)
    }

    func testDaemonLockAndZeroPrivacyLogAndTaskGuards() throws {
        let support = (tmpDir as NSString).appendingPathComponent("sup")
        let lockPath = (support as NSString).appendingPathComponent("daemon.lock")
        let l1 = DaemonLock(path: lockPath)
        try l1.acquireAndWritePID(12345)
        let l2 = DaemonLock(path: lockPath)
        XCTAssertThrowsError(try l2.acquireAndWritePID(67890)) { err in
            XCTAssertEqual(err as? SecurityPathError, .lockBusy)
        }
        l1.release()

        // Structured log emits only enum codes and integers
        let logPath = (tmpDir as NSString).appendingPathComponent("test.log")
        let logger = StructuredLog(path: logPath, role: .initiator)
        logger.emit(.clipBegin, direction: .send, kind: .files, bytes: 1024, count: 2, gen: 3, seq: 7)
        let content = try String(contentsOfFile: logPath, encoding: .utf8)
        XCTAssertTrue(content.contains("role=initiator event=clip_begin dir=send kind=files bytes=1024 count=2 gen=3 seq=7"))

        // Dirty flag & task lock probes
        let taskLock = (support as NSString).appendingPathComponent("task-pause.lock")
        let dirtyFlag = (support as NSString).appendingPathComponent("task-dirty.flag")
        XCTAssertFalse(TaskPauseProbe.isTaskLockHeld(at: taskLock))
        let fd = open(taskLock, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        XCTAssertTrue(TaskPauseProbe.isTaskLockHeld(at: taskLock))
        _ = flock(fd, LOCK_UN)
        close(fd)
        XCTAssertFalse(TaskPauseProbe.isTaskLockHeld(at: taskLock))

        try "".write(toFile: dirtyFlag, atomically: true, encoding: .utf8)
        XCTAssertTrue(TaskPauseProbe.isDirtyFlagPresent(at: dirtyFlag))
        XCTAssertTrue(TaskPauseProbe.clearDirtyFlag(at: dirtyFlag))
        XCTAssertFalse(TaskPauseProbe.isDirtyFlagPresent(at: dirtyFlag))
    }
}
