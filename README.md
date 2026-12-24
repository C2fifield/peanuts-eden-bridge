# peanuts-eden-bridge

Two-way game-save bridge between **Peanuts Native** (Switch ports on Android, e.g. AYN
Thor) and **Eden**, connected through an existing syncthing mesh by a watcher on one
always-on machine. Play on either side; the other receives it. No export/import anywhere.

```
[Thor] Peanuts Saves folder --syncthing--> bridge machine: <PeanutsRoot>
                                                  |  peanuts-eden-bridge (this package)
             eden tree <--syncthing-- bridge machine: <EdenSaveRoot>
                |
           your other devices
```

## The rules that keep saves safe

- **Three trigger modes** (`$TriggerMode` in config.ps1):
  - `watch` (default): file-change watchers on both roots queue a pass after
    `$DebounceQuietSeconds` of quiet (hard-capped at `$DebounceMaxSeconds` if writes never
    stop), plus a timed verification sweep every `$BackstopSeconds` — FSW can silently drop
    events under burst load, and the sweep re-derives truth from file contents anyway.
    Idle cost: zero disk reads, no RAM cache warming.
  - `poll`: no watchers; a full pass every `$PollSeconds`. Most robust where watchers are
    unreliable — e.g., save trees on network shares. Costs a read sweep every interval.
  - `both`: watchers AND a timed sweep every `$PollSeconds` — event speed with the tightest
    correctness net. (Mechanically `watch` with a low `$BackstopSeconds`; the named mode
    just makes the config self-documenting.)
  The bridge's own copies can re-trigger a watcher; that pass is harmless — it verifies the
  copy landed. Every pass logs one `pass (change)` / `pass (timed)` line: your heartbeat
  and liveness proof.
- **Per-side hashes.** Each pass records what it last saw on each side and copies only
  the side that changed *since the last observation*. Its own writes never echo back as
  changes.
- **Both sides changed => CONFLICT.** Nothing is copied; a CONFLICT line lands in the
  log and both saves stay untouched. It resolves itself the moment you play exactly one
  side. Deliberate override: `-Once -ForceFrom peanuts|eden -ForceTitle <16-hex-id>` —
  the only command that overwrites without a detected change.
- **First observation.** Sets present on both sides with different content are logged
  and left alone until one side changes. A completely cold start (no `state.txt`) logs
  one harmless round of CONFLICT lines while it records observations, then goes quiet.
- **Stability probe.** Size+mtime must hold steady for 2 s per file before any copy;
  mid-write saves are skipped, not copied.
- **Single instance.** `state/bridge.lock`; a second launch logs and exits. Windows: the
  lock holds the owner PID, and a lock whose owner is dead is taken over on next start
  (a file lock, not a named mutex: mutex namespaces split across accounts and elevation).
  Linux: the same file is held with `flock` — kernel-released, so staleness can't occur.
- **Working files** (`*.lock`, `*.work`, ...) are excluded everywhere — `$IgnorePatterns`
  in config.ps1. Keep it in parity with the `.stignore` inside Peanuts' Saves folder.

## Requirements

Windows: PowerShell 5.1+, robocopy (both inbox).
Linux: bash 4+, rsync, sha256sum, flock; `inotify-tools` (`inotifywait`) for trigger
modes watch/both; systemd user service for autostart (see "Install on a new machine
(Linux)").

Shared by both: one designated bridge machine, always on, syncthing delivering BOTH save
roots to it. Exactly one instance runs per mesh — the lock guards a machine, not the
cluster. Peanuts' dedicated Saves folder configured and shared; eden's user-save tree
shared.

## Install on a new machine (Windows)

1. Copy this folder there (anywhere; avoid spaces in the path).
2. Edit `config.ps1` — every site-specific value lives there:
   - `$PeanutsRoot`, `$EdenSaveRoot` — where the two save trees are on that machine.
   - `$StateDir` — defaults to `state/` inside this package; fine as-is.
   - `$ProfileMap`, `$DefaultProfile` — see "Deriving the profile mapping".
   - `$TriggerMode`, `$PollSeconds`, `$BackstopSeconds`, `$Debounce*` — trigger tuning,
     per the modes above. `$BackstopSeconds = 0` in watch mode means strict event-only:
     a missed watcher event can then stall syncing until the next change.
   - `$IgnorePatterns`, `$SkipTitles` — usually left alone.
3. Derive the mapping with `.\find-mapping.ps1` (below) — the only real investigation in a fresh install.
4. Run as Administrator:
   `powershell -NoProfile -ExecutionPolicy Bypass -File .\setup-peanuts-task.ps1`
   It registers a startup task (SYSTEM, no time limit, single instance), starts it once,
   and prints the log tail. Success = a `=== bridge start (once=False ...) ===` line.
5. Optional: share this folder with your other devices too, so `state/bridge.log` flows
   back — remote debugging without walking to the machine. The package `.stignore` keeps
   `state.txt` and the lock per-machine. Leave file versioning OFF for this folder; the
   save folders have their own.

## Install on a new machine (Linux)

Same package, twin scripts — every site-specific value lives in `config.sh` (same names
and meanings as `config.ps1`, shell syntax):

1. Copy this folder there (anywhere; avoid spaces in the path).
2. Edit `config.sh`: `$PEANUTS_ROOT`, `$EDEN_SAVE_ROOT` (both required — empty values
   fail loudly), `$PROFILE_MAP` / `$DEFAULT_PROFILE` (step 3), trigger knobs
   (`$TRIGGER_MODE`, `$POLL_SECONDS`, `$BACKSTOP_SECONDS`, `$DEBOUNCE_*`),
   `$IGNORE_PATTERNS`, `$SKIP_TITLES`.
3. Derive the mapping: `bash find-mapping.sh` — read-only, prints paste-ready
   `$PROFILE_MAP` / `DEFAULT_PROFILE` lines. Run it before the bridge's first pass.
4. Install — no admin rights needed (it's a user service):
   `bash setup-peanuts-service.sh`
   Checks dependencies and prints install commands for anything missing, writes
   `~/.config/systemd/user/peanuts-eden-bridge.service`, enables + starts it, and turns on
   linger so the bridge runs at boot without a login. Prints the log tail; success =
   `=== bridge start ===` plus `trigger mode '...'` and a first pass line.
5. Logs: `journalctl --user -u peanuts-eden-bridge -f`, or `tail state/bridge.log`.

Linux-only implementation differences (behavior is identical): the lock is `flock`
(kernel-released — no stale-PID takeover), copying is `rsync`, watching is `inotifywait`
(package `inotify-tools`; only needed for `watch`/`both` modes). Uninstall:
`bash uninstall-peanuts-service.sh`.

## Deriving the profile mapping

Peanuts names save sets `<titleid>_user_<peanuts-user-hash>`; eden stores saves under
`<nand>/user/save/<user-slot>/<profile-id>/<titleid>/`. `$ProfileMap` translates one to
the other; a peanuts set without `_user_` (first user) maps to `$DefaultProfile`.

Shortcut: `.\find-mapping.ps1` (Linux: `bash find-mapping.sh`) automates exactly this
proof — read-only, run from the package folder after the config file points at your
roots. It cross-hashes every peanuts set
against every eden profile directory, prints the proven pairs plus paste-ready
`$ProfileMap` / `$DefaultProfile` lines, and flags sets whose sides diverged or matched
nothing. Run it BEFORE the bridge's first pass: a set the bridge already copied would
match its own copy — a circular proof. The manual method below is the same proof, by hand.

To confirm a mapping empirically: pick a title saved on both sides, `sha256sum` its
files in the peanuts set and in each candidate eden profile directory — the profile whose
files match byte-for-byte is the mapping. Byte-identity between the platforms is expected
(raw Switch saves, no conversion); if it isn't identical, stop and investigate before
trusting anything. Note eden's all-zeros *user slot* may duplicate a profile's content —
treat `$DefaultProfile` as an assumption to verify, not a given.

## Runtime state (`state/`)

| file | what | syncs? |
|---|---|---|
| `bridge.log` | every start/stop/pass/copy/CONFLICT/error line | yes — your visibility channel |
| `state.txt` | per-side hashes the bridge compares against | no (per-machine) |
| `bridge.lock` | owner PID of the running instance | no (per-machine) |

## Troubleshooting

| symptom | meaning |
|---|---|
| `roots not ready` lines at boot | bridge started before syncthing/the drive was ready; it retries every 30 s and self-heals — ignore until watching starts |
| `another peanuts-eden-bridge instance is already running` | the guard working; check the PID in `state/bridge.lock` if nothing should be running |
| CONFLICT for sets you know are identical | cold state recording first observations — harmless, one round, then quiet |
| Sync silent although a side changed | in watch/both mode a watcher may have missed a burst (FSW drops events silently under load); the timed sweep bounds staleness to `$BackstopSeconds` (watch) or `$PollSeconds` (both) — or switch to poll mode if your roots live on a network share. Check the log for `ERROR loop`/`ERROR pass` lines |
| Task shows Running, no log lines | the task definition went bad (GUI XML-edit quirks); rerun setup from this folder — the scripts bypass the GUI editor entirely |
| Service won't start or keeps restarting (Linux) | `journalctl --user -u peanuts-eden-bridge -n 50`; config errors print one line; missing inotifywait → install `inotify-tools` or set `$TRIGGER_MODE='poll'` |
| Bridge silent after reboot (Linux) | linger probably off → `loginctl enable-linger $USER` (setup tries this and prints the sudo command if it can't) |

## Uninstall

Windows: run `uninstall-peanuts-task.ps1` as Administrator. Linux: run
`bash uninstall-peanuts-service.sh` (no admin needed — user service). Both stop the
instance, remove the registration, and kill a stray bridge process only after verifying
its command line. Saves and `state/` are untouched.

## Redistributing

Zip this folder. Nothing in it is machine-specific except `config.ps1` / `config.sh` —
the recipient edits the one for their OS and derives their mapping. Don't ship your
`state/` contents.