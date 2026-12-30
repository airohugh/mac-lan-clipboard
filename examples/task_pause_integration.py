#!/usr/bin/env python3
"""Example: coordinate an external automation task with mac-lan-clipboard.

Demonstrates the full safe transaction pattern using stdlib only:
  1. Acquire exclusive non-blocking flock on `task-pause.lock`.
  2. Request a synchronous pause barrier via `TASK_PAUSE_BARRIER` on `initiator-ctrl.sock`.
     - If the daemon is running, require an explicit `PAUSED` reply.
     - If the daemon is not running (`ENOENT` / `ECONNREFUSED`), proceed while still holding
       `task-pause.lock` so a daemon starting mid-task stays paused immediately.
  3. Snapshot the clipboard with `lan-clipboard clip-snapshot` and abort if it contains
     sensitive items or non-plain-text data (images, files).
  4. Write `task-dirty.flag`, perform the temporary clipboard write using CAS
     (`clip-write --expected-change-count <c>`), read the automation result, and restore
     the original plain text only if `changeCount` still matches what we expect.
  5. Remove `task-dirty.flag` only after a clean restore, release `task-pause.lock`, and
     send a best-effort `TASK_DONE` hint to speed up resumption.

If this process crashes or is killed (`SIGKILL`) while `task-dirty.flag` is present, the
daemon stays paused even after the kernel releases `flock`, until an operator verifies
the clipboard and runs `lan-clipboard clear-dirty`.
"""
from __future__ import annotations

import errno
import fcntl
import json
import os
import socket
import subprocess
import sys
from pathlib import Path

def resolve_support_dir() -> Path:
    cfg_path = Path(os.environ.get("LAN_CLIPBOARD_CONFIG", str(Path.home() / ".config" / "lan-clipboard" / "config.json")))
    default_dir = Path.home() / "Library" / "Application Support" / "lan-clipboard"
    if not cfg_path.exists():
        return default_dir
    try:
        cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    except Exception as exc:
        raise RuntimeError(f"Failed to read config at {cfg_path}: {exc}") from exc
    if not isinstance(cfg, dict) or cfg.get("role") != "initiator":
        raise RuntimeError(f"Config at {cfg_path} must be a JSON object with role='initiator'")
    subdir = cfg.get("support_subdir", "Library/Application Support/lan-clipboard")
    if not isinstance(subdir, str) or not subdir or subdir.startswith("/") or ".." in Path(subdir).parts:
        raise RuntimeError(f"Invalid support_subdir in {cfg_path}: {subdir!r}")
    home = Path.home().resolve()
    resolved = (home / subdir).resolve()
    if resolved == home or home not in resolved.parents:
        raise RuntimeError(f"support_subdir escapes home directory: {subdir!r}")
    return resolved


SUPPORT_DIR = resolve_support_dir()
TASK_LOCK_PATH = SUPPORT_DIR / "task-pause.lock"
DIRTY_FLAG_PATH = SUPPORT_DIR / "task-dirty.flag"
CTRL_SOCK_PATH = SUPPORT_DIR / "initiator-ctrl.sock"
CLI_BIN = os.environ.get("LAN_CLIPBOARD_BIN", str(Path.home() / "bin" / "lan-clipboard"))
SENTINEL = "__MAC_LAN_CLIPBOARD_EXAMPLE_SENTINEL__"


def open_nofollow(path: Path, flags: int, mode: int = 0o600) -> int:
    return os.open(str(path), flags | os.O_NOFOLLOW | os.O_CLOEXEC, mode)


def request_pause_barrier(timeout_sec: float = 5.0) -> socket.socket | None:
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout_sec)
    try:
        sock.connect(str(CTRL_SOCK_PATH))
    except OSError as exc:
        sock.close()
        if exc.errno in (errno.ENOENT, errno.ECONNREFUSED):
            # Daemon is not running; task-pause.lock still protects against cold-start races.
            return None
        raise RuntimeError(f"Failed to connect to control socket: {exc}") from exc

    sock.sendall(b"TASK_PAUSE_BARRIER\n")
    reply = sock.recv(4096).decode("utf-8", errors="replace").strip()
    try:
        payload = json.loads(reply)
    except json.JSONDecodeError as exc:
        sock.close()
        raise RuntimeError(f"Non-JSON pause barrier reply: {reply!r}") from exc
    if not (isinstance(payload, dict) and payload.get("ok") is True and payload.get("status") == "PAUSED"):
        sock.close()
        raise RuntimeError(f"Unexpected pause barrier reply: {reply!r}")
    return sock


def notify_task_done() -> None:
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(1.0)
            sock.connect(str(CTRL_SOCK_PATH))
            sock.sendall(b"TASK_DONE\n")
    except OSError:
        # Best-effort wake-up; the daemon also polls task-pause.lock every 500ms.
        pass


def clip_snapshot() -> dict:
    proc = subprocess.run(
        [CLI_BIN, "clip-snapshot"],
        capture_output=True,
        text=True,
        timeout=10,
        check=True,
    )
    return json.loads(proc.stdout)


def clip_write(text: str, expected_change_count: int) -> dict:
    proc = subprocess.run(
        [CLI_BIN, "clip-write", "--expected-change-count", str(expected_change_count)],
        input=text,
        capture_output=True,
        text=True,
        timeout=10,
        check=False,
    )
    if proc.returncode not in (0, 3):
        raise RuntimeError(f"clip-write failed (exit {proc.returncode}): {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def run_protected_task() -> int:
    SUPPORT_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(SUPPORT_DIR, 0o700)

    lock_fd = open_nofollow(TASK_LOCK_PATH, os.O_CREAT | os.O_RDWR)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(lock_fd)
        print("Another protected task already holds task-pause.lock; aborting.", file=sys.stderr)
        return 1

    ctrl_sock: socket.socket | None = None
    dirty_written = False
    restore_clean = True
    backup_text = ""
    last_expected: int | None = None

    try:
        ctrl_sock = request_pause_barrier()
        before = clip_snapshot()
        if before.get("has_sensitive") or not before.get("is_plain_text_only"):
            print("Clipboard contains sensitive or non-plain-text data; aborting safely.", file=sys.stderr)
            return 1

        c_before = int(before["change_count"])
        backup_text = str(before["text"])

        # Persist dirty flag BEFORE touching the pasteboard.
        flag_fd = open_nofollow(DIRTY_FLAG_PATH, os.O_CREAT | os.O_WRONLY | os.O_TRUNC)
        os.close(flag_fd)
        dirty_written = True

        w = clip_write(SENTINEL, expected_change_count=c_before)
        if not w.get("ok"):
            print("Clipboard changed before sentinel write; aborting.", file=sys.stderr)
            return 1
        c_sentinel = int(w["new_change_count"])
        last_expected = c_sentinel

        # --- Replace this block with your real automation (e.g., browser copy) ---
        after = clip_snapshot()
        c_after = int(after["change_count"])
        if c_after == c_sentinel and after.get("text") == SENTINEL:
            print("Simulated task completed without modifying clipboard beyond sentinel.")
        else:
            # Verify ownership before accepting or overwriting clipboard contents.
            print("Clipboard changed during task; skipping restore to avoid clobbering user data.")
            last_expected = None
        # -------------------------------------------------------------------------
        return 0
    except Exception as exc:
        restore_clean = False
        print(f"Protected task failed: {exc}", file=sys.stderr)
        return 1
    finally:
        if dirty_written and last_expected is not None:
            try:
                r = clip_write(backup_text, expected_change_count=last_expected)
                if r.get("conflict"):
                    print("User copied new content during restore; leaving clipboard untouched.", file=sys.stderr)
                elif not r.get("ok"):
                    restore_clean = False
            except Exception as exc:
                restore_clean = False
                print(f"Failed to restore clipboard; keeping task-dirty.flag set: {exc}", file=sys.stderr)

        if dirty_written and restore_clean:
            DIRTY_FLAG_PATH.unlink(missing_ok=True)
        elif dirty_written:
            print(
                "WARNING: task-dirty.flag kept in place. Inspect clipboard, then run 'lan-clipboard clear-dirty'.",
                file=sys.stderr,
            )

        if ctrl_sock is not None:
            ctrl_sock.close()
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
        os.close(lock_fd)
        if restore_clean:
            notify_task_done()


if __name__ == "__main__":
    raise SystemExit(run_protected_task())
