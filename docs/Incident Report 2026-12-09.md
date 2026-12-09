# Incident Report — 2026-12-09

## OpenClaw Triad: deterministic boot failure (exit 78) on macOS Docker bind mounts

**Severity:** High — full outage of the trading committee; state at risk during recovery.
**Duration:** ~6 hours active debugging.
**Resolution:** state migrated from a VirtioFS bind mount to a named Docker volume (native ext4 inside the Linux VM).
**Data impact:** none. All databases recovered intact (Dec 3 snapshot); no trades or journal entries lost.

---

## Timeline

| Time (approx) | Event |
|---|---|
| Before incident | Gateway running normally on macOS + Colima, state bind-mounted from `~/.openclaw`. Offsite backups to Proton Drive nightly. |
| Trigger | Routine investigation of startup logs; user hit Ctrl-C on `make logs` mid-boot, then began troubleshooting. |
| Symptom | `openclaw-triad` crash-loops: boots ~500ms into startup phases, dies with **exit 78** at/around `state-snapshot`, restarts (`restart: unless-stopped`). |
| Misdirection 1 | A hand-written `.env` with guessed values (`CONTAINER_STATE_DIR=./state`, invented `BASE_IMAGE`) — fixed, not the cause. |
| Misdirection 2 | Suspected DB corruption → **three** known-good databases tried (Dec 3 offsite restore, older Time Machine state, fresh copy): **all failed identically.** |
| Misdirection 3 | Suspected 2026.12.6 regression (released 3 days prior) → sidecar bisect to 2026.11.8: **failed identically** once the stale lease was cleared. |
| Turning point | Lease recovery + doctor succeeded in a loose sidecar; failure isolated to the *publication* step ("SQLite publication staging directory changed"), on the same DB, both versions. |
| Root-cause test | Migrated identical data to a named Docker volume (native ext4 in the VM). **Boots clean. Committee restored with Dec 3 memory intact.** |

## Root cause

OpenClaw's snapshot publisher stages the SQLite database in a sibling directory, records a stat fingerprint, publishes, and verifies the staging directory is unchanged. On **macOS Docker engines (Colima / Docker Desktop / OrbStack)**, container filesystem access crosses a VM boundary through a translation layer (virtiofs/9p). That layer does not preserve the exact filesystem semantics the publication guard assumes. The result is a **false-positive tamper detection** — "staging directory changed" — on perfectly healthy databases, deterministically, regardless of data, OpenClaw version, or container environment.

Related upstream evidence: OpenClaw issues #164319 (bind-mounted state dirs), #166931 (staging identity recorded before write-handle close), #139214 / #120549 (virtiofs/9p named as problem surfaces; PR #120597 added virtiofs journaling detection).

**Not the cause** (each verified directly): stale `.sqlite-publish-*` debris; the 0-byte `pre-startup-migration…bak.capturing` file; UID/GID mismatch (501:20 confirmed correct); disk space; missing/restored databases; the 2026.12.6 release (2026.11.8 failed identically); a worn Colima VM (rebuilt from scratch — failed identically); host daemon interference (60-second metadata-drift probe: clean); rename/hardlink/birth-time semantics (probe battery: stable).

## Compounding factors

1. **Crash-loop self-sustainment:** `restart: unless-stopped` restarts the gateway every few seconds; each boot overlaps the last, churning staging directories that then look "tampered" to the next boot and to offline `doctor` runs. Exit 78 is a *configuration/environment refusal* — the correct policy is to stay down and alert, not restart (addressed for Linux deployments via systemd `RestartPreventExitStatus=78`).
2. **Restores carry fossils:** a database restored from backup contains the gateway ownership lease of the *running* container at backup time. It must be cleared with `openclaw gateway recover-lock --confirm <fingerprint>` — the fingerprint is challenge-response and rotates each attempt; use the newest one printed.
3. **Volume copies need chown:** data copied into a named volume by a root sidecar arrives root-owned (mode 600); the container's uid-501 process then reads it as "Missing config". Every restore/seed must end with `chown -R 501:20`.
4. **Compose prefixes volume names:** a volume declared as `openclaw-state` in a project is created as `openclaw-triad_openclaw-state`. Sidecar tooling must address the prefixed name — or the compose file must pin `name:` explicitly (generator v3.4 does).

## Resolution

1. Seeded a named Docker volume from the host state directory.
2. Directed compose at the volume (initially via `docker-compose.override.yml`; made native in generator v3.4 with the `STATE_STORAGE` knob).
3. Cleared the stale lease (recover-lock), fixed ownership (chown), booted: `[gateway] ready`.

## Permanent safeguards (the diff this incident produced)

- **Generator v3.4:** `STATE_STORAGE=volume|bind`, auto-detected — volume on macOS (where bind is known-broken), bind on native Linux (where bind is correct). Fixed volume name (`openclaw-state`, no project prefix).
- **Makefile v3.3:** storage-mode-aware `backup`/`restore`; `make volume-seed` (scaffold + chown into the volume); `make volume-adopt` (one-time migration from the prefixed legacy volume); `make repair` (offline recover-lock + doctor sidecar against the volume, `FINGERPRINT=` override).
- **Rebuild v1.6:** live-state backup before any teardown; portable sed shim (GNU/BSD) so the heal engine survives the Linux migration; storage-mode inspection points; post-boot help teaches the repair ritual.
- **Version pinning:** `OPENCLAW_VERSION` pinned in `.env` (was `latest` — a three-day-old release turned a diagnosis into a regression hunt).

## Carry-forward to the Linux production host

- Bind mounts are **correct** on native Linux — this failure mode does not exist there (no VM translation layer). Do NOT bring the volume workaround as cargo cult; the generator's `STATE_STORAGE=bind` default handles it.
- Beware any environment that reintroduces a translation layer: Colima-on-Linux, NFS/SMB-mounted state dirs, WSL2 `/mnt/c`. The failure signature is exit 78 + "SQLite publication staging directory changed" — recognize it instantly.
- Exit 78 should halt and page, never crash-loop (systemd `RestartPreventExitStatus=78`).
- Any restored database should be followed by a lease-recovery check before boot.

*"Checks fail closed: an unverified snapshot halts business, it does not proceed on assumption."* — the guard worked as designed; it was the filesystem that was lying.
