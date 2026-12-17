#!/bin/bash
# install.sh -- install the NVIDIA UVM suspend workaround (bug 5352485).
#
#   sudo ./install.sh              real install (needs root)
#   ./install.sh --dry-run         print every action, touch nothing
#   ./install.sh --root DIR        stage into DIR instead of /
#                                  (systemctl steps are printed, not run)
#
# Anything already present at a target path is copied first into a
# dated backup directory (/var/backups/nvidia-uvm-suspend-workaround-
# <timestamp>, or DIR/var/backups/... under --root). An existing
# /etc/nvidia-uvm-suspend-workaround.conf is NEVER overwritten: your
# stop list survives upgrades. Idempotent: running it twice lands the
# same state twice.
set -eu

DRY=0
ROOT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1 ;;
    --root) ROOT="${2:?--root needs a directory}"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

SRC="$(cd "$(dirname "$0")" && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$ROOT/var/backups/nvidia-uvm-suspend-workaround-$STAMP"

if [ -z "$ROOT" ] && [ "$DRY" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
  echo "install.sh: a real install needs root (or use --dry-run / --root DIR)" >&2
  exit 1
fi

say() { echo "install: $*"; }
run() {
  if [ "$DRY" -eq 1 ]; then
    echo "  would run: $*"
  else
    "$@"
  fi
}
# systemctl wrapper: under --root the unit files are staged but there
# is no live systemd to talk to, so print instead of running.
ctl() {
  if [ -n "$ROOT" ]; then
    echo "  (staged; would run on the target: systemctl $*)"
  else
    run systemctl "$@"
  fi
}

install_file() { # <mode> <src> <dest>
  local mode="$1" src="$2" dest="$3"
  if [ -e "$dest" ]; then
    if cmp -s "$src" "$dest"; then
      say "unchanged: $dest"
      return 0
    fi
    say "backup:    $dest -> $BACKUP_DIR$dest"
    if [ "$DRY" -eq 0 ]; then
      mkdir -p "$BACKUP_DIR$(dirname "$dest")"
      cp -a "$dest" "$BACKUP_DIR$dest"
    fi
  fi
  say "install:   $dest (mode $mode)"
  if [ "$DRY" -eq 0 ]; then
    mkdir -p "$(dirname "$dest")"
    install -m "$mode" "$src" "$dest"
  fi
}

# Scripts
install_file 0755 "$SRC/scripts/nvidia-uvm-suspend.sh" "$ROOT/usr/local/sbin/nvidia-uvm-suspend.sh"
install_file 0755 "$SRC/scripts/gpu-seats-sleep.sh"    "$ROOT/usr/local/sbin/gpu-seats-sleep.sh"

# Units
install_file 0644 "$SRC/systemd/nvidia-uvm-suspend.service" "$ROOT/etc/systemd/system/nvidia-uvm-suspend.service"
install_file 0644 "$SRC/systemd/nvidia-uvm-resume.service"  "$ROOT/etc/systemd/system/nvidia-uvm-resume.service"
install_file 0644 "$SRC/systemd/gpu-seats-sleep.service"    "$ROOT/etc/systemd/system/gpu-seats-sleep.service"
install_file 0644 "$SRC/systemd/gpu-seats-resume.service"   "$ROOT/etc/systemd/system/gpu-seats-resume.service"

# The hard-gate drop-in on systemd-suspend.service
install_file 0644 "$SRC/systemd/systemd-suspend.service.d/10-uvm-gate.conf" \
  "$ROOT/etc/systemd/system/systemd-suspend.service.d/10-uvm-gate.conf"

# Config: install only if absent; never clobber an existing stop list.
CONF_DEST="$ROOT/etc/nvidia-uvm-suspend-workaround.conf"
if [ -e "$CONF_DEST" ]; then
  say "kept:      $CONF_DEST (existing config preserved; new default is in $SRC/config/)"
else
  install_file 0644 "$SRC/config/nvidia-uvm-suspend-workaround.conf" "$CONF_DEST"
fi

ctl daemon-reload

# Verify the installed units parse and their ordering resolves.
if [ "$DRY" -eq 1 ]; then
  echo "  would run: systemd-analyze verify <the five installed units>"
elif [ -n "$ROOT" ]; then
  echo "  (staged; would run on the target: systemd-analyze verify nvidia-uvm-suspend.service nvidia-uvm-resume.service gpu-seats-sleep.service gpu-seats-resume.service)"
else
  systemd-analyze verify \
    "$ROOT/etc/systemd/system/nvidia-uvm-suspend.service" \
    "$ROOT/etc/systemd/system/nvidia-uvm-resume.service" \
    "$ROOT/etc/systemd/system/gpu-seats-sleep.service" \
    "$ROOT/etc/systemd/system/gpu-seats-resume.service"
  say "systemd-analyze verify: clean"
fi

ctl enable nvidia-uvm-suspend.service nvidia-uvm-resume.service \
  gpu-seats-sleep.service gpu-seats-resume.service

say "done. Next steps:"
say "  1. Edit $CONF_DEST and set your GPU service stop list."
say "  2. Watch a cycle: journalctl -f -t nvidia-uvm-suspend -t gpu-seats-sleep"
say "  3. Suspend twice in a row without rebooting. The second cycle is"
say "     the one this workaround exists for (see README, 'The re-arm trap')."
