import Foundation
import Darwin
import LanClipboardCore

// Ignore SIGPIPE so peer disconnects surface as EPIPE instead of terminating the daemon.
signal(SIGPIPE, SIG_IGN)

let args = CommandLine.arguments
let supportDirDefault = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/lan-clipboard")

func loadConfig() -> AppConfig {
    let customPath = ProcessInfo.processInfo.environment["LAN_CLIPBOARD_CONFIG"]
    let path = customPath ?? AppConfig.defaultPath()
    do {
        return try AppConfig.load(from: path)
    } catch {
        fputs("lan-clipboard: invalid config at \(path)\n", stderr)
        exit(2)
    }
}

func printControlReplyAndExit(_ reply: String) -> Never {
    print(reply)
    if let data = reply.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let ok = obj["ok"] as? Bool {
        exit(ok ? 0 : 1)
    }
    exit(1)
}

if args.count < 2 {
    fputs("usage: lan-clipboard --initiator-daemon | --responder-daemon | --bridge | status | pause [seconds] | resume [token] | clear-dirty | allow-remote on [minutes] | off | clip-snapshot | clip-write --expected-change-count <c>\n", stderr)
    exit(2)
}

switch args[1] {
case "--initiator-daemon":
    let cfg = loadConfig()
    guard cfg.role == .initiator else { fputs("config role must be initiator\n", stderr); exit(2) }
    let log = StructuredLog(path: StructuredLog.defaultPath(), role: .initiator)
    do {
        let daemon = InitiatorDaemon(config: cfg, log: log)
        try daemon.run()
    } catch SecurityPathError.lockBusy {
        log.emit(.lockBusy)
        exit(0)
    } catch {
        log.emit(.daemonStop, reason: .internalError)
        exit(1)
    }

case "--responder-daemon":
    let cfg = loadConfig()
    guard cfg.role == .responder else { fputs("config role must be responder\n", stderr); exit(2) }
    let log = StructuredLog(path: StructuredLog.defaultPath(), role: .responder)
    do {
        let daemon = ResponderDaemon(config: cfg, log: log)
        try daemon.run()
    } catch SecurityPathError.lockBusy {
        log.emit(.lockBusy)
        exit(0)
    } catch {
        log.emit(.daemonStop, reason: .internalError)
        exit(1)
    }

case "--bridge":
    let cfgPath = ProcessInfo.processInfo.environment["LAN_CLIPBOARD_CONFIG"] ?? AppConfig.defaultPath()
    let supportDir: String
    if let cfg = try? AppConfig.load(from: cfgPath) {
        supportDir = cfg.resolvedSupportDir()
    } else {
        supportDir = supportDirDefault
    }
    let sock = (supportDir as NSString).appendingPathComponent("responder.sock")
    exit(BridgeRunner.run(socketPath: sock))

case "clip-snapshot":
    exit(CLIRunner.runClipSnapshot())

case "clip-write":
    guard args.count >= 4, args[2] == "--expected-change-count", let expected = Int(args[3]) else {
        fputs("usage: lan-clipboard clip-write --expected-change-count <int>\n", stderr)
        exit(2)
    }
    exit(CLIRunner.runClipWrite(expectedChangeCount: expected))

case "status":
    let cfg = loadConfig()
    let sock = CLIRunner.defaultControlSocket(role: cfg.role, supportDir: cfg.resolvedSupportDir())
    do {
        print(try ControlClient.send(socketPath: sock, command: "STATUS"))
        exit(0)
    } catch {
        fputs("daemon not running\n", stderr)
        exit(1)
    }

case "pause":
    let cfg = loadConfig()
    let sock = CLIRunner.defaultControlSocket(role: cfg.role, supportDir: cfg.resolvedSupportDir())
    let secs = args.count >= 3 ? (Int(args[2]) ?? 3600) : 3600
    let token = "cli-\(UUID().uuidString.lowercased().prefix(8))"
    do {
        printControlReplyAndExit(try ControlClient.send(socketPath: sock, command: "PAUSE_REQ \(token) \(secs)"))
    } catch {
        fputs("pause failed\n", stderr)
        exit(1)
    }

case "resume":
    let cfg = loadConfig()
    let sock = CLIRunner.defaultControlSocket(role: cfg.role, supportDir: cfg.resolvedSupportDir())
    let cmd = args.count >= 3 ? "RESUME_REQ \(args[2])" : "RESUME_REQ"
    do {
        printControlReplyAndExit(try ControlClient.send(socketPath: sock, command: cmd))
    } catch {
        fputs("resume failed\n", stderr)
        exit(1)
    }

case "clear-dirty":
    let cfg = loadConfig()
    let sock = CLIRunner.defaultControlSocket(role: cfg.role, supportDir: cfg.resolvedSupportDir())
    do {
        printControlReplyAndExit(try ControlClient.send(socketPath: sock, command: "CLEAR_DIRTY"))
    } catch {
        fputs("clear-dirty failed\n", stderr)
        exit(1)
    }

case "allow-remote":
    let cfg = loadConfig()
    let sock = CLIRunner.defaultControlSocket(role: cfg.role, supportDir: cfg.resolvedSupportDir())
    guard args.count >= 3 else {
        fputs("usage: lan-clipboard allow-remote on [minutes] | off\n", stderr)
        exit(2)
    }
    let cmd: String
    if args[2] == "on" {
        if args.count >= 4, let m = Int(args[3]), m > 0 {
            cmd = "ALLOW_REMOTE_ON \(m)"
        } else {
            cmd = "ALLOW_REMOTE_ON"
        }
    } else if args[2] == "off" {
        cmd = "ALLOW_REMOTE_OFF"
    } else {
        fputs("usage: lan-clipboard allow-remote on [minutes] | off\n", stderr)
        exit(2)
    }
    do {
        printControlReplyAndExit(try ControlClient.send(socketPath: sock, command: cmd))
    } catch {
        fputs("allow-remote failed\n", stderr)
        exit(1)
    }

default:
    fputs("unknown command\n", stderr)
    exit(2)
}
