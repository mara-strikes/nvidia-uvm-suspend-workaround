# nvidia-uvm-suspend-workaround

![license](https://img.shields.io/badge/license-MIT-blue)
![systemd](https://img.shields.io/badge/systemd-required-informational)
![driver](https://img.shields.io/badge/proprietary%20driver-550--580%20affected-red)
![kernel](https://img.shields.io/badge/kernel-6.x-informational)
![language](https://img.shields.io/badge/language-shell-green)

```
list_add corruption -- kernel BUG in nv_uvm_suspend, faulting process: nvidia-sleep.sh
NVIDIA bug 5352485. Your machine does not wake up. It does not finish
going to sleep either. It just stops, mid-suspend, fans spinning down
into a kernel that has already corrupted its own lists.
```

<details>
<summary>Full trace, 2026-12-15 reproduction</summary>

Captured from dmesg on the machine that produced it, minutes after the 2026-12-15 19:16 fault, register/stack lines omitted.

```
[24941.688310] list_add corruption. prev is NULL.
[24941.688350] ------------[ cut here ]------------
[24941.688355] kernel BUG at lib/list_debug.c:25!
[24941.688375] Oops: invalid opcode: 0000 [#1] PREEMPT SMP PTI
[24941.688395] CPU: 5 UID: 0 PID: 350196 Comm: nvidia-sleep.sh Tainted: P S         OE      6.12.121+deb13-amd64 #1  Debian 6.12.121-1
[24941.688439] Hardware name: To Be Filled By O.E.M. To Be Filled By O.E.M./Z270 Killer SLI/ac, BIOS P2.30 02/26/2018
[24941.688455] RIP: 0010:__list_add_valid_or_report.cold+0xc/0x5b
[24941.688644] Call Trace:
[24941.688654]  <TASK>
[24941.688666]  _raw_q_schedule+0x3d/0xa0 [nvidia_uvm]
[24941.688819]  nv_kthread_q_flush+0x80/0x140 [nvidia_uvm]
[24941.688960]  ? __pfx__q_flush_function+0x10/0x10 [nvidia_uvm]
[24941.689103]  uvm_suspend.isra.0+0x94/0x190 [nvidia_uvm]
[24941.689255]  uvm_suspend_entry+0x7a/0x90 [nvidia_uvm]
[24941.689406]  nv_uvm_suspend+0x2e/0x50 [nvidia]
[24941.690991]  nv_set_system_power_state+0x3c7/0x480 [nvidia]
[24941.692509]  nv_procfs_write_suspend+0xff/0x180 [nvidia]
[24941.694256]  proc_reg_write+0x57/0xa0
[24941.694273]  vfs_write+0xf5/0x440
[24941.694325]  do_syscall_64+0x87/0x1b0
[24941.694362]  entry_SYSCALL_64_after_hwframe+0x76/0x7e
[24941.694580]  </TASK>
```

</details>

If you got here by searching that trace: this is the workaround. We
run it in production on the box that produced the trace, and it has
survived the test that kills every naive version of this fix: two
suspend cycles in a row, same boot, no hands.

## The bug

When a machine with `nvidia_uvm` loaded enters suspend, both the
kernel power-management path and the vendor's own suspend helper
(`nvidia-suspend.service`, running `/usr/bin/nvidia-sleep.sh`) reach
`nv_uvm_suspend`. In the proprietary driver that function corrupts a
kernel list (`list_add` validation fires, kernel BUG, suspend path
dead). The fault needs exactly one precondition: the UVM module is
loaded when suspend starts. Processes holding `/dev/nvidia-uvm` make
it worse (they are what blocks removing the module), but they are not
required for the crash. We reproduced it three times (2026-12-12,
2026-12-14, 2026-12-15) with the identical trace before we stopped
letting the machine try.

## Why your GPU will never get a fixed driver

This hits Maxwell and Pascal cards (and bites the same way on other
generations the legacy branches carry). R580 is the **last** driver
branch NVIDIA will ship for those architectures. There is no future
release in which this gets fixed for your hardware: the branch is in
maintenance, the bug is in it, and the branch's end is the end. So the
fix has to live on our side of the kernel interface, in userspace,
around the suspend transaction. That is what this repo is.

The core, modeset and DRM modules are fine, by the way. Only UVM is
poison. We take `nvidia_uvm` out before suspend and put it back after
resume; the desktop session never notices.

## The fix, in three parts

```
suspend:  stop pass -> unload + hard gate -> vendor helper -> S3
                     |
                     +-> unload fails: suspend aborts, machine stays awake

wake:     resume units -> module reload -> recorded services restart -> re-arm stop
```

**1. Stop everything that holds the GPU, first.**
`gpu-seats-sleep.service` + `gpu-seats-sleep.sh`: a sleep hook that
stops a configurable list of GPU services (system-manager units and
one user-manager's units) before suspend, records exactly which ones
were actually running, and restarts exactly those, in reverse order,
after resume. Services that were down stay down.

**2. Unload `nvidia_uvm` behind a hard gate.**
`nvidia-uvm-suspend.service` + `nvidia-uvm-suspend.sh` run after the
stop pass and before both `nvidia-suspend.service` and the kernel PM
path. The script audits whatever still holds `/dev/nvidia-uvm*`,
enforces the drain (stop the owning unit, system or user manager;
SIGTERM for a holder no unit owns; bounded wait; **no SIGKILL,
anywhere, ever**), then removes the module. Every failure exits
nonzero. A drop-in (`systemd-suspend.service.d/10-uvm-gate.conf`)
makes `systemd-suspend.service` `Requires=` the unload unit, so a
failed unload aborts the suspend cleanly, machine awake, instead of
proceeding into the fatal helper call with the module loaded. A
suspend that refuses to happen is a good outcome. The alternative is
a hard power cut.

**3. Trigger resume from the start side, and re-arm.**
The suspend-side units carry their resume work in `ExecStop`, and
nothing in a stock resume path ever stops them, so on their own the
reload and the service restart simply never fire (we watched this
happen; see below). Two small units fix it the way the vendor's own
`nvidia-resume.service` does it: `WantedBy=` the sleep services with
`After=` them, so their start jobs exist from the moment sleep begins
but cannot run until the sleep service completes, which is after
resume, because the sleep process blocks in the kernel while the
machine is out. `nvidia-uvm-resume.service` reloads the module;
`gpu-seats-resume.service` runs after it and restarts the recorded
services. And `gpu-seats-resume.service` carries one more line, the
one this whole repo exists because of:

## The re-arm trap

Read this section before you write your own version of this fix,
because the obvious version passes its first test and fails its
second.

The suspend-side units are `Type=oneshot` with `RemainAfterExit=yes`.
They have to be: they must stay "active" across the whole sleep so
their state means something. But nothing ever stops them afterwards.
`sleep.target` is `StopWhenUnneeded=yes` and gets stopped on resume,
and stopping a target does **not** cascade stop jobs to the units it
wants. A unit is only auto-stopped if it carries `StopWhenUnneeded`
itself. Ours must not.

So after the first suspend of a boot, both units sit there, still
active, forever. systemd does not issue a fresh start job to a unit
that is already active. The second suspend of the boot pulls
`sleep.target`, the transaction looks complete, the vendor helper
runs, and your machine BUGs at 19:16 with zero workaround coverage
and a journal that shows the workaround units last started hours
ago. First suspend protected, every later one silently naked. That
is not a hypothetical; it is the exact failure that produced the
third reproduction of the trace at the top of this file.

The fix is one `ExecStart` at the end of the resume chain:

```
ExecStart=/usr/bin/systemctl --no-block stop gpu-seats-sleep.service nvidia-uvm-suspend.service
```

Once the ordered resume work has run, stop the two suspend-side
units so they return to inactive and the next `sleep.target` pull
starts them fresh. Their `ExecStop` passes are inert by design at
that point (the hook's start pass finds its state file already
consumed and does nothing; the UVM reload finds the module already
loaded and does nothing), so the stop can never double-apply
anything. `--no-block` because re-arming is eventual; nothing in the
resume path waits on it.

**How you prove the re-arm works:** the unload script writes a state
file on every run. Suspend twice in a row without rebooting. If the
state file's timestamp moves on the second suspend, the unload ran.
If it does not move, you do not have a workaround, you have a
one-shot. Our proof run: cycle 1 suspend 02:16:20, state rewritten
02:16:25; cycle 2 suspend 02:18:50, state rewritten 02:18:56. Second
cycle, same boot, unload executed. That timestamp is the whole ball
game.

## Install

```
git clone <this repo>
cd nvidia-uvm-suspend-workaround
sudo ./install.sh
```

`install.sh` is idempotent, takes a dated backup of anything it
replaces (into `/var/backups/nvidia-uvm-suspend-workaround-<stamp>`),
never overwrites an existing config, then runs `daemon-reload`,
`systemd-analyze verify` on the units, and enables them. It also
takes `--dry-run` (prints every action, touches nothing) and
`--root DIR` (stages a full install into a directory, for building
images or inspecting exactly what would land where).

Then set your stop list:

## Config

`/etc/nvidia-uvm-suspend-workaround.conf`:

- `GPU_SEAT_USER` — the user whose user-manager owns your GPU
  services, if they run as user units (local LLM servers usually
  do). Empty if everything is a system unit.
- `GPU_SEAT_USER_UNITS` — user units to stop before suspend, e.g.
  `llama-server.service embeddings.service speech.service`.
- `GPU_SEAT_SYSTEM_UNITS` — system units to stop, e.g.
  `ollama.service`.
- `UVM_DRAIN_WAIT` — seconds the unload gate waits for holders to
  release the UVM devices after being stopped/signalled, before it
  aborts the suspend. Default 20.

Only services that are active get stopped, and only those get
restarted. A service stopped by holder *enforcement* (it was not on
the stop list but was holding the device) is logged loudly and is
**not** restarted; the log line is the record. Put everything that
touches CUDA on the list.

## Uninstall

```
sudo ./uninstall.sh
```

Removes the four units, both scripts, and the drop-in, and reloads
the daemon. Your config file is left in place (delete it by hand if
you want it gone). Backups from install stay under `/var/backups/`.
The machine is back to its pre-install suspend behavior, which, to be
clear, is the behavior that corrupts kernel lists.

## Evidence

From the machine that produced the trace (two GPUs, kernel 6.12,
driver 580.196.11; the bug also reproduced on 550 and 570 branch
drivers):

- **The fault**: reproduced 2026-12-12, 2026-12-14, 2026-12-15,
  identical `list_add` trace in `nv_uvm_suspend`, faulting process
  `nvidia-sleep.sh`. The third reproduction was a *second* suspend in
  one boot, which is how the re-arm defect was found.
- **The gate**: with holders deliberately present, the unload unit
  audits them by name and owning unit, enforces, and exits 1 with
  the module still loaded and no suspend attempted. After
  `daemon-reload`, `systemctl show systemd-suspend.service -p
  Requires` includes `nvidia-uvm-suspend.service`, and
  `systemd-analyze verify` over all five suspend/resume units is
  clean.
- **A full cycle**: stop pass completes in ~3 s for four services;
  `PM: suspend entry (deep)` follows ~1 s later; one wake-on-LAN
  packet; shell answers ~7 s after the packet; the resume chain
  fires inside the resume second and restarts exactly the recorded
  services, in reverse order, with no operator action. Zero Xid,
  zero `list_add` lines in the cycle.
- **Two consecutive cycles, one boot** (2026-12-17): suspend
  02:16:20, wake, suspend again 02:18:50, wake. Unload state file
  rewritten on **both** cycles (02:16:25 and 02:18:56), which is the
  re-arm proof. Zero Xid and zero `list_add` across the whole boot's
  kernel log at close. All four workaround units inactive after each
  cycle, armed for a third.

## Known limits

- The `Requires=` gate covers `systemd-suspend.service`. Hibernate,
  hybrid-sleep and suspend-then-hibernate still run the unload first
  (it arms on `sleep.target` and fails loudly), but a failed unload
  does not cancel *their* start jobs. Mirror the drop-in onto them
  if you use them.
- If a resume chain wedges before the resume units run, re-arming
  does not happen either. That machine needs an operator anyway; do
  not attempt a suspend out of a wedged resume state.
- The unload script's holder enforcement stops units and SIGTERMs
  loose processes. It never SIGKILLs. Escalation inside a unit stop
  is systemd's own stop semantics, same as any `systemctl stop`.

## License

MIT. See `LICENSE`. Versioning is CalVer; see `VERSION`.
