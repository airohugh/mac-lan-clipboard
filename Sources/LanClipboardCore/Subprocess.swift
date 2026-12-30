import Foundation
import Darwin

public struct SpawnResult: Sendable {
    public let exitCode: Int32
    public let timedOut: Bool
    public let stdout: Data
    public let stderr: Data
}

public final class ManagedProcess: @unchecked Sendable {
    public let pid: pid_t
    public let stdinFD: Int32?
    public let stdoutFD: Int32?
    public let stderrFD: Int32?
    private var reaped = false
    private let lock = NSLock()

    fileprivate init(pid: pid_t, stdinFD: Int32?, stdoutFD: Int32?, stderrFD: Int32?) {
        self.pid = pid
        self.stdinFD = stdinFD
        self.stdoutFD = stdoutFD
        self.stderrFD = stderrFD
    }

    public func terminateProcessGroup(graceSeconds: Double = 2.0) {
        lock.lock()
        if reaped {
            lock.unlock()
            return
        }
        let targetPID = pid
        lock.unlock()

        if targetPID > 0 {
            _ = kill(-targetPID, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(graceSeconds)
        while Date() < deadline {
            if pollWait() != nil { return }
            usleep(50_000)
        }
        if targetPID > 0 {
            _ = kill(-targetPID, SIGKILL)
        }
        _ = waitBlocking()
    }

    public func pollWait() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        if reaped { return 0 }
        var status: Int32 = 0
        let res = waitpid(pid, &status, WNOHANG)
        if res == pid {
            reaped = true
            return decodeExitStatus(status)
        }
        if res < 0 && errno == ECHILD {
            reaped = true
            return -1
        }
        return nil
    }

    public func waitBlocking() -> Int32 {
        lock.lock()
        if reaped {
            lock.unlock()
            return 0
        }
        let targetPID = pid
        lock.unlock()

        var status: Int32 = 0
        while true {
            let res = waitpid(targetPID, &status, 0)
            if res == targetPID {
                lock.lock()
                reaped = true
                lock.unlock()
                return decodeExitStatus(status)
            }
            if res < 0 && errno == EINTR { continue }
            lock.lock()
            reaped = true
            lock.unlock()
            return -1
        }
    }

    private func decodeExitStatus(_ status: Int32) -> Int32 {
        if (status & 0x7F) == 0 {
            return (status >> 8) & 0xFF
        }
        return 128 + (status & 0x7F)
    }
}

public enum SubprocessLauncher {
    public static func spawn(
        executable: String,
        arguments: [String],
        pipeStdin: Bool = false,
        pipeStdout: Bool = false,
        pipeStderr: Bool = false,
        environment: [String: String]? = nil
    ) throws -> ManagedProcess {
        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]

        func cleanupPipes() {
            for f in inPipe + outPipe + errPipe where f >= 0 { close(f) }
        }

        if pipeStdin && pipe(&inPipe) != 0 { throw POSIXError(.EIO) }
        if pipeStdout && pipe(&outPipe) != 0 { cleanupPipes(); throw POSIXError(.EIO) }
        if pipeStderr && pipe(&errPipe) != 0 { cleanupPipes(); throw POSIXError(.EIO) }

        var actions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attrs: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }

        // Put child in its own process group (`pgroup = 0` => pgid == child pid)
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attrs, 0)

        if pipeStdin {
            posix_spawn_file_actions_adddup2(&actions, inPipe[0], STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        if pipeStdout {
            posix_spawn_file_actions_adddup2(&actions, outPipe[1], STDOUT_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        }
        if pipeStderr {
            posix_spawn_file_actions_adddup2(&actions, errPipe[1], STDERR_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        }

        // Explicitly close parent ends in child (POSIX_SPAWN_CLOEXEC_DEFAULT handles others)
        let argvStrings = [executable] + arguments
        var cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgv.append(nil)
        defer {
            for ptr in cArgv { if let ptr { free(ptr) } }
        }

        let envDict = environment ?? [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "TERM": "dumb",
        ]
        var cEnv: [UnsafeMutablePointer<CChar>?] = envDict.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer {
            for ptr in cEnv { if let ptr { free(ptr) } }
        }

        var pid: pid_t = 0
        let rc = executable.withCString { execPtr in
            cArgv.withUnsafeMutableBufferPointer { argvBuf in
                cEnv.withUnsafeMutableBufferPointer { envBuf in
                    posix_spawn(&pid, execPtr, &actions, &attrs, argvBuf.baseAddress, envBuf.baseAddress)
                }
            }
        }

        if rc != 0 {
            cleanupPipes()
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .ENOEXEC)
        }

        // Close child ends in parent; mark parent ends CLOEXEC
        if pipeStdin { close(inPipe[0]); _ = fcntl(inPipe[1], F_SETFD, FD_CLOEXEC) }
        if pipeStdout { close(outPipe[1]); _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC) }
        if pipeStderr { close(errPipe[1]); _ = fcntl(errPipe[0], F_SETFD, FD_CLOEXEC) }

        return ManagedProcess(
            pid: pid,
            stdinFD: pipeStdin ? inPipe[1] : nil,
            stdoutFD: pipeStdout ? outPipe[0] : nil,
            stderrFD: pipeStderr ? errPipe[0] : nil
        )
    }

    public static func runWithTimeout(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double,
        maxStdoutBytes: Int = 512 * 1024,
        maxStderrBytes: Int = 4096
    ) throws -> SpawnResult {
        let proc = try spawn(executable: executable, arguments: arguments, pipeStdin: false, pipeStdout: true, pipeStderr: true)
        guard let outFD = proc.stdoutFD, let errFD = proc.stderrFD else {
            proc.terminateProcessGroup(graceSeconds: 0.5)
            throw POSIXError(.EIO)
        }
        defer {
            close(outFD)
            close(errFD)
        }
        UnixSocket.setNonBlocking(fd: outFD)
        UnixSocket.setNonBlocking(fd: errFD)

        var outData = Data()
        var errData = Data()
        var outOpen = true
        var errOpen = true
        var buf = [UInt8](repeating: 0, count: 8192)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var timedOut = false
        var exitCode: Int32 = -1

        while outOpen || errOpen || proc.pollWait() == nil {
            if Date() >= deadline {
                timedOut = true
                proc.terminateProcessGroup(graceSeconds: 0.5)
                break
            }
            var pfds: [pollfd] = []
            if outOpen { pfds.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)) }
            if errOpen { pfds.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)) }
            if !pfds.isEmpty {
                _ = poll(&pfds, nfds_t(pfds.count), 50)
                for p in pfds where (p.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                    let n = read(p.fd, &buf, buf.count)
                    if n > 0 {
                        if p.fd == outFD {
                            let remain = maxStdoutBytes - outData.count
                            if remain > 0 { outData.append(contentsOf: buf[0..<min(n, remain)]) }
                        } else {
                            let remain = maxStderrBytes - errData.count
                            if remain > 0 { errData.append(contentsOf: buf[0..<min(n, remain)]) }
                        }
                    } else if n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK) {
                        if p.fd == outFD { outOpen = false } else { errOpen = false }
                    }
                }
            } else {
                usleep(20_000)
            }
            if let rc = proc.pollWait() {
                exitCode = rc
                // Drain briefly
                if !outOpen && !errOpen { break }
            }
        }
        if !timedOut && exitCode == -1 {
            exitCode = proc.waitBlocking()
        }
        return SpawnResult(exitCode: timedOut ? -1 : exitCode, timedOut: timedOut, stdout: outData, stderr: errData)
    }
}

/// Strictly pinned SSH command builder (isolates `~/.ssh/config` via `-F /dev/null`).
public enum SSHCommandBuilder {
    public static func arguments(for config: AppConfig) -> [String] {
        return [
            "-F", "/dev/null",
            "-T",
            "-o", "BatchMode=yes",
            "-o", "Hostname=\(config.peerTailscaleIP)",
            "-o", "User=\(config.peerUser)",
            "-o", "IdentityFile=\(config.identityFile)",
            "-o", "IdentitiesOnly=yes",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "UserKnownHostsFile=\(config.knownHostsFile)",
            "-o", "HostKeyAlias=\(config.hostKeyAlias)",
            "-o", "ProxyCommand=none",
            "-o", "ProxyJump=none",
            "-o", "RemoteCommand=none",
            "-o", "ClearAllForwardings=yes",
            "-o", "ForwardAgent=no",
            "-o", "ForwardX11=no",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ConnectTimeout=5",
            "-o", "ServerAliveInterval=5",
            "-o", "ServerAliveCountMax=2",
            "--",
            config.peerTailscaleIP,
            posixSingleQuote(config.remoteBin),
            "--bridge",
        ]
    }

    public static func posixSingleQuote(_ s: String) -> String {
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func mapStderrReason(_ stderr: Data) -> LogReason {
        let lower = (String(data: stderr, encoding: .utf8) ?? "").lowercased()
        if lower.contains("host key verification failed") || lower.contains("remote host identification has changed") {
            return .sshHostKeyFailed
        }
        if lower.contains("permission denied") || lower.contains("publickey") {
            return .sshAuthFailed
        }
        if lower.contains("timed out") || lower.contains("timeout") {
            return .sshTimeout
        }
        if lower.contains("network is unreachable") || lower.contains("no route to host") || lower.contains("connection refused") {
            return .sshNetworkFailed
        }
        return .sshExit
    }
}

public enum TailscaleProbe {
    public static let tailscaleBinary = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    /// Extracts peer `CurAddr` IP (port stripped) for the configured `peerTailscaleIP` from Tailscale JSON.
    public static func extractPeerCurAddrIP(jsonData: Data, peerTailscaleIP: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let peers = root["Peer"] as? [String: Any] else {
            return nil
        }
        for (_, val) in peers {
            guard let peer = val as? [String: Any],
                  let ips = peer["TailscaleIPs"] as? [String],
                  ips.contains(peerTailscaleIP) else {
                continue
            }
            if let online = peer["Online"] as? Bool, !online {
                return nil
            }
            guard let curAddr = peer["CurAddr"] as? String else { return nil }
            return IPParser.extractIPFromCurAddr(curAddr)
        }
        return nil
    }

    public static func queryPeerCurAddrIP(peerTailscaleIP: String, timeoutSeconds: Double = 3.0) -> String? {
        guard FileManager.default.isExecutableFile(atPath: tailscaleBinary) else {
            return nil
        }
        do {
            let res = try SubprocessLauncher.runWithTimeout(
                executable: tailscaleBinary,
                arguments: ["status", "--json"],
                timeoutSeconds: timeoutSeconds,
                maxStdoutBytes: 2 * 1024 * 1024,
                maxStderrBytes: 4096
            )
            guard !res.timedOut, res.exitCode == 0 else { return nil }
            return extractPeerCurAddrIP(jsonData: res.stdout, peerTailscaleIP: peerTailscaleIP)
        } catch {
            return nil
        }
    }
}

public enum StaticNotificationMessage: Sendable {
    case directorySkipped
    case imageRejectedTooLarge
    case fileRejectedTooLarge
    case quotaExceeded
    case remoteOverrideExpired
    case taskDirtyHolding
    case clipboardRestoreFailed

    public var text: String {
        switch self {
        case .directorySkipped:
            return "Folders are not synced; transfer directories over SMB or AirDrop instead."
        case .imageRejectedTooLarge:
            return "Image exceeds resolution or size limits; sync skipped."
        case .fileRejectedTooLarge:
            return "File exceeds size limit or contains unsupported items; sync skipped."
        case .quotaExceeded:
            return "Receive cache quota or free disk threshold reached; transfer rejected."
        case .remoteOverrideExpired:
            return "Temporary remote-override lease expired; sync paused."
        case .taskDirtyHolding:
            return "External task exited abnormally; clipboard sync stays paused. Verify and run 'lan-clipboard clear-dirty'."
        case .clipboardRestoreFailed:
            return "External task failed to restore clipboard safely; sync stays paused for manual review."
        }
    }
}

public enum StaticNotifier {
    public static func notify(_ message: StaticNotificationMessage, log: StructuredLog? = nil) {
        DispatchQueue.global(qos: .utility).async {
            let script = "display notification \"\(message.text)\" with title \"lan-clipboard\""
            do {
                let res = try SubprocessLauncher.runWithTimeout(
                    executable: "/usr/bin/osascript",
                    arguments: ["-e", script],
                    timeoutSeconds: 2.0,
                    maxStdoutBytes: 256,
                    maxStderrBytes: 256
                )
                log?.emit(.notifySent, reason: res.timedOut ? .timeout : (res.exitCode == 0 ? .ok : .internalError))
            } catch {
                log?.emit(.notifySent, reason: .internalError)
            }
        }
    }
}

public enum ScreenSharingDetector {
    /// Checks for an active native macOS Screen Sharing session in-process via `sysctl(KERN_PROC_ALL)`.
    public static func isNativeScreenSharingActive() -> Bool {
        // Use in-process sysctl KERN_PROC_ALL (zero subprocesses) to detect active screensharingd session helper `ScreensharingAgent`
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size: Int = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return false }
        let count = size / MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count + 16)
        var actualSize = procs.count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &procs, &actualSize, nil, 0) == 0 else { return false }
        let n = actualSize / MemoryLayout<kinfo_proc>.stride
        for i in 0..<n {
            var p = procs[i]
            let comm = withUnsafePointer(to: &p.kp_proc.p_comm) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: 17) { String(cString: $0) }
            }
            if comm == "ScreensharingAg" || comm == "screensharingd" {
                // `screensharingd` only spawns while an active remote VNC/Screen Sharing connection is attached
                // when launched on demand by launchd.
                if comm == "screensharingd" { return true }
            }
        }
        return false
    }
}
