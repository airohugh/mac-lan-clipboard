import Foundation
import Darwin

public enum ConfigError: Error, Equatable {
    case invalidJSON
    case missingField(String)
    case invalidRole
    case invalidMode
    case invalidIP(String)
    case invalidCIDR(String)
    case invalidToken(String)
    case invalidPath(String)
    case symlinkRejected(String)
    case outOfRange(String)
}

public enum DeviceRole: String, Codable, Sendable {
    case initiator
    case responder
}

public enum OperatingMode: String, Codable, Sendable {
    case lanOnly = "lan_only"
}

public struct CIDRBlock: Equatable, Sendable {
    public let raw: String
    private let family: Int32
    private let networkBytes: [UInt8]
    private let prefixLength: Int

    public init(parsing raw: String) throws {
        let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw ConfigError.invalidCIDR(raw) }
        let ipStr = String(parts[0])
        guard let prefix = Int(parts[1]), prefix >= 0 else { throw ConfigError.invalidCIDR(raw) }

        if let v4 = IPParser.parseIPv4(ipStr) {
            guard prefix <= 32 else { throw ConfigError.invalidCIDR(raw) }
            self.raw = raw
            self.family = AF_INET
            self.networkBytes = v4
            self.prefixLength = prefix
        } else if let v6 = IPParser.parseIPv6(ipStr) {
            guard prefix <= 128 else { throw ConfigError.invalidCIDR(raw) }
            self.raw = raw
            self.family = AF_INET6
            self.networkBytes = v6
            self.prefixLength = prefix
        } else {
            throw ConfigError.invalidCIDR(raw)
        }
    }

    public func contains(ip: String) -> Bool {
        let targetBytes: [UInt8]?
        if family == AF_INET {
            targetBytes = IPParser.parseIPv4(ip)
        } else {
            targetBytes = IPParser.parseIPv6(ip)
        }
        guard let bytes = targetBytes, bytes.count == networkBytes.count else { return false }
        let fullBytes = prefixLength / 8
        let remBits = prefixLength % 8
        for i in 0..<fullBytes {
            if bytes[i] != networkBytes[i] { return false }
        }
        if remBits > 0 {
            let mask: UInt8 = 0xFF << (8 - remBits)
            if (bytes[fullBytes] & mask) != (networkBytes[fullBytes] & mask) {
                return false
            }
        }
        return true
    }
}

public enum IPParser {
    public static func isValidIP(_ s: String) -> Bool {
        guard !s.isEmpty, !s.hasPrefix("-") else { return false }
        return parseIPv4(s) != nil || parseIPv6(s) != nil
    }

    public static func parseIPv4(_ s: String) -> [UInt8]? {
        var addr = in_addr()
        let res = s.withCString { inet_pton(AF_INET, $0, &addr) }
        guard res == 1 else { return nil }
        return withUnsafeBytes(of: addr.s_addr) { Array($0) }
    }

    public static func parseIPv6(_ s: String) -> [UInt8]? {
        var addr = in6_addr()
        let res = s.withCString { inet_pton(AF_INET6, $0, &addr) }
        guard res == 1 else { return nil }
        return withUnsafeBytes(of: addr) { Array($0) }
    }

    /// Strips `:port` from Tailscale `CurAddr` (handles both `1.2.3.4:41641` and `[fd7a::1]:41641`).
    public static func extractIPFromCurAddr(_ curAddr: String) -> String? {
        let trimmed = curAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let ip = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            return parseIPv6(ip) != nil ? ip : nil
        }
        if let lastColon = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<lastColon])
            let portStr = String(trimmed[trimmed.index(after: lastColon)...])
            guard let port = Int(portStr), port > 0, port <= 65535 else { return nil }
            if parseIPv4(host) != nil { return host }
        }
        if isValidIP(trimmed) { return trimmed }
        return nil
    }
}

public enum HardCaps {
    public static let maxTextBytes: Int64 = 10 * 1024 * 1024
    public static let maxImageBytes: Int64 = 50 * 1024 * 1024
    public static let maxImageTranscodeInputBytes: Int64 = 25 * 1024 * 1024
    public static let maxImageTranscodeDimension: Int = 6144
    public static let maxImageTranscodePixels: Int64 = 12_582_912 // 12M
    public static let maxImagePassthroughDimension: Int = 8192
    public static let maxImagePassthroughPixels: Int64 = 33_554_432 // 32M
    public static let maxFileBytes: Int64 = 100 * 1024 * 1024
    public static let maxFileCount: Int = 200
    public static let maxChunkPayloadBytes: Int = 262_144 // 256KB
    public static let maxBeginHeaderBytes: Int = 262_144 // 256KB
    public static let maxEndHeaderBytes: Int = 65_536 // 64KB
    public static let maxControlHeaderBytes: Int = 16_384 // 16KB
    public static let maxFileNameUTF8Bytes: Int = 255
    public static let maxFileIDBytes: Int = 16
    public static let maxAllowRemoteMinutes: Int = 480
    public static let minPollMs: Int = 50
    public static let maxPollMs: Int = 5000
    public static let minStableDelayMs: Int = 50
    public static let maxStableDelayMs: Int = 2000
    public static let maxDirMB: Int = 4096
    public static let minFreeDiskGB: Int = 1
    public static let maxMinFreeDiskGB: Int = 100
}

public struct AppConfig: Equatable, Sendable {
    public let role: DeviceRole
    public let mode: OperatingMode
    public let peerTailscaleIP: String
    public let peerUser: String
    public let identityFile: String
    public let knownHostsFile: String
    public let hostKeyAlias: String
    public let trustedLanCIDRs: [CIDRBlock]
    public let remoteBin: String
    public let allowRemoteDefaultMin: Int
    public let allowRemoteMaxMin: Int
    public let pollMs: Int
    public let stableDelayMs: Int
    public let maxTextMB: Int
    public let maxImageMB: Int
    public let maxFileMB: Int
    public let maxFileCount: Int
    public let downloadsSubdir: String
    public let maxDirMB: Int
    public let minFreeDiskGB: Int
    public let supportSubdir: String

    public var maxTextBytes: Int64 { Int64(maxTextMB) * 1024 * 1024 }
    public var maxImageBytes: Int64 { Int64(maxImageMB) * 1024 * 1024 }
    public var maxFileBytes: Int64 { Int64(maxFileMB) * 1024 * 1024 }
    public var maxDirBytes: Int64 { Int64(maxDirMB) * 1024 * 1024 }
    public var minFreeDiskBytes: Int64 { Int64(minFreeDiskGB) * 1024 * 1024 * 1024 }

    public func resolvedDownloadsDir(home: String = NSHomeDirectory()) -> String {
        return URL(fileURLWithPath: home).appendingPathComponent(downloadsSubdir).standardizedFileURL.path
    }

    public func resolvedSupportDir(home: String = NSHomeDirectory()) -> String {
        return URL(fileURLWithPath: home).appendingPathComponent(supportSubdir).standardizedFileURL.path
    }

    public func isTrustedLanIP(_ ip: String) -> Bool {
        return trustedLanCIDRs.contains { $0.contains(ip: ip) }
    }

    public static func defaultPath(home: String = NSHomeDirectory()) -> String {
        return (home as NSString).appendingPathComponent(".config/lan-clipboard/config.json")
    }

    private struct RawConfig: Decodable {
        var role: String?
        var mode: String?
        var peer_tailscale_ip: String?
        var peer_user: String?
        var identity_file: String?
        var known_hosts_file: String?
        var host_key_alias: String?
        var trusted_lan_cidrs: [String]?
        var remote_bin: String?
        var allow_remote_default_min: Int?
        var allow_remote_max_min: Int?
        var poll_ms: Int?
        var stable_delay_ms: Int?
        var max_text_mb: Int?
        var max_image_mb: Int?
        var max_file_mb: Int?
        var max_file_count: Int?
        var downloads_subdir: String?
        var max_dir_mb: Int?
        var min_free_disk_gb: Int?
        var support_subdir: String?
    }

    public static func load(from path: String = defaultPath(), home: String = NSHomeDirectory(), checkSymlinksOnSSHFiles: Bool = true) throws -> AppConfig {
        var st = stat()
        guard lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ConfigError.symlinkRejected(path)
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try parse(data: data, home: home, checkSymlinksOnSSHFiles: checkSymlinksOnSSHFiles)
    }

    public static func parse(data: Data, home: String = NSHomeDirectory(), checkSymlinksOnSSHFiles: Bool = true) throws -> AppConfig {
        let raw: RawConfig
        do {
            raw = try JSONDecoder().decode(RawConfig.self, from: data)
        } catch {
            throw ConfigError.invalidJSON
        }

        guard let roleStr = raw.role, let role = DeviceRole(rawValue: roleStr) else {
            throw ConfigError.invalidRole
        }
        let modeStr = raw.mode ?? OperatingMode.lanOnly.rawValue
        guard let mode = OperatingMode(rawValue: modeStr) else {
            throw ConfigError.invalidMode
        }

        let peerIP = try requireString(raw.peer_tailscale_ip, "peer_tailscale_ip")
        guard IPParser.isValidIP(peerIP) else {
            throw ConfigError.invalidIP(peerIP)
        }

        let peerUser = try validateSafeToken(try requireString(raw.peer_user, "peer_user"), field: "peer_user")
        let hostKeyAlias = try validateSafeToken(try requireString(raw.host_key_alias, "host_key_alias"), field: "host_key_alias")
        let remoteBin = try requireString(raw.remote_bin, "remote_bin")
        guard remoteBin.hasPrefix("/"), !remoteBin.contains("\n"), !remoteBin.contains("\r"), !remoteBin.contains("\0") else {
            throw ConfigError.invalidPath("remote_bin")
        }

        let identityFile = try requireString(raw.identity_file, "identity_file")
        guard identityFile.hasPrefix("/"), !identityFile.hasPrefix("-") else {
            throw ConfigError.invalidPath("identity_file")
        }
        let knownHostsFile = raw.known_hosts_file ?? (home as NSString).appendingPathComponent(".ssh/known_hosts")
        guard knownHostsFile.hasPrefix("/"), !knownHostsFile.hasPrefix("-") else {
            throw ConfigError.invalidPath("known_hosts_file")
        }
        if checkSymlinksOnSSHFiles {
            try rejectSymlinkIfExists(identityFile)
            try rejectSymlinkIfExists(knownHostsFile)
        }

        guard let rawCIDRs = raw.trusted_lan_cidrs, !rawCIDRs.isEmpty else {
            throw ConfigError.missingField("trusted_lan_cidrs")
        }
        let cidrs = try rawCIDRs.map { try CIDRBlock(parsing: $0) }

        let allowDefault = raw.allow_remote_default_min ?? 120
        let allowMax = raw.allow_remote_max_min ?? 480
        guard allowMax >= 1, allowMax <= HardCaps.maxAllowRemoteMinutes, allowDefault >= 1, allowDefault <= allowMax else {
            throw ConfigError.outOfRange("allow_remote_min")
        }

        let pollMs = raw.poll_ms ?? 250
        guard pollMs >= HardCaps.minPollMs, pollMs <= HardCaps.maxPollMs else {
            throw ConfigError.outOfRange("poll_ms")
        }
        let stableMs = raw.stable_delay_ms ?? 250
        guard stableMs >= HardCaps.minStableDelayMs, stableMs <= HardCaps.maxStableDelayMs else {
            throw ConfigError.outOfRange("stable_delay_ms")
        }

        let maxTextMB = raw.max_text_mb ?? 10
        guard maxTextMB >= 1, Int64(maxTextMB) * 1024 * 1024 <= HardCaps.maxTextBytes else {
            throw ConfigError.outOfRange("max_text_mb")
        }
        let maxImageMB = raw.max_image_mb ?? 50
        guard maxImageMB >= 1, Int64(maxImageMB) * 1024 * 1024 <= HardCaps.maxImageBytes else {
            throw ConfigError.outOfRange("max_image_mb")
        }
        let maxFileMB = raw.max_file_mb ?? 100
        guard maxFileMB >= 1, Int64(maxFileMB) * 1024 * 1024 <= HardCaps.maxFileBytes else {
            throw ConfigError.outOfRange("max_file_mb")
        }
        let maxFileCount = raw.max_file_count ?? 200
        guard maxFileCount >= 1, maxFileCount <= HardCaps.maxFileCount else {
            throw ConfigError.outOfRange("max_file_count")
        }

        let downloadsSubdir = try validateHomeSubdir(raw.downloads_subdir ?? "Downloads/lan-clipboard", home: home, field: "downloads_subdir")
        let supportSubdir = try validateHomeSubdir(raw.support_subdir ?? "Library/Application Support/lan-clipboard", home: home, field: "support_subdir")

        let maxDirMB = raw.max_dir_mb ?? (role == .initiator ? 500 : 1024)
        guard maxDirMB >= 1, maxDirMB <= HardCaps.maxDirMB else {
            throw ConfigError.outOfRange("max_dir_mb")
        }
        let minFreeDiskGB = raw.min_free_disk_gb ?? 5
        guard minFreeDiskGB >= HardCaps.minFreeDiskGB, minFreeDiskGB <= HardCaps.maxMinFreeDiskGB else {
            throw ConfigError.outOfRange("min_free_disk_gb")
        }

        return AppConfig(
            role: role,
            mode: mode,
            peerTailscaleIP: peerIP,
            peerUser: peerUser,
            identityFile: identityFile,
            knownHostsFile: knownHostsFile,
            hostKeyAlias: hostKeyAlias,
            trustedLanCIDRs: cidrs,
            remoteBin: remoteBin,
            allowRemoteDefaultMin: allowDefault,
            allowRemoteMaxMin: allowMax,
            pollMs: pollMs,
            stableDelayMs: stableMs,
            maxTextMB: maxTextMB,
            maxImageMB: maxImageMB,
            maxFileMB: maxFileMB,
            maxFileCount: maxFileCount,
            downloadsSubdir: downloadsSubdir,
            maxDirMB: maxDirMB,
            minFreeDiskGB: minFreeDiskGB,
            supportSubdir: supportSubdir
        )
    }

    private static func requireString(_ v: String?, _ field: String) throws -> String {
        guard let v, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConfigError.missingField(field)
        }
        return v
    }

    private static func validateSafeToken(_ s: String, field: String) throws -> String {
        guard !s.isEmpty, !s.hasPrefix("-") else {
            throw ConfigError.invalidToken(field)
        }
        for scalar in s.unicodeScalars {
            if scalar.value < 0x21 || scalar.value == 0x7F {
                throw ConfigError.invalidToken(field)
            }
        }
        return s
    }

    private static func validateHomeSubdir(_ subdir: String, home: String, field: String) throws -> String {
        guard !subdir.isEmpty, !subdir.hasPrefix("/"), !subdir.contains("\0") else {
            throw ConfigError.invalidPath(field)
        }
        let comps = subdir.split(separator: "/")
        if comps.contains("..") {
            throw ConfigError.invalidPath(field)
        }
        let homeURL = URL(fileURLWithPath: home, isDirectory: true).standardizedFileURL
        let resolved = homeURL.appendingPathComponent(subdir).standardizedFileURL
        let homePrefix = homeURL.path.hasSuffix("/") ? homeURL.path : homeURL.path + "/"
        guard resolved.path.hasPrefix(homePrefix) else {
            throw ConfigError.invalidPath(field)
        }
        return subdir
    }

    private static func rejectSymlinkIfExists(_ path: String) throws {
        var st = stat()
        if lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw ConfigError.symlinkRejected(path)
            }
        }
    }
}
