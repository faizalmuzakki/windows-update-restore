# windows-update-restore

Undoes everything [windows-update-disabler](https://github.com/tsgrgo/windows-update-disabler) turns off, and **tells you which parts actually worked**.

Run `restore updates.bat`. That's it.

## Why not just use `enable updates.bat`

The upstream undo script chains steps with `&&` and `-ErrorAction SilentlyContinue`, so a failed step looks identical to a successful one. It also can't handle the state people actually get stuck in. This one:

- **Is idempotent** — every step checks current state first, so re-running is safe.
- **Handles `wuaueng.dll` *and* `wuaueng_BAK.dll` both existing.** Upstream's `rename` fails here and leaves a world-writable (`Everyone:F`) DLL sitting in System32 — a local privilege-escalation hole. This deletes the stale leftover instead.
- **Handles both files missing** — reports it and points at `DISM /RestoreHealth` rather than failing silently.
- **Needs no PsExec.** SYSTEM comes from a temporary scheduled task, so no vendored 834 KB binary and no `PUA:Win32/PsExec` AV flag.
- **Prints a pass/fail report**, verified independently of the steps that claimed success — DLL presence, ACLs (by SID, so it works on non-English Windows), service start types, leftover `*_BAK.dll`, remaining disabled tasks.

## What it restores

| | |
|---|---|
| `wuaueng.dll`, `WaaSMedicSvc.dll` | renamed back from `_BAK`, ownership returned to TrustedInstaller |
| `wuauserv`, `UsoSvc`, `uhssvc`, `WaaSMedicSvc` | stock start types |
| `HKLM\...\WindowsUpdate\AU\NoAutoUpdate` | removed |
| `WaaSMedicSvc` `Start` + `FailureActions` | stock values |
| update scheduled tasks | re-enabled |

Not restored: the cleared recovery actions on `wuauserv`/`UsoSvc`/`uhssvc` (cosmetic — the next cumulative update resets them), and `C:\Windows\SoftwareDistribution`, which Windows recreates on its own.

If any step reports FAIL: run `sfc /scannow`, then run this again.

---

Not affiliated with tsgrgo/windows-update-disabler. Independent rewrite of its undo path.
