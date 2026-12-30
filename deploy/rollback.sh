#!/usr/bin/env bash
# Safe, idempotent uninstall/rollback script for mac-lan-clipboard.
# Never uses `pkill -f`. Refuses to remove runtime files while an external task holds task-pause.lock
# or if the daemon process cannot be confirmed terminated.
set -euo pipefail

UID_NUM="$(id -u)"
CONFIG_DIR="$HOME/.config/lan-clipboard"
CONFIG_FILE="${LAN_CLIPBOARD_CONFIG:-$CONFIG_DIR/config.json}"
PLIST_PATH="$HOME/Library/LaunchAgents/dev.mac-lan-clipboard.plist"
BIN_PATH="$HOME/bin/lan-clipboard"
LOG_MAIN="$HOME/Library/Logs/lan-clipboard.log"
LOG_OLD="$HOME/Library/Logs/lan-clipboard.log.old"
LOG_LAUNCHD="$HOME/Library/Logs/lan-clipboard.launchd.log"

/usr/bin/python3 - "$UID_NUM" "$HOME" "$CONFIG_FILE" "$CONFIG_DIR" "$PLIST_PATH" "$BIN_PATH" "$LOG_MAIN" "$LOG_OLD" "$LOG_LAUNCHD" << 'PYEOF'
import fcntl, json, os, shutil, signal, subprocess, sys, time
from pathlib import Path

uid_num, home_str, config_file, config_dir, plist_path, bin_path, log_main, log_old, log_launchd = sys.argv[1:]
home_p = Path(home_str).resolve()
support_p = home_p / "Library" / "Application Support" / "lan-clipboard"

cfg_p = Path(config_file)
if cfg_p.is_file():
    try:
        cfg = json.loads(cfg_p.read_text(encoding="utf-8"))
        subdir = cfg.get("support_subdir") if isinstance(cfg, dict) else None
        if isinstance(subdir, str) and subdir and not subdir.startswith("/") and ".." not in Path(subdir).parts:
            resolved = (home_p / subdir).resolve()
            if resolved != home_p and home_p in resolved.parents:
                support_p = resolved
    except Exception as exc:
        print(f"Aborting rollback: failed to parse {cfg_p}: {exc}", file=sys.stderr)
        sys.exit(1)

lock_file = support_p / "daemon.lock"
task_lock_p = support_p / "task-pause.lock"

lock_fd = None
if support_p.is_dir():
    lock_fd = os.open(str(task_lock_p), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(lock_fd)
        print("Aborting rollback: task-pause.lock is held by an active external task.", file=sys.stderr)
        sys.exit(1)

try:
    subprocess.run(["launchctl", "bootout", f"gui/{uid_num}/dev.mac-lan-clipboard"],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    if lock_file.is_file() and not lock_file.is_symlink():
        lines = lock_file.read_text(encoding="utf-8", errors="ignore").splitlines()
        raw_pid = "".join(ch for ch in lines[0] if ch.isdigit()) if lines else ""
        if raw_pid:
            pid = int(raw_pid)
            comm = subprocess.run(["ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True).stdout.strip()
            if os.path.basename(comm) == "lan-clipboard":
                try:
                    os.kill(pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                for _ in range(20):
                    try:
                        os.kill(pid, 0)
                        time.sleep(0.1)
                    except ProcessLookupError:
                        break
                else:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    for _ in range(20):
                        try:
                            os.kill(pid, 0)
                            time.sleep(0.1)
                        except ProcessLookupError:
                            break
                    else:
                        print(f"Aborting rollback: lan-clipboard PID {pid} did not exit after SIGKILL.", file=sys.stderr)
                        sys.exit(1)

    # Confirm daemon lock is free before deleting any runtime files
    if lock_file.is_file() and not lock_file.is_symlink():
        dl_fd = os.open(str(lock_file), os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            fcntl.flock(dl_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            os.close(dl_fd)
            print("Aborting rollback: daemon.lock is still held by a running process.", file=sys.stderr)
            sys.exit(1)
        os.close(dl_fd)

    for p in (plist_path, bin_path, log_main, log_old, log_launchd):
        Path(p).unlink(missing_ok=True)

    # Remove only files explicitly managed by mac-lan-clipboard; never rmtree a user-configured directory.
    managed_names = (
        "daemon.lock",
        "task-pause.lock",
        "task-dirty.flag",
        "initiator-ctrl.sock",
        "responder-ctrl.sock",
        "responder.sock",
    )
    if support_p.is_dir():
        for name in managed_names:
            target = support_p / name
            if target.is_file() or target.is_symlink() or target.is_socket():
                target.unlink(missing_ok=True)
        try:
            support_p.rmdir()
        except OSError:
            pass

    cfg_dir_p = Path(config_dir)
    if cfg_dir_p.is_dir():
        (cfg_dir_p / "config.json").unlink(missing_ok=True)
        try:
            cfg_dir_p.rmdir()
        except OSError:
            pass
finally:
    if lock_fd is not None:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)

out = subprocess.run(["launchctl", "list"], capture_output=True, text=True).stdout
if "dev.mac-lan-clipboard" in out:
    print("Warning: dev.mac-lan-clipboard still visible in launchctl list", file=sys.stderr)
    sys.exit(1)
print("==> Rollback complete (~/Downloads/lan-clipboard preserved).")
PYEOF
