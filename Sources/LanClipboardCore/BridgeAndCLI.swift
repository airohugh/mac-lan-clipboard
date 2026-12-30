import Foundation
import AppKit
import Darwin

/// Transparent full-duplex stdio <-> Unix Domain Socket forwarder used by SSH remote command (`--bridge`).
/// Strictly emits only binary protocol frames on stdout.
public enum BridgeRunner {
    public static func run(socketPath: String) -> Int32 {
        let sockFD: Int32
        do {
            sockFD = try UnixSocket.connect(path: socketPath)
        } catch {
            return 1
        }
        defer { close(sockFD) }

        let group = DispatchGroup()
        let done = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        done.initialize(to: 0)
        defer { done.deallocate() }

        // stdin -> socket
        group.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            defer { group.leave() }
            Self.pump(from: STDIN_FILENO, to: sockFD, stopFlag: done)
            _ = shutdown(sockFD, SHUT_WR)
        }

        // socket -> stdout
        group.enter()
        DispatchQueue.global(qos: .userInteractive).async {
            defer { group.leave() }
            Self.pump(from: sockFD, to: STDOUT_FILENO, stopFlag: done)
            done.pointee = 1
        }

        group.wait()
        return 0
    }

    private static func pump(from src: Int32, to dst: Int32, stopFlag: UnsafeMutablePointer<Int32>) {
        var buf = [UInt8](repeating: 0, count: HardCaps.maxChunkPayloadBytes)
        while stopFlag.pointee == 0 {
            let n = read(src, &buf, buf.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            var off = 0
            while off < n {
                let w = buf.withUnsafeBufferPointer { ptr -> Int in
                    guard let base = ptr.baseAddress else { return -1 }
                    return write(dst, base.advanced(by: off), n - off)
                }
                if w <= 0 {
                    if w < 0 && errno == EINTR { continue }
                    return
                }
                off += w
            }
        }
    }
}

public enum ControlClient {
    public static func send(socketPath: String, command: String, timeoutSec: Double = 5.0) throws -> String {
        let fd = try UnixSocket.connect(path: socketPath)
        defer { close(fd) }

        var tv = timeval(tv_sec: Int(timeoutSec), tv_usec: Int32((timeoutSec.truncatingRemainder(dividingBy: 1.0)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let out = Array((command + "\n").utf8)
        var off = 0
        while off < out.count {
            let n = out.withUnsafeBufferPointer { write(fd, $0.baseAddress!.advanced(by: off), out.count - off) }
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                throw SecurityPathError.socketFailed(errno)
            }
            off += n
        }

        var resp = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw SecurityPathError.socketFailed(errno)
            }
            resp.append(contentsOf: buf[0..<n])
            if buf[0..<n].contains(0x0A) { break }
        }
        return String(data: resp, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

public enum CLIRunner {
    public static func defaultControlSocket(role: DeviceRole, supportDir: String) -> String {
        let name = role == .initiator ? "initiator-ctrl.sock" : "responder-ctrl.sock"
        return (supportDir as NSString).appendingPathComponent(name)
    }

    public static func runClipSnapshot() -> Int32 {
        let snap = PasteboardEngine.snapshot(pb: .general)
        guard let data = try? JSONEncoder().encode(snap),
              let line = String(data: data, encoding: .utf8) else { return 1 }
        print(line)
        return 0
    }

    public static func runClipWrite(expectedChangeCount: Int) -> Int32 {
        let stdinData = FileHandle.standardInput.readDataToEndOfFile()
        let text = String(data: stdinData, encoding: .utf8) ?? ""
        let res = PasteboardEngine.writeExpected(pb: .general, expectedChangeCount: expectedChangeCount, text: text)
        guard let data = try? JSONEncoder().encode(res),
              let line = String(data: data, encoding: .utf8) else { return 1 }
        print(line)
        if res.conflict { return 3 }
        return res.ok ? 0 : 1
    }
}
