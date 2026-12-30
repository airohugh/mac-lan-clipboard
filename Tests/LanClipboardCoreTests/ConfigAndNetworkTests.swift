import XCTest
import Foundation
import Darwin
@testable import LanClipboardCore

final class ConfigAndNetworkTests: XCTestCase {
    private func validJSON(overrides: [String: Any] = [:]) -> Data {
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

    func testValidConfigAndCIDRMatching() throws {
        let cfg = try AppConfig.parse(data: validJSON(), home: "/Users/test", checkSymlinksOnSSHFiles: false)
        XCTAssertTrue(cfg.isTrustedLanIP("192.0.2.10"))
        XCTAssertFalse(cfg.isTrustedLanIP("198.51.100.20"))
        XCTAssertFalse(cfg.isTrustedLanIP("203.0.113.10"))
    }

    func testRejectsTraversalAndLeadingDashAndOverCap() {
        XCTAssertThrowsError(try AppConfig.parse(data: validJSON(overrides: ["peer_tailscale_ip": "-oProxyCommand=id"]), home: "/Users/test", checkSymlinksOnSSHFiles: false))
        XCTAssertThrowsError(try AppConfig.parse(data: validJSON(overrides: ["peer_user": "-root"]), home: "/Users/test", checkSymlinksOnSSHFiles: false))
        XCTAssertThrowsError(try AppConfig.parse(data: validJSON(overrides: ["downloads_subdir": "../escape"]), home: "/Users/test", checkSymlinksOnSSHFiles: false))
        XCTAssertThrowsError(try AppConfig.parse(data: validJSON(overrides: ["downloads_subdir": "/tmp/abs"]), home: "/Users/test", checkSymlinksOnSSHFiles: false))
        XCTAssertThrowsError(try AppConfig.parse(data: validJSON(overrides: ["max_file_mb": 200]), home: "/Users/test", checkSymlinksOnSSHFiles: false))
        XCTAssertThrowsError(try AppConfig.parse(data: validJSON(overrides: ["max_file_count": 201]), home: "/Users/test", checkSymlinksOnSSHFiles: false))
        XCTAssertThrowsError(try AppConfig.parse(data: validJSON(overrides: ["allow_remote_max_min": 500]), home: "/Users/test", checkSymlinksOnSSHFiles: false))
    }

    func testSSHCommandPinsTargetAndIsolatesConfig() throws {
        let cfg = try AppConfig.parse(data: validJSON(), home: "/Users/test", checkSymlinksOnSSHFiles: false)
        let args = SSHCommandBuilder.arguments(for: cfg)
        XCTAssertEqual(args.first, "-F")
        XCTAssertEqual(args[1], "/dev/null")
        XCTAssertTrue(args.contains("ProxyCommand=none"))
        XCTAssertTrue(args.contains("ProxyJump=none"))
        XCTAssertTrue(args.contains("RemoteCommand=none"))
        XCTAssertTrue(args.contains("ClearAllForwardings=yes"))
        XCTAssertTrue(args.contains("UserKnownHostsFile=/tmp/fake_known_hosts"))
        XCTAssertEqual(args.suffix(4), ["--", "203.0.113.2", "'/Users/peeruser/bin/lan-clipboard'", "--bridge"])
    }

    func testTailscaleCurAddrExtraction() {
        let json = """
        {"Peer":{"node1":{"TailscaleIPs":["203.0.113.2","2001:db8::2"],"CurAddr":"192.0.2.10:41641","Online":true}}}
        """.data(using: .utf8)!
        XCTAssertEqual(TailscaleProbe.extractPeerCurAddrIP(jsonData: json, peerTailscaleIP: "203.0.113.2"), "192.0.2.10")

        let offline = """
        {"Peer":{"node1":{"TailscaleIPs":["203.0.113.2"],"CurAddr":"192.0.2.10:41641","Online":false}}}
        """.data(using: .utf8)!
        XCTAssertNil(TailscaleProbe.extractPeerCurAddrIP(jsonData: offline, peerTailscaleIP: "203.0.113.2"))

        let ipv6 = """
        {"Peer":{"node1":{"TailscaleIPs":["203.0.113.2"],"CurAddr":"[2001:db8::1]:41641","Online":true}}}
        """.data(using: .utf8)!
        XCTAssertEqual(TailscaleProbe.extractPeerCurAddrIP(jsonData: ipv6, peerTailscaleIP: "203.0.113.2"), "2001:db8::1")
    }
}
