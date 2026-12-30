import Foundation
import Darwin

public enum SecurityPathError: Error, Equatable {
    case directoryNotSafe(String)
    case lockBusy
    case lockOpenFailed(Int32)
    case socketFailed(Int32)
    case uidMismatch
    case pathTooLong
}

public enum SupportDirGuard {
    /// Creates the support directory if missing and verifies every component is owned by current UID,
    /// not a symlink, and the leaf directory has mode 0700.
    public static func ensureSecureDir(_ path: String) throws {
        let uid = geteuid()
        var st = stat()
        if lstat(path, &st) != 0 {
            if errno == ENOENT {
                try FileManager.default.createDirectory(
                    atPath: path,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } else {
                throw SecurityPathError.directoryNotSafe(path)
            }
        }
        guard lstat(path, &st) == 0 else {
            throw SecurityPathError.directoryNotSafe(path)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw SecurityPathError.directoryNotSafe(path)
        }
        guard st.st_uid == uid else {
            throw SecurityPathError.directoryNotSafe(path)
        }
        if (st.st_mode & 0o777) != 0o700 {
            guard chmod(path, 0o700) == 0 else {
                throw SecurityPathError.directoryNotSafe(path)
            }
        }
        // Check immediate parent isn't a symlink to catch trivial substitution
        let parent = (path as NSString).deletingLastPathComponent
        if !parent.isEmpty && parent != "/" {
            var pst = stat()
            if lstat(parent, &pst) == 0 && (pst.st_mode & S_IFMT) == S_IFLNK {
                throw SecurityPathError.directoryNotSafe(parent)
            }
        }
    }

    public static func isRegularNonSymlink(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }
}

/// Exclusive single-instance daemon lock with exact PID stored inside the lock file.
public final class DaemonLock {
    public let path: String
    private var fd: Int32 = -1

    public init(path: String) {
        self.path = path
    }

    public func acquireAndWritePID(_ pid: pid_t = getpid()) throws {
        let dir = (path as NSString).deletingLastPathComponent
        try SupportDirGuard.ensureSecureDir(dir)

        let f = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard f >= 0 else { throw SecurityPathError.lockOpenFailed(errno) }

        if flock(f, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            close(f)
            if err == EWOULDBLOCK || err == EAGAIN {
                throw SecurityPathError.lockBusy
            }
            throw SecurityPathError.lockOpenFailed(err)
        }

        _ = fchmod(f, 0o600)
        let text = "\(pid)\n"
        _ = ftruncate(f, 0)
        _ = lseek(f, 0, SEEK_SET)
        let bytes = Array(text.utf8)
        _ = bytes.withUnsafeBufferPointer { buf in
            write(f, buf.baseAddress, buf.count)
        }
        _ = fsync(f)
        self.fd = f
    }

    public func release() {
        if fd >= 0 {
            _ = flock(fd, LOCK_UN)
            close(fd)
            fd = -1
        }
    }

    deinit {
        release()
    }
}

public enum TaskPauseProbe {
    /// Returns true if `task-pause.lock` is currently held by an external automation task.
    public static func isTaskLockHeld(at lockPath: String) -> Bool {
        var st = stat()
        if lstat(lockPath, &st) == 0 && (st.st_mode & S_IFMT) != S_IFREG {
            // Fail closed if replaced by symlink/FIFO
            return true
        }
        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd < 0 {
            // Fail closed on unexpected open failure (ELOOP, EACCES, etc.)
            return errno == ELOOP || errno == EACCES
        }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            return errno == EWOULDBLOCK || errno == EAGAIN
        }
        _ = flock(fd, LOCK_UN)
        return false
    }

    /// Returns true if `task-dirty.flag` exists (indicating an uncleaned external task transaction).
    public static func isDirtyFlagPresent(at flagPath: String) -> Bool {
        var st = stat()
        return lstat(flagPath, &st) == 0
    }

    public static func clearDirtyFlag(at flagPath: String) -> Bool {
        if !isDirtyFlagPresent(at: flagPath) { return true }
        return unlink(flagPath) == 0
    }
}

public enum UnixSocket {
    private static func makeSockAddr(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < maxLen else { throw SecurityPathError.pathTooLong }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for i in 0..<bytes.count {
                dst[i] = bytes[i]
            }
            dst[bytes.count] = 0
        }
        return addr
    }

    /// Creates a listening Unix Domain Socket with `umask(0077)` protection.
    /// Caller MUST already hold `DaemonLock` before invoking this (so unlink is safe).
    public static func listen(path: String) throws -> Int32 {
        let dir = (path as NSString).deletingLastPathComponent
        try SupportDirGuard.ensureSecureDir(dir)
        _ = unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SecurityPathError.socketFailed(errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = try makeSockAddr(path: path)
        let oldMask = umask(0o077)
        defer { _ = umask(oldMask) }

        let bindRes = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.bind(fd, sptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            let err = errno
            close(fd)
            throw SecurityPathError.socketFailed(err)
        }
        _ = chmod(path, 0o600)
        guard Darwin.listen(fd, 8) == 0 else {
            let err = errno
            close(fd)
            _ = unlink(path)
            throw SecurityPathError.socketFailed(err)
        }
        return fd
    }

    public static func connect(path: String, expectedUID: uid_t = geteuid()) throws -> Int32 {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK else {
            throw SecurityPathError.socketFailed(ENOENT)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SecurityPathError.socketFailed(errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = try makeSockAddr(path: path)
        let res = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sptr in
                Darwin.connect(fd, sptr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            let err = errno
            close(fd)
            throw SecurityPathError.socketFailed(err)
        }
        guard verifyPeerUID(fd: fd, expectedUID: expectedUID) else {
            close(fd)
            throw SecurityPathError.uidMismatch
        }
        return fd
    }

    public static func verifyPeerUID(fd: Int32, expectedUID: uid_t = geteuid()) -> Bool {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else { return false }
        return euid == expectedUID
    }

    public static func setNonBlocking(fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    public static func setBlocking(fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
        }
    }
}
