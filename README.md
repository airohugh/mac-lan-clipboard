[English](README.md) | [简体中文](README.zh-CN.md)

# mac-lan-clipboard

> **Note:** Personal project — issues and PRs are welcome, but response and maintenance are best-effort (no SLA).

A zero-dependency, native Swift clipboard sync daemon for **two macOS machines** connected over a trusted LAN / Tailscale direct link.

No JVM, no Electron, no GUI, no menu-bar app, no cloud relay. It runs as an `Aqua` `LaunchAgent` on each Mac, reads/writes `NSPasteboard` strictly in-process, and syncs **plain text**, **images** (preserving alpha, never writing BMP), and **regular files** (multi-select up to 200 files) over a single hardened `/usr/bin/ssh` tunnel.

## Architecture

```text
[Initiator Mac · Aqua GUI Session]                   [Responder Mac · Aqua GUI Session]
┌────────────────────────────────────┐               ┌────────────────────────────────────┐
│ LaunchAgent: dev.mac-lan-clipboard │               │ LaunchAgent: dev.mac-lan-clipboard │
│  --initiator-daemon                │               │  --responder-daemon                │
│  • flock daemon.lock (exact PID)   │               │  • flock daemon.lock (exact PID)   │
│  • initiator-ctrl.sock + pause lock│               │  • DispatchSource event loop       │
│  • Level-triggered LAN CIDR gate   │               │  • responder.sock (0600, umask 077)│
│  • In-process NSPasteboard I/O     │               │  • 0 polling when disconnected     │
│  • Default cache quota 500MB       │               │  • Default cache quota 1GB         │
└─────────────────┬──────────────────┘               └─────────────────▲──────────────────┘
                  │ stdin/stdout (non-blocking, stderr≤4KB)            │ Unix Domain Socket
                  ▼                                                    │ (UID check + preempt)
  /usr/bin/ssh (posix_spawn, own pgroup)                    ┌──────────┴──────────┐
    -F /dev/null -T -o BatchMode=yes                        │ --bridge            │
    -o Hostname=<peer_tailscale_ip>                         │ (256KB full-duplex  │
    -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes      │  stdio↔socket relay,│
    -o ProxyCommand=none -o ProxyJump=none                  │  binary frames only)│
    -o ClearAllForwardings=yes -o ForwardAgent=no           └─────────────────────┘
    -o ControlMaster=no -o ConnectTimeout=5
    -- <peer_tailscale_ip> <remote_bin> --bridge
```

- **Initiator** actively dials the responder over SSH when the peer's Tailscale `CurAddr` falls inside `trusted_lan_cidrs` (or during an explicit `allow-remote` lease).
- **Responder** listens passively on `responder.sock` (via `--bridge`) and cancels pasteboard polling completely when disconnected (zero timer wakeups on battery).
- On near-simultaneous concurrent copies, tie-breaking is deterministic (`responder > initiator`) so both peers converge to the same clipboard state.

## Measured Performance & Resource Footprint

Measured on Apple Silicon (`arm64`) macOS machines:

| Metric | Measured Result |
|---|---|
| Release binary size (`swiftc -O`) | **~1.1 MB** single binary, zero third-party deps |
| Idle / 100MB file streaming RSS | **~25 MB** (≤ 30 MB budget) |
| 1KB text / ~1MB PNG end-to-end sync | **< 1 second** (`ContinuousClock` loop, 10 runs/direction) |
| 68.3 MB raw PNG 256KB streaming read | Peak `phys_footprint` **2.1 MB** / RSS **8.8 MB** (0.038s) |
| 12M-pixel (4096×3072) JPEG → PNG via **file URL** | Peak `fp=53.0 MB` / RSS `77.4 MB`, drops to `fp=4.9 MB` / RSS `13.9 MB` in 5s |
| 12M-pixel TIFF → PNG via **file URL** | Peak `fp=52.9 MB` / RSS `109.1 MB`, drops to `fp=4.9 MB` / RSS `13.2 MB` in 5s |
| 12M-pixel PNG → TIFF via **file URL** | Peak `fp=52.5 MB` / RSS `102.7 MB`, drops to `fp=4.5 MB` / RSS `13.0 MB` in 5s |
| *Contrast:* 12M-pixel JPEG → PNG via **in-memory `Data`** | Peak `fp=105.9 MB` / RSS `114.6 MB`, stays at `fp=58.0 MB` / RSS `66.8 MB` after 5s |

> Because in-memory `NSMutableData` ImageIO transcoding retains heap pages, **all decoding/transcoding in this project goes strictly through temporary file URLs** (`CGImageSourceCreateWithURL` / `CGImageDestinationCreateWithURL`), serialized under a process-wide mutex (concurrency = 1). Pure PNG images between 12M and 32M pixels (≤ 8192px edge, ≤ 50 MB) pass through raw without decoding.

## Runtime Dependencies

| Dependency | License | Installed By | Official Link |
|---|---|---|---|
| macOS 14+ system frameworks (`AppKit`, `ImageIO`, `CryptoKit`, `CoreGraphics`, `UniformTypeIdentifiers`) | Proprietary (Apple) | OS built-in | https://developer.apple.com/macos/ |
| `/usr/bin/ssh` (OpenSSH) | BSD-style | OS built-in | https://www.openssh.com/ |
| Tailscale (client CLI `Tailscale status --json`) | BSD-3-Clause (client) / Proprietary (service) | User-installed (not bundled) | https://tailscale.com/ |

## Quick Start

### 1. Prerequisites
- Two Macs running macOS 14+ with Command Line Tools (`swiftc`).
- Tailscale connected on both machines.
- Passwordless SSH key auth from the **initiator** to the **responder** using the responder's Tailscale IP.
- Disable other cross-device clipboard sync tools (e.g., Universal Clipboard / Synergy / IME clipboard sync) if they fight over `NSPasteboard`.

### 2. Build & Run Unit Tests
The standalone `swiftc` script avoids SwiftPM / `XCTest.framework` dependencies on Command Line Tools installs (`Package.swift` and `Tests/LanClipboardCoreTests/` are included for full Xcode environments):

```bash
bash scripts/build_and_test.sh all
```

### 3. Configure Both Machines
Copy the matching template to `~/.config/lan-clipboard/config.json` (`0700` dir) and replace every placeholder:
- Initiator: `configs/initiator.config.example.json`
- Responder: `configs/responder.config.example.json`

> **Tip:** Only list LAN subnets you truly trust in `trusted_lan_cidrs` (for example, avoid default home/café router `/24` subnets that untrusted networks also reuse).

### 4. Install & Load LaunchAgent
Install the binary without starting the daemon first:

```bash
bash deploy/install.sh initiator        # on initiator Mac
bash deploy/install.sh responder        # on responder Mac
```

Once `~/.config/lan-clipboard/config.json` is ready on both Macs, load the `Aqua` LaunchAgents:

```bash
bash deploy/install.sh initiator --load
bash deploy/install.sh responder --load
```

## CLI Usage

```bash
lan-clipboard status
lan-clipboard pause [seconds]
lan-clipboard resume [token]
lan-clipboard clear-dirty
lan-clipboard allow-remote on [minutes]   # default 120, hard cap 480; resets on restart
lan-clipboard allow-remote off
lan-clipboard clip-snapshot
lan-clipboard clip-write --expected-change-count <n>
```

## External Automation Pause Integration

If a local script temporarily uses the clipboard (e.g., browser automation copying table data), see [`examples/task_pause_integration.py`](examples/task_pause_integration.py). It demonstrates:
- Holding an exclusive `flock` on `~/Library/Application Support/lan-clipboard/task-pause.lock`
- Requesting a synchronous pause barrier with `TASK_PAUSE_BARRIER` on `initiator-ctrl.sock`
- Setting a persistent `task-dirty.flag` before mutating the clipboard (so a `SIGKILL` crash keeps sync paused until `lan-clipboard clear-dirty`)
- Using `clip-snapshot` and `clip-write --expected-change-count <n>` for compare-and-swap backup/restore

## Security Summary

See [`SECURITY.md`](SECURITY.md) for the full threat model and vulnerability reporting instructions. Highlights:
- **Hardened SSH**: `-F /dev/null`, pinned `peer_tailscale_ip`, disabled forwarding/proxies/ControlMaster, isolated process groups via `posix_spawn` + `POSIX_SPAWN_SETPGROUP`.
- **Fail-closed LAN gate**: any failed probe freezes outbound sync immediately (fail-fast) and tears down the SSH tunnel after 4 consecutive non-LAN samples.
- **Zero-privacy logs**: `~/Library/Logs/lan-clipboard.log` (`0600`) records only fixed enum event codes and integer metrics—never clipboard contents, filenames, URLs, hashes, or raw errors.
- **Safe file staging**: non-blocking `O_NOFOLLOW` + `fstat` (`S_ISREG`) on send; LRU cache quota + free disk guard, `O_EXCL` atomic `renameatx_np(..., RENAME_EXCL)`, and Gatekeeper `com.apple.quarantine` xattr on receive.

## Safe Uninstall / Rollback

```bash
bash deploy/rollback.sh
```

`rollback.sh` never uses `pkill -f`. It acquires `task-pause.lock` (refusing to delete runtime files while an external task is active), unloads `dev.mac-lan-clipboard`, terminates only the exact PID recorded in `daemon.lock`, and preserves `~/Downloads/lan-clipboard` by default.

## Known Limitations

- **Folders are skipped by design** (transfer directories over SMB/AirDrop instead).
- **Sensitive content mitigation has a 250ms window**: tools that write plaintext first and add a concealed UTI more than 250ms later, or unmarked secrets copied via plain `pbcopy`, may still sync. Run `lan-clipboard pause` beforehand.
- **`NSPasteboard` has no cross-process atomic transaction**: third-party tools can interleave writes between checks; the daemon verifies post-write `changeCount` deltas to limit propagation.
- **Third-party remote desktop tools are not auto-detected**: native macOS Screen Sharing is detected in-process via `sysctl`; for other remote desktop tools, pause manually with `lan-clipboard pause`.
- **No GUI / menu-bar icon / Windows or Linux client**: macOS-only CLI + LaunchAgent by design.
- **Not verified in CI**: live Tailscale probing, SSH tunneling between two physical Macs, and interactive `Aqua` `NSPasteboard` TCC behavior require two real macOS hosts. CI validates release compilation, unit tests, shell syntax, Python example syntax, and invalid-config rejection.

## License

[MIT](LICENSE)
