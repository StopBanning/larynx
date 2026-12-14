#!/bin/zsh
# Restarts Larynx.app only when it's idle: not recording a dictation or a meeting, and no dictation in the last 30 s,
# so an update never cuts someone off mid-sentence. Then waits until the new instance is ready.
# `restart-app.sh --check` prints "busy" or "idle" once and restarts nothing (tests/restart.py).
LOG="${LARYNX_LOG:-$HOME/Library/Logs/Larynx.log}"
busy() {
  local last age
  last=$(tail -1 "$LOG" 2>/dev/null)
  age=$(( $(date +%s) - $(stat -f %m "$LOG" 2>/dev/null || echo 0) ))
  # "recording..." starts a dictation; "hands-free" means it continues with no key held.
  [[ "$last" == *"recording..."* || "$last" == *"hands-free"* || $age -lt 30 ]] && return 0
  # A meeting being recorded writes its spool files every moment but may log nothing for minutes (when-idle.sh checks
  # the same thing): one touched in the last 30 s means a meeting is on.
  [[ -n "$(find "${LARYNX_DATA_DIR:-$HOME/Library/Application Support/Larynx}/meetings/spool" -name '*.f32' -mtime -30s 2>/dev/null | head -1)" ]]
}
if [[ "${1:-}" == "--check" ]]; then busy && echo busy || echo idle; exit 0; fi
while busy; do sleep 3; done
pkill -f "Larynx.app/Contents/MacOS/larynx"; sleep 1  # the app only, not a running `larynx mcp` or `serve`
open ~/Applications/Larynx.app
start=$(wc -l < "$LOG")
for i in {1..90}; do
  tail -n +$((start + 1)) "$LOG" | grep -q "ready:" && { echo "Larynx ready"; exit 0; }
  sleep 2
done
echo "Larynx did not report ready within 3 minutes; see $LOG"; exit 1
