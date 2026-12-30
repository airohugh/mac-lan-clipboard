import XCTest
import Foundation
@testable import LanClipboardCore

final class ProtocolTests: XCTestCase {
    func test200LongFileNamesBeginAndEndHeadersFitCaps() throws {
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
        XCTAssertGreaterThan(beginFrame.count, FrameProtocol.prefixLength)
        try FrameCodec.validateClipBegin(begin, maxBytes: HardCaps.maxFileBytes, maxFileCount: 200)

        let end = ClipEndHeader(session_gen: 1, msg_id: "m1", sha256: fakeHash, files: endFiles)
        let endFrame = try FrameCodec.encodeFrame(type: .clipEnd, header: end)
        XCTAssertGreaterThan(endFrame.count, 16_384) // Proves why 64KB cap was required!
        XCTAssertLessThan(endFrame.count, 65_536)
    }

    func testRejectsOversizedHeadersAndControlPayloads() throws {
        XCTAssertThrowsError(try FrameCodec.encodePrefix(type: .ping, headerLength: 16_385, payloadLength: 0))
        XCTAssertThrowsError(try FrameCodec.encodePrefix(type: .ping, headerLength: 10, payloadLength: 1))
        XCTAssertThrowsError(try FrameCodec.encodePrefix(type: .clipBegin, headerLength: 10, payloadLength: 1))
        XCTAssertThrowsError(try FrameCodec.encodePrefix(type: .clipEnd, headerLength: 65_537, payloadLength: 0))
        XCTAssertThrowsError(try FrameCodec.encodePrefix(type: .clipChunk, headerLength: 10, payloadLength: 262_145))

        // Corrupt prefix parsing
        var bad = try FrameCodec.encodePrefix(type: .ping, headerLength: 10, payloadLength: 0)
        bad[0] = 0x00
        XCTAssertThrowsError(try FrameCodec.parsePrefix(bad))
    }

    func testRejectsFloatAndNegativeSizeInClipBegin() {
        let floatJSON = """
        {"session_gen":1,"msg_id":"m","origin":"initiator","seq":1,"kind":"files","total_bytes":10.5,"files":[{"id":"0","name":"a.txt","size":10.5,"offset":0}]}
        """.data(using: .utf8)!
        XCTAssertThrowsError(try FrameCodec.decodeClipBeginStrict(floatJSON))

        let negJSON = """
        {"session_gen":1,"msg_id":"m","origin":"initiator","seq":1,"kind":"files","total_bytes":-1,"files":[{"id":"0","name":"a.txt","size":-1,"offset":0}]}
        """.data(using: .utf8)!
        XCTAssertThrowsError(try FrameCodec.decodeClipBeginStrict(negJSON))
    }

    func testChunkSequenceAndEndIntegrity() throws {
        try FrameCodec.validateChunk(expectedIndex: 0, chunkIndex: 0, payloadLength: 262_144, receivedSoFar: 0, totalBytes: 300_000)
        XCTAssertThrowsError(try FrameCodec.validateChunk(expectedIndex: 1, chunkIndex: 2, payloadLength: 100, receivedSoFar: 262_144, totalBytes: 300_000))
        // Non-final short chunk must fail
        XCTAssertThrowsError(try FrameCodec.validateChunk(expectedIndex: 0, chunkIndex: 0, payloadLength: 100, receivedSoFar: 0, totalBytes: 300_000))

        let hash = String(repeating: "b", count: 64)
        let begin = ClipBeginHeader(session_gen: 1, msg_id: "m1", origin: "initiator", seq: 1, kind: .files, total_bytes: 10, files: [
            ClipBeginFile(id: "0", name: "a.txt", size: 6, offset: 0),
            ClipBeginFile(id: "1", name: "b.txt", size: 4, offset: 6),
        ])
        let endGood = ClipEndHeader(session_gen: 1, msg_id: "m1", sha256: hash, files: [
            ClipEndFile(id: "0", sha256: hash),
            ClipEndFile(id: "1", sha256: hash),
        ])
        // Short total rejected even with matching hash
        XCTAssertThrowsError(try FrameCodec.validateClipEnd(
            begin: begin, end: endGood, receivedTotal: 9,
            actualFileSizes: ["0": 6, "1": 3], actualTotalSHA256: hash,
            actualFileSHA256s: ["0": hash, "1": hash]
        ))
        // Duplicate ID in END rejected
        let endDup = ClipEndHeader(session_gen: 1, msg_id: "m1", sha256: hash, files: [
            ClipEndFile(id: "0", sha256: hash),
            ClipEndFile(id: "0", sha256: hash),
        ])
        XCTAssertThrowsError(try FrameCodec.validateClipEnd(
            begin: begin, end: endDup, receivedTotal: 10,
            actualFileSizes: ["0": 6, "1": 4], actualTotalSHA256: hash,
            actualFileSHA256s: ["0": hash, "1": hash]
        ))
        // Valid exact match succeeds
        XCTAssertNoThrow(try FrameCodec.validateClipEnd(
            begin: begin, end: endGood, receivedTotal: 10,
            actualFileSizes: ["0": 6, "1": 4], actualTotalSHA256: hash,
            actualFileSHA256s: ["0": hash, "1": hash]
        ))
    }
}
