#!/bin/bash
# uninstall.sh -- remove the NVIDIA UVM suspend workaround.
#
#   sudo ./uninstall.sh            real removal (needs root)
#   ./uninstall.sh --dry-run       print every action, touch nothing
#   ./uninstall.sh --root DIR      unstage from DIR
#
# Removes exactly what install.sh put down: the four units, the two
# scripts, and the systemd-suspend.service.d drop-in. Your config
# (/etc/nvidia-uvm-suspend-workaround.conf) is left in place; delete
# it by hand if you want it gone. Dated backups made by install.sh
# stay where they are under /var/backups/.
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

if [ -z "$ROOT" ] && [ "$DRY" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
  echo "uninstall.sh: a real removal needs root (or use --dry-run / --root DIR)" >&2
  exit 1
fi

say() { echo "uninstall: $*"; }
run() {
  if [ "$DRY" -eq 1 ]; then
    echo "  would run: $*"
  else
    "$@"
  fi
}
ctl() {
  if [ -n "$ROOT" ]; then
    echo "  (staged; would run on the target: systemctl $*)"
  else
    run systemctl "$@"
  fi
}
remove_file() {
  if [ -e "$1" ]; then
    say "remove:    $1"
    run rm -f "$1"
  else
    say "absent:    $1"
  fi
}

ctl disable nvidia-uvm-suspend.service nvidia-uvm-resume.service \
  gpu-seats-sleep.service gpu-seats-resume.service

remove_file "$ROOT/etc/systemd/system/systemd-suspend.service.d/10-uvm-gate.conf"
remove_file "$ROOT/etc/systemd/system/nvidia-uvm-suspend.service"
remove_file "$ROOT/etc/systemd/system/nvidia-uvm-resume.service"
remove_file "$ROOT/etc/systemd/system/gpu-seats-sleep.service"
remove_file "$ROOT/etc/systemd/system/gpu-seats-resume.service"
remove_file "$ROOT/usr/local/sbin/nvidia-uvm-suspend.sh"
remove_file "$ROOT/usr/local/sbin/gpu-seats-sleep.sh"

if [ "$DRY" -eq 0 ]; then
  rmdir "$ROOT/etc/systemd/system/systemd-suspend.service.d" 2>/dev/null || true
fi

ctl daemon-reload

say "done. The machine is back to its pre-install suspend behavior."
say "Your config was left at $ROOT/etc/nvidia-uvm-suspend-workaround.conf (delete by hand if unwanted)."
