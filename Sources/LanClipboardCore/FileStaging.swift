import Foundation
import CryptoKit
import Darwin

public enum FileStagingError: Error, Equatable {
    case notRegularFile
    case directoryRejected
    case symlinkRejected
    case fileTooLarge
    case tooManyFiles
    case fileChangedDuringRead
    case nameCollision
    case invalidFileName
    case quotaExceeded
    case lowDisk
    case ioFailed(Int32)
    case unsafeDirectory
    case manifestMismatch
}

public struct FileStatSnapshot: Equatable, Sendable {
    public let dev: dev_t
    public let ino: ino_t
    public let size: Int64
    public let mtimeSec: Int
    public let mtimeNsec: Int

    public init(st: stat) {
        self.dev = st.st_dev
        self.ino = st.st_ino
        self.size = st.st_size
        self.mtimeSec = st.st_mtimespec.tv_sec
        self.mtimeNsec = st.st_mtimespec.tv_nsec
    }
}

public struct OpenedOutgoingFile: Sendable {
    public let id: String
    public let safeName: String
    public let path: String
    public let size: Int64
    public let offset: Int64
    public let snapshot: FileStatSnapshot
}

public enum OutgoingFileValidator {
    /// Opens path with `O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_CLOEXEC` and verifies `S_ISREG` on the SAME fd.
    /// Rejects FIFOs without writers immediately (never blocks), directories, devices, and symlinks.
    public static func openAndStatRegularFile(path: String) throws -> (fd: Int32, st: stat) {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ELOOP { throw FileStagingError.symlinkRejected }
            if err == EISDIR { throw FileStagingError.directoryRejected }
            throw FileStagingError.ioFailed(err)
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let err = errno
            close(fd)
            throw FileStagingError.ioFailed(err)
        }
        let kind = st.st_mode & S_IFMT
        if kind == S_IFDIR {
            close(fd)
            throw FileStagingError.directoryRejected
        }
        if kind == S_IFLNK {
            close(fd)
            throw FileStagingError.symlinkRejected
        }
        if kind != S_IFREG {
            close(fd)
            throw FileStagingError.notRegularFile
        }
        return (fd, st)
    }

    public static func sanitizeFileName(_ rawPath: String) throws -> String {
        let name = (rawPath as NSString).lastPathComponent
        guard !name.isEmpty,
              name != ".",
              name != "..",
              name != IncomingStagingManager.incompleteMarker,
              name != IncomingStagingManager.batchMarker,
              !name.contains("/"),
              !name.contains("\0") else {
            throw FileStagingError.invalidFileName
        }
        guard name.utf8.count <= HardCaps.maxFileNameUTF8Bytes else {
            throw FileStagingError.invalidFileName
        }
        return name
    }

    /// Canonical collision key mimicking APFS case-insensitive + NFC/NFD insensitive uniqueness.
    public static func collisionKey(_ name: String) -> String {
        return name.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Validates a batch of selected paths; any failure cancels the whole batch.
    public static func prepareBatch(paths: [String], maxFileBytes: Int64, maxFileCount: Int) throws -> (files: [OpenedOutgoingFile], totalBytes: Int64) {
        guard !paths.isEmpty, paths.count <= maxFileCount else {
            throw FileStagingError.tooManyFiles
        }
        var files: [OpenedOutgoingFile] = []
        var seenNames = Set<String>()
        var offset: Int64 = 0

        for (idx, path) in paths.enumerated() {
            let (fd, st) = try openAndStatRegularFile(path: path)
            close(fd)
            let safeName = try sanitizeFileName(path)
            let key = collisionKey(safeName)
            guard seenNames.insert(key).inserted else {
                throw FileStagingError.nameCollision
            }
            let size = st.st_size
            guard size >= 0, size <= maxFileBytes else {
                throw FileStagingError.fileTooLarge
            }
            let (next, ov) = offset.addingReportingOverflow(size)
            if ov || next > maxFileBytes {
                throw FileStagingError.fileTooLarge
            }
            files.append(OpenedOutgoingFile(
                id: "\(idx)",
                safeName: safeName,
                path: path,
                size: size,
                offset: offset,
                snapshot: FileStatSnapshot(st: st)
            ))
            offset = next
        }
        return (files, offset)
    }

    /// Streams a regular file in 256KB chunks, verifying metadata didn't change during read.
    public static func streamFile(
        _ file: OpenedOutgoingFile,
        onChunk: (Data) throws -> Void
    ) throws -> String {
        let (fd, stStart) = try openAndStatRegularFile(path: file.path)
        defer { close(fd) }
        guard FileStatSnapshot(st: stStart) == file.snapshot else {
            throw FileStagingError.fileChangedDuringRead
        }
        var hasher = SHA256()
        var buf = [UInt8](repeating: 0, count: HardCaps.maxChunkPayloadBytes)
        var readTotal: Int64 = 0

        while true {
            let n = read(fd, &buf, buf.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw FileStagingError.ioFailed(errno)
            }
            readTotal += Int64(n)
            if readTotal > file.size {
                throw FileStagingError.fileChangedDuringRead
            }
            let chunk = Data(buf[0..<n])
            hasher.update(data: chunk)
            try onChunk(chunk)
        }

        var stEnd = stat()
        guard fstat(fd, &stEnd) == 0,
              FileStatSnapshot(st: stEnd) == file.snapshot,
              readTotal == file.size else {
            throw FileStagingError.fileChangedDuringRead
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Manages incoming staging batches, hard quota reservation, LRU eviction with clipboard-reference
/// exemption, Gatekeeper `com.apple.quarantine` tagging, and atomic `RENAME_EXCL` placement.
public final class IncomingStagingManager: @unchecked Sendable {
    public static let incompleteMarker = ".lclp-incomplete"
    public static let batchMarker = ".lclp-batch"
    public let rootDir: String
    public let maxDirBytes: Int64
    public let minFreeDiskBytes: Int64

    private let lock = NSLock()
    private var inFlightReservedBytes: Int64 = 0
    private var activeBatches: Set<String> = []
    private let diskFreeProvider: () -> Int64
    private let referencedPathsProvider: () -> Set<String>

    public init(
        rootDir: String,
        maxDirBytes: Int64,
        minFreeDiskBytes: Int64,
        diskFreeProvider: (() -> Int64)? = nil,
        referencedPathsProvider: @escaping () -> Set<String> = { [] }
    ) {
        self.rootDir = rootDir
        self.maxDirBytes = maxDirBytes
        self.minFreeDiskBytes = minFreeDiskBytes
        self.diskFreeProvider = diskFreeProvider ?? {
            Self.availableDiskBytes(at: rootDir)
        }
        self.referencedPathsProvider = referencedPathsProvider
    }

    public static func availableDiskBytes(at path: String) -> Int64 {
        let target = FileManager.default.fileExists(atPath: path) ? path : (path as NSString).deletingLastPathComponent
        var vfs = statvfs()
        guard statvfs(target, &vfs) == 0 else { return 0 }
        return Int64(vfs.f_bavail) * Int64(vfs.f_frsize)
    }

    public func ensureRoot() throws {
        try SupportDirGuard.ensureSecureDir(rootDir)
    }

    public func currentReservedBytes() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return inFlightReservedBytes
    }

    /// Reserves space in BEGIN phase:
    /// 1) Runs LRU cleanup on unprotected completed batches whenever `used + reserved + incoming > maxDirBytes`.
    /// 2) Enforces BOTH hard quota and `disk_avail - reserved - incoming >= minFreeDiskBytes`.
    public func reserveBatch(totalBytes: Int64, batchID: String? = nil) throws -> IncomingBatchWriter {
        guard totalBytes >= 0 else { throw FileStagingError.manifestMismatch }
        try ensureRoot()

        lock.lock()
        defer { lock.unlock() }

        let used0 = computeDirUsageLocked()
        if used0 + inFlightReservedBytes + totalBytes > maxDirBytes {
            evictLRULocked(neededToFit: totalBytes)
        }

        let used = computeDirUsageLocked()
        let (projectedUsed, ov1) = used.addingReportingOverflow(inFlightReservedBytes)
        let (totalProjected, ov2) = projectedUsed.addingReportingOverflow(totalBytes)
        if ov1 || ov2 || totalProjected > maxDirBytes {
            throw FileStagingError.quotaExceeded
        }

        let avail = diskFreeProvider()
        let (reservedPlusIncoming, ov3) = inFlightReservedBytes.addingReportingOverflow(totalBytes)
        if ov3 || avail - reservedPlusIncoming < minFreeDiskBytes {
            throw FileStagingError.lowDisk
        }

        let dirName = batchID ?? Self.makeBatchDirName()
        let batchPath = (rootDir as NSString).appendingPathComponent(dirName)
        guard mkdir(batchPath, 0o700) == 0 else {
            throw FileStagingError.ioFailed(errno)
        }
        // Mark ownership persistently so LRU never evicts unrelated user directories,
        // and mark incomplete so orphan sweeps can clean interrupted transfers.
        let batchMarkerPath = (batchPath as NSString).appendingPathComponent(Self.batchMarker)
        let bmfd = open(batchMarkerPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if bmfd >= 0 { close(bmfd) }
        let markerPath = (batchPath as NSString).appendingPathComponent(Self.incompleteMarker)
        let mfd = open(markerPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if mfd >= 0 { close(mfd) }

        inFlightReservedBytes += totalBytes
        activeBatches.insert(dirName)

        return IncomingBatchWriter(
            manager: self,
            batchName: dirName,
            batchPath: batchPath,
            reservedBytes: totalBytes
        )
    }

    fileprivate func releaseReservation(batchName: String, bytes: Int64) {
        lock.lock()
        defer { lock.unlock() }
        activeBatches.remove(batchName)
        inFlightReservedBytes = max(0, inFlightReservedBytes - bytes)
    }

    /// Removes orphaned incomplete batches (not currently active in memory).
    public func cleanupOrphanIncompleteBatches(maxAgeSeconds: TimeInterval = 0) -> Int {
        guard let _ = try? ensureRoot() else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: rootDir) else { return 0 }
        var removed = 0
        let now = Date()
        for name in entries {
            if activeBatches.contains(name) { continue }
            let full = (rootDir as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(full, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            let marker = (full as NSString).appendingPathComponent(Self.incompleteMarker)
            var mst = stat()
            guard lstat(marker, &mst) == 0 else { continue }
            let mtime = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            if maxAgeSeconds <= 0 || now.timeIntervalSince(mtime) >= maxAgeSeconds {
                if (try? FileManager.default.removeItem(atPath: full)) != nil {
                    removed += 1
                }
            }
        }
        return removed
    }

    /// Evicts oldest completed batches not referenced by the live clipboard until `used + reserved + neededToFit <= maxDirBytes`.
    public func evictLRUIfNeeded(neededToFit: Int64) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return evictLRULocked(neededToFit: neededToFit)
    }

    @discardableResult
    private func evictLRULocked(neededToFit: Int64) -> Int {
        let protectedPaths = referencedPathsProvider().map {
            URL(fileURLWithPath: $0).standardizedFileURL.path
        }
        let protectedSet = Set(protectedPaths)

        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: rootDir) else { return 0 }
        struct Candidate {
            let name: String
            let path: String
            let mtime: TimeInterval
            let size: Int64
        }
        var candidates: [Candidate] = []
        var totalUsed: Int64 = 0

        for name in entries {
            let full = (rootDir as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(full, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            let sz = Self.directorySize(full)
            totalUsed += sz
            if activeBatches.contains(name) { continue }
            let marker = (full as NSString).appendingPathComponent(Self.incompleteMarker)
            var mst = stat()
            if lstat(marker, &mst) == 0 { continue } // incomplete handled by orphan sweep

            // Only evict directories created by this tool.
            let ownerMarker = (full as NSString).appendingPathComponent(Self.batchMarker)
            var ost = stat()
            guard lstat(ownerMarker, &ost) == 0 else { continue }

            // Exempt batch if any file inside is currently referenced by the clipboard
            let prefix = full.hasSuffix("/") ? full : full + "/"
            let isProtected = protectedSet.contains { $0 == full || $0.hasPrefix(prefix) }
            if isProtected { continue }

            let mtime = TimeInterval(st.st_mtimespec.tv_sec) + TimeInterval(st.st_mtimespec.tv_nsec) / 1e9
            candidates.append(Candidate(name: name, path: full, mtime: mtime, size: sz))
        }

        candidates.sort { $0.mtime < $1.mtime }
        var evicted = 0
        for c in candidates {
            if totalUsed + inFlightReservedBytes + neededToFit <= maxDirBytes { break }
            if (try? FileManager.default.removeItem(atPath: c.path)) != nil {
                totalUsed = max(0, totalUsed - c.size)
                evicted += 1
            }
        }
        return evicted
    }

    public func computeDirUsage() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return computeDirUsageLocked()
    }

    private func computeDirUsageLocked() -> Int64 {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: rootDir) else { return 0 }
        var total: Int64 = 0
        for name in entries {
            let full = (rootDir as NSString).appendingPathComponent(name)
            total += Self.directorySize(full)
        }
        return total
    }

    private static func directorySize(_ path: String) -> Int64 {
        var st = stat()
        guard lstat(path, &st) == 0 else { return 0 }
        let mode = st.st_mode & S_IFMT
        if mode == S_IFREG { return st.st_size }
        if mode != S_IFDIR { return 0 }
        guard let items = try? FileManager.default.contentsOfDirectory(atPath: path) else { return 0 }
        var sum: Int64 = 0
        for it in items {
            sum += directorySize((path as NSString).appendingPathComponent(it))
        }
        return sum
    }

    public static func makeBatchDirName() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd"
        df.locale = Locale(identifier: "en_US_POSIX")
        let hex = (0..<6).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        return "\(df.string(from: Date()))-\(hex)"
    }

    public static func makeQuarantineValue() -> String {
        let epochHex = String(Int64(Date().timeIntervalSince1970), radix: 16, uppercase: false)
        return "0081;\(epochHex);lan-clipboard;\(UUID().uuidString.uppercased())"
    }
}

public final class IncomingBatchWriter {
    private let manager: IncomingStagingManager
    public let batchName: String
    public let batchPath: String
    private let reservedBytes: Int64
    private var dirFD: Int32 = -1
    private var released = false
    private var finalized = false

    private struct TempFileEntry {
        let id: String
        let finalName: String
        let tempName: String
        var fd: Int32
        var writtenBytes: Int64
        var hasher: SHA256
    }

    private var entriesByID: [String: TempFileEntry] = [:]
    private var orderedIDs: [String] = []
    private var totalHasher = SHA256()
    public private(set) var receivedTotal: Int64 = 0

    fileprivate init(manager: IncomingStagingManager, batchName: String, batchPath: String, reservedBytes: Int64) {
        self.manager = manager
        self.batchName = batchName
        self.batchPath = batchPath
        self.reservedBytes = reservedBytes
        self.dirFD = open(batchPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    public func registerFiles(_ files: [ClipBeginFile]) throws {
        guard dirFD >= 0 else { throw FileStagingError.unsafeDirectory }
        var seenCollision = Set<String>()
        for f in files {
            let safeName = try OutgoingFileValidator.sanitizeFileName(f.name)
            guard safeName == f.name else { throw FileStagingError.invalidFileName }
            let key = OutgoingFileValidator.collisionKey(safeName)
            guard seenCollision.insert(key).inserted else {
                throw FileStagingError.nameCollision
            }
            let tmpName = ".tmp-\(f.id)-\(UUID().uuidString.lowercased())"
            let fd = openat(dirFD, tmpName, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                throw FileStagingError.ioFailed(errno)
            }
            entriesByID[f.id] = TempFileEntry(
                id: f.id,
                finalName: safeName,
                tempName: tmpName,
                fd: fd,
                writtenBytes: 0,
                hasher: SHA256()
            )
            orderedIDs.append(f.id)
        }
    }

    /// Sequentially appends a chunk across file boundaries without seeking.
    public func appendStreamBytes(_ data: Data, manifest: [ClipBeginFile]) throws {
        totalHasher.update(data: data)
        var cursor = 0
        let totalLen = data.count
        var streamPos = receivedTotal

        while cursor < totalLen {
            // Find file owning streamPos
            guard let target = manifest.first(where: { streamPos >= $0.offset && streamPos < $0.offset + $0.size }),
                  var entry = entriesByID[target.id] else {
                throw FileStagingError.manifestMismatch
            }
            let remainingInFile = Int((target.offset + target.size) - streamPos)
            let take = min(remainingInFile, totalLen - cursor)
            let slice = data.subdata(in: cursor..<(cursor + take))
            try Self.writeAll(fd: entry.fd, data: slice)
            entry.hasher.update(data: slice)
            entry.writtenBytes += Int64(take)
            entriesByID[target.id] = entry

            cursor += take
            streamPos += Int64(take)
        }
        receivedTotal += Int64(totalLen)
    }

    /// Verifies exact byte counts + per-file & total SHA-256, fsyncs, sets `com.apple.quarantine`,
    /// atomically renames each file with `RENAME_EXCL`, removes `.lclp-incomplete`, and returns final paths.
    public func finalizeAndCommit(begin: ClipBeginHeader, end: ClipEndHeader) throws -> [String] {
        guard dirFD >= 0 else { throw FileStagingError.unsafeDirectory }
        var actualSizes: [String: Int64] = [:]
        var actualFileHashes: [String: String] = [:]

        for id in orderedIDs {
            guard let entry = entriesByID[id] else { throw FileStagingError.manifestMismatch }
            actualSizes[id] = entry.writtenBytes
            actualFileHashes[id] = entry.hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let actualTotalHash = totalHasher.finalize().map { String(format: "%02x", $0) }.joined()

        try ProtocolValidators.checkEnd(
            begin: begin,
            end: end,
            receivedTotal: receivedTotal,
            actualSizes: actualSizes,
            actualTotalHash: actualTotalHash,
            actualFileHashes: actualFileHashes
        )

        let quarantine = IncomingStagingManager.makeQuarantineValue()
        let qBytes = Array(quarantine.utf8)
        var finalPaths: [String] = []

        for id in orderedIDs {
            guard var entry = entriesByID[id] else { throw FileStagingError.manifestMismatch }
            guard fsync(entry.fd) == 0 else { throw FileStagingError.ioFailed(errno) }
            _ = fchmod(entry.fd, 0o600)
            let qRes = qBytes.withUnsafeBufferPointer { buf in
                fsetxattr(entry.fd, "com.apple.quarantine", buf.baseAddress, buf.count, 0, 0)
            }
            guard qRes == 0 else { throw FileStagingError.ioFailed(errno) }
            close(entry.fd)
            entry.fd = -1
            entriesByID[id] = entry

            // Atomic exclusive rename (never overwrites existing files)
            let rRes = entry.tempName.withCString { src in
                entry.finalName.withCString { dst in
                    renameatx_np(dirFD, src, dirFD, dst, UInt32(RENAME_EXCL))
                }
            }
            guard rRes == 0 else {
                throw FileStagingError.ioFailed(errno)
            }
            finalPaths.append((batchPath as NSString).appendingPathComponent(entry.finalName))
        }

        // Remove incomplete marker last
        _ = IncomingStagingManager.incompleteMarker.withCString { unlinkat(dirFD, $0, 0) }
        close(dirFD)
        dirFD = -1
        finalized = true
        releaseIfNeeded()
        return finalPaths
    }

    public func abortAndDelete() {
        if finalized { return }
        for id in orderedIDs {
            if var e = entriesByID[id], e.fd >= 0 {
                close(e.fd)
                e.fd = -1
                entriesByID[id] = e
            }
        }
        if dirFD >= 0 {
            close(dirFD)
            dirFD = -1
        }
        _ = try? FileManager.default.removeItem(atPath: batchPath)
        releaseIfNeeded()
    }

    private func releaseIfNeeded() {
        if !released {
            released = true
            manager.releaseReservation(batchName: batchName, bytes: reservedBytes)
        }
    }

    deinit {
        if !finalized {
            abortAndDelete()
        } else {
            releaseIfNeeded()
        }
    }

    private static func writeAll(fd: Int32, data: Data) throws {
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

private enum ProtocolValidators {
    static func checkEnd(
        begin: ClipBeginHeader,
        end: ClipEndHeader,
        receivedTotal: Int64,
        actualSizes: [String: Int64],
        actualTotalHash: String,
        actualFileHashes: [String: String]
    ) throws {
        try FrameCodec.validateClipEnd(
            begin: begin,
            end: end,
            receivedTotal: receivedTotal,
            actualFileSizes: actualSizes,
            actualTotalSHA256: actualTotalHash,
            actualFileSHA256s: actualFileHashes
        )
    }
}
