#!/usr/bin/env python3
"""Update restart test: scripts/restart-app.sh waits while Larynx is busy, a meeting recording included, and
restarts once it is idle. Runs only its --check mode, on a made-up log and data folder: nothing is restarted.

    python3 tests/restart.py
"""
import os, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
failures = []


def check(ok, what):
    print(f"{'ok ' if ok else 'FAIL'} {what}")
    if not ok: failures.append(what)


def state(last_line, log_age, spool_age=None):
    """What restart-app.sh --check says for a log ending in `last_line`, last written `log_age` seconds ago, and a
    meeting spool file last written `spool_age` seconds ago (None: no meeting)."""
    with tempfile.TemporaryDirectory() as d:
        log = Path(d) / "Larynx.log"
        log.write_text("ready: model loaded\n" + last_line + "\n")
        os.utime(log, (time.time() - log_age,) * 2)
        if spool_age is not None:
            spool = Path(d) / "data/meetings/spool"
            spool.mkdir(parents=True)
            f = spool / "2026-12-14-1000-you.f32"
            f.write_bytes(b"\0" * 64)
            os.utime(f, (time.time() - spool_age,) * 2)
        env = dict(os.environ, LARYNX_LOG=str(log), LARYNX_DATA_DIR=str(Path(d) / "data"))
        r = subprocess.run(["zsh", str(ROOT / "scripts/restart-app.sh"), "--check"], env=env, capture_output=True, text=True, timeout=30)
        return r.stdout.strip()


check(state("dictation saved", 120) == "idle", "a quiet Larynx is restarted")
check(state("dictation saved", 5) == "busy", "it waits while the log is still moving")
check(state("recording...", 120) == "busy", "it waits during a dictation")
check(state("hands-free", 120) == "busy", "it waits during hands-free")
check(state("meeting: recording", 120, spool_age=2) == "busy", "it waits while a meeting is being recorded, even with the log quiet")
check(state("dictation saved", 120, spool_age=600) == "idle", "an old spool file from a finished meeting doesn't hold it up")

print("PASS" if not failures else f"{len(failures)} FAILED")
sys.exit(1 if failures else 0)
