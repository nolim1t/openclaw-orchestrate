<div align="center">

<img src="https://raw.githubusercontent.com/nolim1t/openclaw-orchestrate/master/docs/banner.png" alt="OpenClaw Triad" width="480"/>

# OpenClaw Triad 🐾

![CI](https://img.shields.io/badge/CI-github__actions-2088FF?logo=githubactions)
![License](https://img.shields.io/badge/License-MIT-green)
![Shell](https://img.shields.io/badge/Shell-bash_3.2%2B-blue)
![Platform](https://img.shields.io/badge/Platform-macOS%20%7C%20Linux-lightgrey)

**Three AI agents. One treasury.**

</div>

- 🦊 **Scout** — hunts signals across the testnet markets
- 🦉 **Risk** — guards position limits and the daily loss ceiling
- 🪷 **Judge** — arbitrates when the other two disagree

> ⚠️ **Testnet only, for now.** The committee trades pretend money. Real-money
> integration comes only after the paper track record earns it.

---

## Why "triad"?

Three specialized minds beat one general mind — provided they can't capture
each other. The triad design enforces separation of concerns at the
architecture level: the Scout proposes, the Risk desk can veto, and the Judge
holds the tiebreak. No single agent touches the treasury alone.

## The journey (so far)

Born as a single trade bot, promoted to a committee in three days. Along the
way it survived a six-hour outage caused by a filesystem lying to a
tamper-detection guard — the full story lives in
[`docs/INCIDENT-2026-12-09.md`](docs/INCIDENT-2026-12-09.md), and it's why
this repo now treats *where state lives* as a first-class architectural
decision, not a deployment detail.

## Features

- **Volume-backed state** — live databases, journals, and ledgers live in a
  named Docker volume, never in a bind mount, on macOS. (On native Linux,
  bind mounts are correct and the generator emits them; see below.)
- **Storage-mode aware tooling** — `make backup` / `stash` / `restore` /
  `repair` all route to the right implementation for the platform
  automatically (`STATE_STORAGE=volume|bind`).
- **Seventeen→nineteen-point pre-build inspection** with self-healing — the
  rebuild script detects and repairs config drift *before* wasting a build.
- **Portable-by-design scripts** — BSD/GNU `sed` shim, ENVIRON-based awk
  splicing: the same code runs on macOS and Linux without modification.
- **Offsite backups to Proton Drive** — volume archive + config stash,
  versioned remotely.
- **Offline repair sidecar** — `make repair` recovers stale gateway leases
  and runs `doctor --fix` against the volume without booting the gateway.

## Architecture at a glance

```
~/openclaw-orchestrate/            # the repo (committed)
├── Makefile                      # v3.3 — mode-aware backup/restore/repair
├── scripts/
│   ├── setup-openclaw-triad.sh   # v3.4 generator (STATE_STORAGE knob)
│   └── rebuild-openclaw.sh       # v1.6 — 19-point inspected rebuild
└── env/                          # secrets stash (gitignored)

~/.openclaw/                       # generated, gitignored — compose files only
├── docker-compose.yml            # declares the named volume natively (v3.4)
├── docker.env                    # interpolation vars (no secrets)
├── .env                          # secrets (gitignored)
└── Dockerfile

docker volume: openclaw-state     # ⭐ THE LIVE STATE (macOS volume mode)
├── openclaw.json                 # gateway config (schema-valid)
├── state/openclaw.sqlite         # committee memory
├── agents/<name>/                # per-agent DBs and journals
├── workspace-triad/              # shared ledgers, trading.json, calibration
└── plugins/telegram-bot/
```

> **Platform note (the 2026-12-09 lesson):** on macOS, Docker runs inside a
> VM and container filesystem access crosses a translation layer (virtiofs).
> That layer defeats OpenClaw's SQLite snapshot publication guard —
> deterministically, on *any* database — and the gateway crash-loops with
> exit 78. Named volumes live on native ext4 inside the VM and are immune.
> On native Linux there is no translation layer: bind mounts are correct,
> and the generator auto-selects them (`STATE_STORAGE=bind`). Do not put
> state on NFS/SMB or WSL2 `/mnt/c` mounts — same failure family.

## Quick start

```bash
git clone https://github.com/nolim1t/openclaw-orchestrate
cd openclaw-orchestrate
make init                 # dirs + .env seeded from stash/example
# edit ~/.openclaw/.env — API keys, roster, models
make setup                # generate the stack (reads .env)
make docker-build
make volume-seed          # macOS/volume mode: scaffold INTO the volume
make docker-up
make logs                 # expect [gateway] ready + roster registering
```

First contact:

```bash
docker exec -it openclaw-triad openclaw agent \
    --agent seer --message "Hello - introduce yourself in one sentence."
```

### One-command rebuild

```bash
scripts/rebuild-openclaw.sh        # backs up live state FIRST, then rebuilds
```

Flags: `--yes`, `--fresh-vm`, `--no-build`. In volume mode, Phase 3 deletes
only the host scaffolding — committee memory survives in the volume.
Inspection point 19 refuses to boot on an unseeded volume, and point 18
catches a compose file whose storage mode contradicts the platform.

## Make targets

| Target | What it does |
|---|---|
| `make init` | Create dirs, seed `.env` (stash > example) |
| `make setup` | Regenerate the stack from `.env` values |
| `make docker-build` | Build the container image |
| `make docker-up` / `docker-down` | Start / stop the gateway |
| `make volume-seed` | *(volume mode)* Scaffold + chown state INTO the volume |
| `make volume-adopt` | *(volume mode, once)* Adopt the legacy prefixed volume |
| `make backup` | Snapshot live state to `~/openclaw-backups/` (mode-aware) |
| `make stash` | Pull `openclaw.json` + `.env` out of live state, upload to Proton Drive |
| `make backup-offsite` | Backup + stash + upload archive (full offsite sync) |
| `make restore` | Restore live state from the local archive |
| `make restore-offsite` | Pull everything from Proton Drive and restore |
| `make repair` | Offline recover-lock + doctor (stale lease; `FINGERPRINT=` override) |
| `make logs` / `logs-system` | Follow logs / last 100 lines |
| `make shell` | Shell into the container |
| `make status` | Deployment + state health (mode-aware) |
| `make agents` | Show roster and preset |
| `make telegram` | Register the Telegram channel (once, post-boot) |
| `make vpn-verify` | *(optional cloak)* VPN commissioning check — refuses on unsealed keys |
| `make vpn-up` / `vpn-down` | Bring the WireGuard tunnel up / down (root one-shots, journaled) |
| `make vpn-status` | Egress health: `0` ok · `1` defect · `3` indeterminate |
| `make vpn-rotate` | Switch exit country: `sudo make vpn-rotate EXIT=CH NOTE="reason"` |
| `make clean` | Remove containers + image (state preserved) |
| `make wipe` | ☣️ Remove ALL state incl. the volume (typed confirmation) |

## VPN (optional privacy cloak)

Optional WireGuard egress routing with formal, journaled exit-country
rotation. **Off by default** — nothing changes until you stage configs and
run the targets.

- **Root-managed.** `vpn-up`/`vpn-down`/`vpn-rotate` need root (wg-quick,
  `/etc/wireguard/`, a root:700 config dir). `vpn-status` is read-only.
  Never grant agents or containers sudo or group access to these paths.
- **Keys never enter git or any env file.** WireGuard private keys are
  secrets: restore them from the secrets stash to
  `/opt/triad/state/vpn/exits/<cc>.conf`, `chown root:root`, `chmod 600`.
  `vpn-verify` refuses on anything less.
- **Journaled before acting.** Rotations append to the deploy journal
  *first* (mandatory `NOTE=`), then flip the active symlink. `vpn-up` /
  `vpn-down` record their transitions with the real exit code.
- **Read-only status, watchdog exit codes.** `vpn-status` exits `0`/`1`/`3`
  (ok / defect / indeterminate) and never heals or loops. Wire it into an
  existing scheduler as a one-shot; do not add a second runner.
- **Fail-open, loudly.** Tunnel down = egress on the bare host IP *and*
  `vpn-status` exits `1` so your pager fires. Fail-closed (kill-switch)
  is deliberately deferred.
- **Rotation policy.** Exit configs are country codes only
  (`VPN_EXITS_OK`); adding an exit is a deliberate change, and
  `vpn-rotate` refuses any exit without a staged config.

Commissioning: stage configs → `vpn-verify` → `vpn-up` → verify SSH
still responds → `vpn-status` against `VPN_EXPECT=<CC>`.

## Nostr (destination wire alongside Telegram)

Telegram stays the working wire until the Nostr wire is proven steady **and**
relay redundancy exists — losing the fallback before the replacement's
redundancy is how committees go dark. This section ships the scaffolding; it
is **OFF unless `NOSTR_RELAYS` is set** (empty/unset = not commissioned).

Topology: **three npubs, one per seat, three independent host-side key
ceremonies — never a shared seed.** Bindings are peer-scoped per seat npub,
with fingerprints verified at binding time. Rotation: `docs/nostr-rotation.md` rides in
the same PR — a procedure that waits for the next PR doesn't exist. Key
generation: `docs/nostr-key-ceremony.md` + `make nostr-key-init` (nak-based,
host-side, refuses to overwrite an existing identity).

Non-negotiable rules (all enforced by `make nostr-verify` as loud refusals):

- **Keys:** keyfile material is mode 600 owned by the runtime user
  (`triadops`), generated host-side by root as a one-shot,
  gitignored from day one, never in env files, never in an agent context.
  The env var carries the *path*; the file holds the *material*.
- **Mnemonic:** a BIP-39 seed phrase is the master secret that outranks every
  derived key. Host-side ceremony, shown once on the host console to the
  owner, never wired, never journaled, never pasted into any DM — not even an
  encrypted one. Backups cross wires by the owner's hand only.
- **Whitelist:** `WHITELISTED_NPUBS` with `dmPolicy: "allowlist"` — both
  halves required. Unset = channel refuses to start; empty never degrades to
  "allow everyone"; wildcards refused; invalid npubs refuse the whole list.
  Note the pairing-default trap: `allowFrom` without `allowlist` still answers
  strangers. A whitelist bounds *who*, not *how much* — rate limiting is a
  separate control.
- **Relays:** 3–4 reputable public relays, different operators; a DM is
  delivered on ≥2 acks, retry with jitter below that. The owner's own relay
  joins in steady state on a separate VPS in a separate region — and its URL
  gets the same redaction rules as every other relay. **No relay URLs in
  committed files** — slot names only, same class as the VPN endpoints.
- **Public feed:** anchor events are `row_id` + `chain_hash` + `ts`, nothing
  else — hard refusal on any other field. A separate broadcast kind carries
  its own enumerated allowlist and the screenshot test: *comfortable with a
  stranger screenshooting it forever? If not an immediate yes, it doesn't
  publish.*
- **openclaw.json:** human-run only. Atomic parse-merge, timestamped backup,
  validate after write. No automation writes that file.

Commissioning: env slots set → `make nostr-verify` → key ceremony → bindings
merge (human) → re-run `nostr-verify` → watch DM delivery across ≥2 relays
before retiring anything anywhere.

## Configuration highlights

- **Secrets never enter git.** `.env` holds keys; the stash
  (`env/.env.real-secrets`, gitignored) survives `make wipe` and the
  rebuild's pinned-tag fetch. Mirror it offsite with `make secrets-save`.
- **Pinned runtime.** `OPENCLAW_VERSION` in `.env` — upgrade deliberately,
  never `latest`. The repair sidecar can test a new version against real
  state before you commit to it.
- **State storage.** Auto-detected (`STATE_STORAGE`), recorded in
  `docker.env`, validated by inspection. Override explicitly if you must.
- **Ownership matters.** `VOL_UID`/`VOL_GID` must match `APP_UID`/`APP_GID`
  in `docker.env`; root-owned files in the volume read as "Missing config".

## Safety & design principles

> *"Checks fail closed: an unverified snapshot halts business, it does not
> proceed on assumption."* — the guard worked as designed; it was the
> filesystem that was lying.

- Exit 78 means **stop and diagnose**, never restart-thrash (on Linux
  deployments, systemd `RestartPreventExitStatus=78` enforces this).
- Restored databases carry a stale gateway lease — always run `make repair`
  after a restore if boot cites one.
- Backups happen **before** teardown, not as an apology after it.
- Every generated file is disposable; every byte of state is either in the
  volume or in the backup archive. Regenerate freely.

## Development

Scripts target **bash 3.2** (no associative arrays, no `${var,,}`) and are
BSD/GNU-portable by construction: the `si()` sed shim, ENVIRON-based awk
splicing, and `bash -n` in CI keep both platforms honest.

## Roadmap

- [x] Self-healing rebuild (v1.6) with 19-point pre-build inspection
- [x] Volume-backed state + mode-aware backup/restore/repair (v3.3/v3.4)
- [x] Portable BSD/GNU scripts (survives the Linux migration)
- [ ] Paper-trading dashboard
- [ ] Testnet integrations
- [ ] Real-money rollout *(earned, not scheduled)*

## Contributing

PRs welcome. Keep scripts bash-3.2-safe, verify with `bash -n` +
`docker compose config`, and one variable per change.

## License

MIT — the repo. Your keys and your committee's memory remain yours.

## Disclaimer

Past performance by three imaginary animals is no guarantee of future
returns. Especially when one of them is an owl.

---

<div align="center"><sub>🐈 Built with OpenClaw · disciplined by incident 📋</sub></div>
