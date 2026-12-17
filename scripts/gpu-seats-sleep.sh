#!/bin/bash
# gpu-seats-sleep.sh stop|start
# Stop GPU services before suspend (so no live UVM contexts exist when
# nv_uvm_suspend runs) and restart exactly the ones that were running
# after resume. Driven by gpu-seats-sleep.service (Before=sleep.target,
# RemainAfterExit=yes). Part of the bug 5352485 suspend workaround.
# Never fails the caller: every failure is logged to the journal
# instead. (If a stop fails, the UVM unload gate downstream sees the
# remaining holder and aborts the suspend; that is the fail-closed
# half of the design.)
#
# The stop list lives in /etc/nvidia-uvm-suspend-workaround.conf:
# GPU_SEAT_USER (the user whose manager owns the user units, may be
# empty), GPU_SEAT_USER_UNITS, GPU_SEAT_SYSTEM_UNITS. Only units that
# are active get stopped, and only those get restarted.
set -u
STATE=/run/gpu-seats-sleep.stopped
CONF=/etc/nvidia-uvm-suspend-workaround.conf
GPU_SEAT_USER=""
GPU_SEAT_USER_UNITS=""
GPU_SEAT_SYSTEM_UNITS=""
if [ -r "$CONF" ]; then
  # shellcheck disable=SC1091
  . "$CONF"
fi
SEAT_USER="${GPU_SEAT_USER:-}"
USER_UNITS="${GPU_SEAT_USER_UNITS:-}"
SYS_UNITS="${GPU_SEAT_SYSTEM_UNITS:-}"
SEAT_XDG=""
if [ -n "$SEAT_USER" ]; then
  SEAT_XDG="/run/user/$(id -u "$SEAT_USER" 2>/dev/null || echo 0)"
fi

log() { logger -t gpu-seats-sleep "$*"; echo "gpu-seats-sleep: $*"; }
userctl() { runuser -u "$SEAT_USER" -- env XDG_RUNTIME_DIR="$SEAT_XDG" systemctl --user "$@"; }

case "${1:-}" in
  stop)
    : > "$STATE.tmp"
    for s in $SYS_UNITS; do
      if systemctl is-active --quiet "$s"; then
        echo "sys $s" >> "$STATE.tmp"
        systemctl stop "$s" && log "stopped $s" || log "FAILED to stop $s"
      fi
    done
    if [ -n "$USER_UNITS" ] && [ -z "$SEAT_USER" ]; then
      log "GPU_SEAT_USER_UNITS is set but GPU_SEAT_USER is empty; user units skipped"
    fi
    for s in $USER_UNITS; do
      [ -n "$SEAT_USER" ] || continue
      if userctl is-active --quiet "$s"; then
        echo "user $s" >> "$STATE.tmp"
        userctl stop "$s" && log "stopped $s" || log "FAILED to stop $s"
      fi
    done
    mv "$STATE.tmp" "$STATE"
    sleep 2
    log "stop pass complete; recorded: $(tr '\n' ' ' < "$STATE")"
    ;;
  start)
    if [ ! -f "$STATE" ]; then
      log "start called with no state file; nothing to restart"
      exit 0
    fi
    tac "$STATE" | while read -r kind s; do
      [ -n "${s:-}" ] || continue
      if [ "$kind" = "sys" ]; then
        systemctl start "$s" && log "started $s" || log "FAILED to start $s"
      else
        userctl start "$s" && log "started $s" || log "FAILED to start $s"
      fi
    done
    rm -f "$STATE"
    log "start pass complete"
    ;;
  *)
    echo "usage: $0 stop|start" >&2
    exit 0
    ;;
esac
exit 0
