import Foundation

public enum FrameProtocol {
    public static let magic: [UInt8] = [0x4C, 0x43, 0x4C, 0x50] // "LCLP"
    public static let version: UInt8 = 0x01
    public static let prefixLength = 18
}

public enum FrameType: UInt8, Sendable {
    case hello = 0x01
    case ping = 0x02
    case pong = 0x03
    case pause = 0x04
    case ackPaused = 0x05
    case resume = 0x06
    case ackResume = 0x07
    case policyUpdate = 0x08
    case ackPolicy = 0x09
    case clipBegin = 0x10
    case clipChunk = 0x11
    case clipEnd = 0x12
    case clipCancel = 0x13
    case ack = 0x14
    case reject = 0x15

    public var maxHeaderBytes: Int {
        switch self {
        case .clipBegin:
            return HardCaps.maxBeginHeaderBytes
        case .clipEnd:
            return HardCaps.maxEndHeaderBytes
        default:
            return HardCaps.maxControlHeaderBytes
        }
    }

    public var allowsPayload: Bool {
        return self == .clipChunk
    }
}

public enum ProtocolError: Error, Equatable {
    case badMagic
    case badVersion
    case unknownFrameType(UInt8)
    case headerTooLarge(Int)
    case payloadDisallowed
    case payloadTooLarge(UInt64)
    case integerOverflow
    case truncated
    case invalidJSON
    case invalidInt64Field(String)
    case invalidManifest(String)
    case invalidChunkSequence
    case manifestMismatch
    case cancelledMsgID
}

public enum PolicyMode: String, Codable, Sendable {
    case lan
    case remoteOverride = "remote_override"
}

public enum ClipKind: String, Codable, Sendable {
    case text
    case image
    case files
}

public enum AckStatus: String, Codable, Sendable {
    case applied
    case superseded
    case deduped
    case pausedDropped = "paused_dropped"
}

public struct HelloHeader: Codable, Equatable, Sendable {
    public let device_id: String
    public let proto_ver: Int
    public let session_gen: UInt64
    public let max_text_bytes: Int64
    public let max_image_bytes: Int64
    public let max_file_bytes: Int64
    public let policy_mode: PolicyMode
    public let remote_override_remaining_sec: Int

    public init(
        device_id: String,
        proto_ver: Int = 1,
        session_gen: UInt64,
        max_text_bytes: Int64,
        max_image_bytes: Int64,
        max_file_bytes: Int64,
        policy_mode: PolicyMode,
        remote_override_remaining_sec: Int
    ) {
        self.device_id = device_id
        self.proto_ver = proto_ver
        self.session_gen = session_gen
        self.max_text_bytes = max_text_bytes
        self.max_image_bytes = max_image_bytes
        self.max_file_bytes = max_file_bytes
        self.policy_mode = policy_mode
        self.remote_override_remaining_sec = remote_override_remaining_sec
    }
}

public struct SessionOnlyHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public init(session_gen: UInt64) { self.session_gen = session_gen }
}

public struct PauseHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let pause_gen: UInt64
    public init(session_gen: UInt64, pause_gen: UInt64) {
        self.session_gen = session_gen
        self.pause_gen = pause_gen
    }
}

public struct ResumeHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let next_session_gen: UInt64
    public init(session_gen: UInt64, next_session_gen: UInt64) {
        self.session_gen = session_gen
        self.next_session_gen = next_session_gen
    }
}

public struct PolicyUpdateHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let policy_seq: UInt64
    public let policy_mode: PolicyMode
    public let remote_override_remaining_sec: Int

    public init(session_gen: UInt64, policy_seq: UInt64, policy_mode: PolicyMode, remote_override_remaining_sec: Int) {
        self.session_gen = session_gen
        self.policy_seq = policy_seq
        self.policy_mode = policy_mode
        self.remote_override_remaining_sec = remote_override_remaining_sec
    }
}

public struct PolicyAckHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let policy_seq: UInt64
    public init(session_gen: UInt64, policy_seq: UInt64) {
        self.session_gen = session_gen
        self.policy_seq = policy_seq
    }
}

public struct ClipBeginFile: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let size: Int64
    public let offset: Int64

    public init(id: String, name: String, size: Int64, offset: Int64) {
        self.id = id
        self.name = name
        self.size = size
        self.offset = offset
    }
}

public struct ClipBeginHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let msg_id: String
    public let origin: String
    public let seq: UInt64
    public let kind: ClipKind
    public let total_bytes: Int64
    public let is_passthrough_png: Bool?
    public let files: [ClipBeginFile]?

    public init(
        session_gen: UInt64,
        msg_id: String,
        origin: String,
        seq: UInt64,
        kind: ClipKind,
        total_bytes: Int64,
        is_passthrough_png: Bool? = nil,
        files: [ClipBeginFile]? = nil
    ) {
        self.session_gen = session_gen
        self.msg_id = msg_id
        self.origin = origin
        self.seq = seq
        self.kind = kind
        self.total_bytes = total_bytes
        self.is_passthrough_png = is_passthrough_png
        self.files = files
    }
}

public struct ClipChunkHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let msg_id: String
    public let chunk_index: Int64

    public init(session_gen: UInt64, msg_id: String, chunk_index: Int64) {
        self.session_gen = session_gen
        self.msg_id = msg_id
        self.chunk_index = chunk_index
    }
}

public struct ClipEndFile: Codable, Equatable, Sendable {
    public let id: String
    public let sha256: String

    public init(id: String, sha256: String) {
        self.id = id
        self.sha256 = sha256
    }
}

public struct ClipEndHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let msg_id: String
    public let sha256: String
    public let files: [ClipEndFile]?

    public init(session_gen: UInt64, msg_id: String, sha256: String, files: [ClipEndFile]? = nil) {
        self.session_gen = session_gen
        self.msg_id = msg_id
        self.sha256 = sha256
        self.files = files
    }
}

public struct ClipCancelHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let msg_id: String
    public let reason_code: String

    public init(session_gen: UInt64, msg_id: String, reason_code: String) {
        self.session_gen = session_gen
        self.msg_id = msg_id
        self.reason_code = reason_code
    }
}

public struct AckHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let msg_id: String
    public let status: AckStatus

    public init(session_gen: UInt64, msg_id: String, status: AckStatus) {
        self.session_gen = session_gen
        self.msg_id = msg_id
        self.status = status
    }
}

public struct RejectHeader: Codable, Equatable, Sendable {
    public let session_gen: UInt64
    public let msg_id: String
    public let reason_code: String

    public init(session_gen: UInt64, msg_id: String, reason_code: String) {
        self.session_gen = session_gen
        self.msg_id = msg_id
        self.reason_code = reason_code
    }
}

public struct WireFrame: Equatable, Sendable {
    public let type: FrameType
    public let headerBytes: Data
    public let payload: Data

    public init(type: FrameType, headerBytes: Data, payload: Data = Data()) {
        self.type = type
        self.headerBytes = headerBytes
        self.payload = payload
    }
}

public struct FramePrefix: Equatable, Sendable {
    public let type: FrameType
    public let headerLength: Int
    public let payloadLength: Int
}

public enum FrameCodec {
    public static func encodePrefix(type: FrameType, headerLength: Int, payloadLength: Int) throws -> [UInt8] {
        guard headerLength >= 0, headerLength <= type.maxHeaderBytes else {
            throw ProtocolError.headerTooLarge(headerLength)
        }
        guard payloadLength >= 0 else {
            throw ProtocolError.integerOverflow
        }
        if !type.allowsPayload && payloadLength != 0 {
            throw ProtocolError.payloadDisallowed
        }
        if payloadLength > HardCaps.maxChunkPayloadBytes {
            throw ProtocolError.payloadTooLarge(UInt64(payloadLength))
        }
        var buf = [UInt8](repeating: 0, count: FrameProtocol.prefixLength)
        buf[0] = FrameProtocol.magic[0]
        buf[1] = FrameProtocol.magic[1]
        buf[2] = FrameProtocol.magic[2]
        buf[3] = FrameProtocol.magic[3]
        buf[4] = FrameProtocol.version
        buf[5] = type.rawValue

        let hdr = UInt32(headerLength).bigEndian
        withUnsafeBytes(of: hdr) { raw in
            for i in 0..<4 { buf[6 + i] = raw[i] }
        }
        let pay = UInt64(payloadLength).bigEndian
        withUnsafeBytes(of: pay) { raw in
            for i in 0..<8 { buf[10 + i] = raw[i] }
        }
        return buf
    }

    public static func parsePrefix(_ bytes: [UInt8]) throws -> FramePrefix {
        guard bytes.count == FrameProtocol.prefixLength else { throw ProtocolError.truncated }
        if bytes[0] != FrameProtocol.magic[0] ||
            bytes[1] != FrameProtocol.magic[1] ||
            bytes[2] != FrameProtocol.magic[2] ||
            bytes[3] != FrameProtocol.magic[3] {
            throw ProtocolError.badMagic
        }
        guard bytes[4] == FrameProtocol.version else { throw ProtocolError.badVersion }
        guard let type = FrameType(rawValue: bytes[5]) else {
            throw ProtocolError.unknownFrameType(bytes[5])
        }

        let hdrU32: UInt32 = (UInt32(bytes[6]) << 24) |
            (UInt32(bytes[7]) << 16) |
            (UInt32(bytes[8]) << 8) |
            UInt32(bytes[9])
        let hdrLen = Int(hdrU32)
        guard hdrLen <= type.maxHeaderBytes else {
            throw ProtocolError.headerTooLarge(hdrLen)
        }

        var payU64: UInt64 = 0
        for i in 0..<8 {
            payU64 = (payU64 << 8) | UInt64(bytes[10 + i])
        }
        if !type.allowsPayload && payU64 != 0 {
            throw ProtocolError.payloadDisallowed
        }
        if payU64 > UInt64(HardCaps.maxChunkPayloadBytes) {
            throw ProtocolError.payloadTooLarge(payU64)
        }
        guard let payLen = Int(exactly: payU64) else {
            throw ProtocolError.integerOverflow
        }
        // Overflow guard on combined allocation length
        let (_, overflow) = hdrLen.addingReportingOverflow(payLen)
        if overflow { throw ProtocolError.integerOverflow }

        return FramePrefix(type: type, headerLength: hdrLen, payloadLength: payLen)
    }

    public static func encodeFrame<H: Encodable>(type: FrameType, header: H, payload: Data = Data()) throws -> Data {
        let hdrData = try JSONEncoder().encode(header)
        let prefix = try encodePrefix(type: type, headerLength: hdrData.count, payloadLength: payload.count)
        var out = Data(capacity: FrameProtocol.prefixLength + hdrData.count + payload.count)
        out.append(contentsOf: prefix)
        out.append(hdrData)
        if !payload.isEmpty { out.append(payload) }
        return out
    }

    /// Strict integer check on JSONSerialization object to reject Double/Bool/negative numbers where Int64 is required.
    public static func requireExactNonNegativeInt64(_ obj: Any?, field: String) throws -> Int64 {
        guard let num = obj as? NSNumber else {
            throw ProtocolError.invalidInt64Field(field)
        }
        // Reject booleans (CFBoolean)
        if CFGetTypeID(num) == CFBooleanGetTypeID() {
            throw ProtocolError.invalidInt64Field(field)
        }
        // Reject floating point types
        if CFNumberIsFloatType(num) {
            throw ProtocolError.invalidInt64Field(field)
        }
        let val = num.int64Value
        guard val >= 0 else {
            throw ProtocolError.invalidInt64Field(field)
        }
        return val
    }

    public static func decodeClipBeginStrict(_ data: Data) throws -> ClipBeginHeader {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProtocolError.invalidJSON
        }
        _ = try requireExactNonNegativeInt64(root["total_bytes"], field: "total_bytes")
        if let filesAny = root["files"] {
            guard let filesArr = filesAny as? [[String: Any]] else {
                throw ProtocolError.invalidManifest("files_not_array")
            }
            for f in filesArr {
                _ = try requireExactNonNegativeInt64(f["size"], field: "size")
                _ = try requireExactNonNegativeInt64(f["offset"], field: "offset")
            }
        }
        do {
            return try JSONDecoder().decode(ClipBeginHeader.self, from: data)
        } catch {
            throw ProtocolError.invalidJSON
        }
    }

    public static func validateClipBegin(_ begin: ClipBeginHeader, maxBytes: Int64, maxFileCount: Int) throws {
        guard begin.total_bytes >= 0, begin.total_bytes <= maxBytes else {
            throw ProtocolError.invalidManifest("total_bytes_range")
        }
        guard !begin.msg_id.isEmpty, begin.msg_id.utf8.count <= 64 else {
            throw ProtocolError.invalidManifest("msg_id")
        }
        guard !begin.origin.isEmpty, begin.origin.utf8.count <= 16 else {
            throw ProtocolError.invalidManifest("origin")
        }

        if begin.kind == .files {
            guard let files = begin.files, !files.isEmpty, files.count <= maxFileCount else {
                throw ProtocolError.invalidManifest("files_count")
            }
            var seenIDs = Set<String>()
            var runningOffset: Int64 = 0
            for f in files {
                guard isValidFileID(f.id) else {
                    throw ProtocolError.invalidManifest("file_id")
                }
                guard seenIDs.insert(f.id).inserted else {
                    throw ProtocolError.invalidManifest("dup_file_id")
                }
                guard !f.name.isEmpty, f.name.utf8.count <= HardCaps.maxFileNameUTF8Bytes else {
                    throw ProtocolError.invalidManifest("file_name_len")
                }
                guard f.size >= 0, f.offset == runningOffset else {
                    throw ProtocolError.invalidManifest("offset_mismatch")
                }
                let (next, ov) = runningOffset.addingReportingOverflow(f.size)
                if ov { throw ProtocolError.integerOverflow }
                runningOffset = next
            }
            guard runningOffset == begin.total_bytes else {
                throw ProtocolError.invalidManifest("sum_size_mismatch")
            }
        } else if let files = begin.files, !files.isEmpty {
            throw ProtocolError.invalidManifest("unexpected_files")
        }
    }

    public static func isValidFileID(_ id: String) -> Bool {
        guard !id.isEmpty, id.utf8.count <= HardCaps.maxFileIDBytes else { return false }
        for b in id.utf8 {
            let isAlnum = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
            let isSafe = b == 0x2D || b == 0x5F
            if !isAlnum && !isSafe { return false }
        }
        return true
    }

    public static func isValidSHA256Hex(_ s: String) -> Bool {
        guard s.utf8.count == 64 else { return false }
        for b in s.utf8 {
            let isHex = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66) || (b >= 0x41 && b <= 0x46)
            if !isHex { return false }
        }
        return true
    }

    public static func validateChunk(expectedIndex: Int64, chunkIndex: Int64, payloadLength: Int, receivedSoFar: Int64, totalBytes: Int64) throws {
        guard chunkIndex == expectedIndex else { throw ProtocolError.invalidChunkSequence }
        let (newTotal, ov) = receivedSoFar.addingReportingOverflow(Int64(payloadLength))
        if ov || newTotal > totalBytes { throw ProtocolError.manifestMismatch }
        // Non-final chunks must be exactly 256KB
        if newTotal < totalBytes && payloadLength != HardCaps.maxChunkPayloadBytes {
            throw ProtocolError.invalidChunkSequence
        }
    }

    public static func validateClipEnd(
        begin: ClipBeginHeader,
        end: ClipEndHeader,
        receivedTotal: Int64,
        actualFileSizes: [String: Int64],
        actualTotalSHA256: String,
        actualFileSHA256s: [String: String]
    ) throws {
        guard end.msg_id == begin.msg_id, end.session_gen == begin.session_gen else {
            throw ProtocolError.manifestMismatch
        }
        guard receivedTotal == begin.total_bytes else {
            throw ProtocolError.manifestMismatch
        }
        guard isValidSHA256Hex(end.sha256), end.sha256.lowercased() == actualTotalSHA256.lowercased() else {
            throw ProtocolError.manifestMismatch
        }

        if begin.kind == .files {
            guard let beginFiles = begin.files, let endFiles = end.files, endFiles.count == beginFiles.count else {
                throw ProtocolError.manifestMismatch
            }
            var seen = Set<String>()
            var endMap: [String: String] = [:]
            for ef in endFiles {
                guard seen.insert(ef.id).inserted else { throw ProtocolError.manifestMismatch }
                guard isValidSHA256Hex(ef.sha256) else { throw ProtocolError.manifestMismatch }
                endMap[ef.id] = ef.sha256.lowercased()
            }
            for bf in beginFiles {
                guard let gotSize = actualFileSizes[bf.id], gotSize == bf.size else {
                    throw ProtocolError.manifestMismatch
                }
                guard let endHash = endMap[bf.id],
                      let actualHash = actualFileSHA256s[bf.id],
                      endHash == actualHash.lowercased() else {
                    throw ProtocolError.manifestMismatch
                }
            }
        } else if let endFiles = end.files, !endFiles.isEmpty {
            throw ProtocolError.manifestMismatch
        }
    }
}
