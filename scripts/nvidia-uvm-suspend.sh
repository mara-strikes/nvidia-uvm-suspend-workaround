#!/bin/bash
# nvidia-uvm-suspend.sh unload|reload
# Workaround for NVIDIA bug 5352485 (UVM suspend list corruption):
# remove the nvidia_uvm module from the kernel before suspend begins,
# so neither the kernel PM path nor the vendor suspend helper has a
# UVM suspend entry to corrupt, and load it again after resume,
# before the GPU services restart.
#
# Driven by nvidia-uvm-suspend.service (see the unit file alongside).
#
# The unload path is a HARD GATE, not a best-effort pass. A "never
# fails the caller" contract means a failed unload falls through and
# the suspend proceeds with nvidia_uvm still loaded, which is the
# exact fatal precondition for bug 5352485 (the vendor helper's
# power-state write reaches nv_uvm_suspend and the kernel BUGs in
# the suspend path). The unload path therefore:
#   1. audits anything still holding the UVM devices after the
#      GPU-service stop pass,
#   2. ENFORCES the drain: for each remaining holder it stops the
#      owning unit (system manager, or the owning user's manager;
#      the stop is bounded by that unit's own TimeoutStopSec), or
#      SIGTERMs the holder directly when no unit owns it, then waits
#      a bounded drain interval. It never sends SIGKILL itself;
#      signal escalation inside a unit stop is systemd's normal
#      unit-stop semantics.
#   3. exits NONZERO if holders remain or the module unload fails.
#      A drop-in on systemd-suspend.service (Requires= this unit,
#      ordering already given by this unit's Before=) turns that
#      failure into a clean abort of the suspend, before the vendor
#      helper or the kernel PM path can run with the module loaded.
# The reload path keeps the forgiving contract: it never fails the
# caller, runs unconditionally, and does not depend on the unload
# having succeeded.
set -u
STATE=/run/nvidia-uvm-suspend.state
MODPROBE=/usr/sbin/modprobe
LSMOD_GREP="nvidia_uvm"
CONF=/etc/nvidia-uvm-suspend-workaround.conf
DRAIN_WAIT=20
if [ -r "$CONF" ]; then
  # Only UVM_DRAIN_WAIT is read from the config here; the rest of the
  # file belongs to the GPU-service hook.
  v="$(sed -nE 's/^[[:space:]]*UVM_DRAIN_WAIT[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "$CONF" | head -1)"
  [ -n "$v" ] && DRAIN_WAIT="$v"
fi

log()  { logger -t nvidia-uvm-suspend "$*"; echo "nvidia-uvm-suspend: $*"; }
loge() { logger -p user.err -t nvidia-uvm-suspend "$*"; echo "nvidia-uvm-suspend: ERROR: $*"; }

uvm_loaded() { grep -q "^${LSMOD_GREP} " /proc/modules; }

# Pids holding either UVM device, one per line.
holder_pids() {
  fuser /dev/nvidia-uvm /dev/nvidia-uvm-tools 2>/dev/null \
    | grep -oE '[0-9]+' | sort -u
}

# Echo "<scope> <unit> <uid>" for a pid: scope "system" or "user"
# when the pid's cgroup is a .service unit, "" when no unit owns it
# (session scopes and other loose processes). user@<uid>.service is
# the user manager itself, never a stop target: processes whose
# innermost named component is the manager are reported loose.
pid_owner() {
  local cg last unit uid
  cg="$(head -1 /proc/"$1"/cgroup 2>/dev/null)"
  [ -n "$cg" ] || return 0
  last="${cg##*/}"
  case "$last" in
    *.service) unit="$last" ;;
    *) return 0 ;;
  esac
  case "$unit" in
    user@*.service) return 0 ;;
  esac
  case "$cg" in
    */user.slice/user-*.slice/*)
      uid="$(printf '%s' "$cg" | sed -nE 's|.*/user-([0-9]+)\.slice/.*|\1|p')"
      echo "user $unit $uid"
      ;;
    *)
      echo "system $unit -"
      ;;
  esac
}

# Stop or signal every current holder exactly once per owning unit,
# then wait a bounded interval for the devices to drain.
enforce_holders() {
  local pid owner scope unit uid uname_ seen_units=" "
  for pid in $(holder_pids); do
    [ "$pid" = "$$" ] && continue
    owner="$(pid_owner "$pid")"
    if [ -n "$owner" ]; then
      scope="${owner%% *}"
      unit="$(printf '%s' "$owner" | cut -d' ' -f2)"
      uid="$(printf '%s' "$owner" | cut -d' ' -f3)"
      case " $seen_units " in
        *" $scope:$unit "*) continue ;;
      esac
      seen_units="$seen_units$scope:$unit "
      if [ "$scope" = "system" ]; then
        log "enforce: stopping system unit $unit (UVM holder pid $pid)"
        systemctl stop "$unit" \
          || loge "enforce: stop of system unit $unit returned nonzero"
      else
        uname_="$(getent passwd "$uid" | cut -d: -f1)"
        log "enforce: stopping user unit $unit (uid $uid, UVM holder pid $pid)"
        runuser -u "$uname_" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
          systemctl --user stop "$unit" \
          || loge "enforce: stop of user unit $unit returned nonzero"
      fi
    else
      log "enforce: SIGTERM to loose UVM holder pid $pid ($(cat /proc/"$pid"/comm 2>/dev/null))"
      kill -TERM "$pid" 2>/dev/null || true
    fi
  done
  local waited=0
  while [ -n "$(holder_pids)" ] && [ "$waited" -lt "$DRAIN_WAIT" ]; do
    sleep 2
    waited=$((waited + 2))
  done
}

case "${1:-}" in
  unload)
    if ! uvm_loaded; then
      log "unload: nvidia_uvm not loaded; nothing to do"
      echo "not-loaded $(date -Is)" > "$STATE"
      exit 0
    fi
    # Audit: name anything still holding the UVM devices. Holders here
    # mean the GPU-service stop pass did not fully drain UVM contexts.
    # Under the hard-gate contract this is no longer just evidence:
    # the drain is enforced below, and any remainder aborts the
    # suspend.
    holders="$(holder_pids | tr '\n' ' ')"
    if [ -n "${holders// }" ]; then
      loge "unload: UVM device holders still present after stop pass (pids): $holders"
      enforce_holders
      holders="$(holder_pids | tr '\n' ' ')"
    fi
    if [ -n "${holders// }" ]; then
      loge "unload: UVM holders remain after enforcement (pids): $holders -- suspend ABORTED by hard gate"
      echo "unload-blocked-holders $(date -Is)" > "$STATE"
      exit 1
    fi
    if "$MODPROBE" -r nvidia_uvm 2>/tmp/nvidia-uvm-suspend.err; then
      if uvm_loaded; then
        loge "unload: modprobe -r returned success but nvidia_uvm is still loaded -- suspend ABORTED by hard gate"
        echo "unload-failed-still-loaded $(date -Is)" > "$STATE"
        exit 1
      else
        log "unload: nvidia_uvm removed before suspend"
        echo "unloaded $(date -Is)" > "$STATE"
        exit 0
      fi
    else
      loge "unload: modprobe -r nvidia_uvm FAILED: $(cat /tmp/nvidia-uvm-suspend.err 2>/dev/null) -- suspend ABORTED by hard gate"
      echo "unload-failed $(date -Is)" > "$STATE"
      exit 1
    fi
    ;;
  reload)
    if uvm_loaded; then
      log "reload: nvidia_uvm already loaded; nothing to do"
      exit 0
    fi
    if "$MODPROBE" nvidia_uvm 2>/tmp/nvidia-uvm-suspend.err; then
      if uvm_loaded; then
        log "reload: nvidia_uvm loaded after resume (prior state: $(cat "$STATE" 2>/dev/null || echo unknown))"
      else
        loge "reload: modprobe returned success but nvidia_uvm is not loaded"
      fi
    else
      loge "reload: modprobe nvidia_uvm FAILED: $(cat /tmp/nvidia-uvm-suspend.err 2>/dev/null)"
    fi
    ;;
  *)
    echo "usage: $0 unload|reload" >&2
    exit 2
    ;;
esac
exit 0
