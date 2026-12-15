# Triad Ops Runbook & Migration Journal

**OpenClaw Triad — infrastructure documentation**
Generated from the December 2026 Mac → VPS migration. All secrets, keys, tokens, and
public IPs have been stripped; placeholders use `<ANGLE_BRACKETS>`.

> Doctrine source: the committee's own rules, proven expensive at the infrastructure
> layer: *checks fail closed; unverified does not proceed; silence is the ruin case;
> unauditable is vetoed; a well-reported defect is a win.*

---

## Part I — Migration Journal (what actually happened)

Condensed record of the 2026-12-15 migration and its aftermath. Each entry names the
failure, the symptom that misled us, and the root cause. Read this before trusting
any single diagnostic signal during the next migration.

### 1. Environment deltas that broke silently

| Symptom | Misleading theory | Root cause |
|---|---|---|
| `docker compose --env-file …` → `unknown flag` | Corrupt compose file | Distro `docker.io` install had no compose v2 plugin |
| `docker-compose version` → 1.29.2 | — | EOL Python compose; generated files (no `version:` key) are v2-only |
| Daemon crash-loop `failed to load listeners: no sockets found via socket activation` | Bad install | Stale `docker.socket` unit state from the old package; `rm /var/run/docker.sock` + restart both units fixes it |
| `range of CPUs is from 0.01 to 1.00` | Compose bug | 1-CPU VPS; `CONTAINER_CPUS=2` baked into generated config — set `CONTAINER_CPUS=1` and `CONTAINER_MEM_LIMIT=1500m` in `.env` (source of truth) AND `docker.env` (runtime) |

### 2. Backup / restore chain findings

- **CLI flag dialects** (Proton Drive CLI ≥ 0.9): downloads use
  `-f remove -d merge`; uploads use `-f replace` or `-f create-new-revision`.
  There is **no `-c`**. The old Makefile's `-c replace` is download-invalid
  *and* upload-invalid.
- **Archive topology must be named `state/` at top level** — restore extracts with
  `-C $(dirname OPENCLAW_STATE_DIR)`, so the inner folder name is load-bearing.
- **The tarball carries topology, not just state.** A Mac-era
  `docker-compose.override.yml` (volume-mode) rode in with the archive and silently
  overrode the bind-mount compose. Result: container booted against an **empty named
  volume** while every diagnostic ran against the real state dir.
  **Consequence map:** every "false" indicator that day (exit 78 "Missing config",
  failing healthcheck, doctor refusals, silent bots) was a *truthful report about the
  empty volume*. The systems checked correctly; the environment lied.

### 3. Exit-78 arc (the longest red herring)

Investigated and exonerated, in order: config content (passed `openclaw setup` with
zero diff), sqlite schema (42 vs supports-22/36/42 confusion across three build
versions — `OPENCLAW_VERSION=latest` resolves differently per build date; pin it),
ownership (uid mismatch Mac 501 → VPS 1001), `read_only` rootfs, `cap_drop: ALL`,
env-file injection, hostname, healthcheck/restart policy. All individually tested
clean with bare `docker run`. The failure followed the compose *merged environment* —
which finally pointed at compose override merging as the divergence.

**Fix precedent:** after any restore, run:
```
ls $STATE_DIR | grep compose
```
Exactly one `docker-compose.yml` may exist. Quarantine anything else
(`mv x.yml x.yml.quarantined`) before `make setup` / `docker-up`.

### 4. Version pinning rules (learned the hard way)

- `OPENCLAW_VERSION=latest` **resolves differently on every machine/build date.**
  Pin an explicit version in `.env` (and keep `docker.env` aligned), or accept that
  config/state/runtime schemas drift between rebuilds.
- `OPENCLAW_REPAIR_VERSION` (Makefile default: a frozen constant) was *older* than
  the schema of the restored state — the doctor refused the patient. Rule: repair
  tooling must always be >= the writer build of the state DB. Default it from
  `OPENCLAW_VERSION` in `.env`, never a constant.
- The sqlite schema preflight message names the writer build — but "writer" is not
  necessarily "last server." Trust the schema number, not the version label.

### 5. Restore-order protocol (validated end-to-end twice)

1. `make docker-down` **before** any state overwrite (live sqlite ≠ overwritable).
2. Restore archive → quarantien compose overrides → `chown -R` to the box's real uid.
3. `make setup` (regenerates *this box's* config; state is preserved — config is
   regenerable, memory is not).
4. `make docker-up` → verify healthcheck **by hand**:
   `docker exec openclaw-triad test -f /home/openclaw/.openclaw/openclaw.json && echo PASSES`
5. Agent memory audit (ask the judge/seer to report the latest ledger row *from
   recollection*). This distinguishes "restored" from "reborn."
6. **Immediately** `make secrets-save && make backup-offsite` — the offsite mirror
   must stop being previous-host-era before any other work happens.

---

## Part II — Fresh-box rebuild checklist (Mac → Linux VPS, condensed)

Prerequisites: 2 GB RAM / 1 CPU class, Ubuntu or Debian, root or sudo.

### Base hardening (before anything with value lands)
```
# SSH key-only, then:
ufw default deny incoming
ufw allow 22/tcp
ufw enable
apt-get install -y unattended-upgrades
```

### Docker CE (never docker.io, never snap)
```
apt-get remove -y docker docker.io docker-compose containerd runc
snap remove docker 2>/dev/null
apt-get update && apt-get install -y ca-certificates curl
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/<ubuntu|debian>/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
  https://download.docker.com/linux/<ubuntu|debian> $(. /etc/os-release && echo $VERSION_CODENAME) stable" \
  > /etc/apt/sources.list.d/docker.list
apt-get update && apt-get install -y docker-ce docker-ce-cli containerd.io \
  docker-buildx-plugin docker-compose-plugin
systemctl enable --now docker
systemctl restart docker.socket && systemctl restart docker   # pre-empt socket-activation loop
useradd -m triadops 2>/dev/null || true
usermod -aG docker triadops      # RELOGIN REQUIRED
```
Verify as triadops: `docker compose version` (v2.x) and `docker ps` (no sudo).
Note `id triadops` — the uid feeds everything below (was 1001 historically).

### State tree + repo
```
mkdir -p /opt/triad/state && chown triadops:triadops /opt/triad/state
git clone https://github.com/nolim1t/openclaw-orchestrate.git \
  /home/triadops/openclaw-orchestrate
```
Add to triadops `~/.bashrc`:
```
export OPENCLAW_STATE_DIR=/opt/triad/state
export PROTON_DRIVE_CREDENTIALS_STORE=unsafe_file
export VOL_UID=$(id -u)   # if the repair target consumes these
export VOL_GID=$(id -g)
```

### Proton Drive CLI (official, headless-safe)
```
wget -O proton-drive https://proton.me/download/drive/cli/<LATEST>/linux-x64/proton-drive
# (verify SHA512 against the download index; use linux-x64-baseline on non-AVX2 CPUs)
chmod +x proton-drive && sudo install -m 0755 proton-drive \
  /home/triadops/openclaw-orchestrate/proton-drive
./proton-drive auth login        # browser flow; unsafe_file store on keyring-less hosts
```
Flag dialects: **download** `-f remove -d merge` · **upload** `-f replace`
(or `-f create-new-revision` to keep Drive revision history).

### Restore
```
cd /home/triadops/openclaw-orchestrate
make init
nano $OPENCLAW_STATE_DIR/.env
# CONTAINER_MEM_LIMIT=1500m · CONTAINER_CPUS=1 · token · roster · models
# PIN OPENCLAW_VERSION explicitly — "latest" drifts per build date
make restore-offsite
ls $OPENCLAW_STATE_DIR | grep compose     # QUARANTINE any override file
chown -R $(id -u):$(id -g) $OPENCLAW_STATE_DIR
make setup && make docker-build && make docker-up
docker exec openclaw-triad test -f /home/openclaw/.openclaw/openclaw.json && echo PASSES
```

### Post-boot ceremony (in order)
```
# 1. Memory audit
docker exec -it openclaw-triad openclaw agent --agent <judge-seat> \
  --message "Read the ledger: report the latest row, total rows, and chain integrity status. Then tell me what the committee was last working on — from your own recollection."

# 2. Canonize this host's state
make secrets-save && make backup-offsite

# 3. Channel
make telegram

# 4. Commissioning ritual (committee doctrine): watchdog --once + heartbeat row
```

---

## Part III — WireGuard cloak runbook

**Purpose:** route committee egress through a privacy exit while preserving native
SSH (connmark table) and without ever locking out the operator.

**Incident record (three lockouts, one root cause):** engaging a default route over an
unverified tunnel, and — the deep one — **`Table = off` without an endpoint pin route
creates a self-encapsulation loop**: transport packets to the peer match the tunnel's
own `0.0.0.0/0` and recurse, producing a GB-scale UDP storm that the exit (correctly)
answers by cutting the session to handshake-only. Symptoms mimic a dead path: 92 B
received against hundreds of MiB sent. **Every exit looked broken; the box was eating
its own tail.**

### Golden rules (non-negotiable, violate = lockout)

1. `Table = off` goes into the conf **before** the conf ever meets `wg-quick`.
   Without it, `wg-quick up` auto-installs the tunnel as default route — a one-way
   tunnel then blackholes the box.
2. **Endpoint pin FIRST** in PostUp — the /32 beats the /0, transport exits natively:
   ```
   PostUp = ip route add <ENDPOINT_IP>/32 via <HOST_GATEWAY> dev <HOST_NIC>
   ```
3. **Dead man's switch before every `up`, no exceptions, including "just a test":**
   ```
   systemd-run --on-active=120 bash -c 'wg-quick down <IFACE>'
   ```
4. Never `systemctl enable` any wg unit until a full up/down + reboot cycle has been
   survived with SSH intact, with the pin route present in the conf.
5. `MTU = 1280` in the conf (1420 blackholes on some cloud NICs).
6. Health-gate the route engagement — verify data, then trust:
   ```
   ping -c 2 -W 2 10.2.0.1 && ip route add default dev <IFACE> metric 50 \
     || { echo "TUNNEL DEAD — NOT engaging route"; wg-quick down <IFACE>; }
   ```
7. Never run raw `wg-quick up` on a full-route config; use the `wg-safe-up` wrapper
   (route never engages without a proven data path; every up carries its countdown).

### Reference conf shape (secrets elided)

```ini
[Interface]
Address = 10.2.0.2/32
DNS = 10.2.0.1
MTU = 1280
Table = off
PrivateKey = <SECRET — vault only, never in chat or repo>

# ORDER MATTERS: endpoint pin BEFORE the default route
PostUp = ip route add <ENDPOINT_IP>/32 via <HOST_GATEWAY> dev <HOST_NIC>
PostUp = ip route add default dev %i metric 50
PostUp = iptables -t mangle -A PREROUTING -i <HOST_NIC> -p tcp --dport 22 -j CONNMARK --set-mark 0x1
PostUp = iptables -t mangle -A OUTPUT -m connmark --mark 0x1 -j CONNMARK --restore-mark
PostUp = ip rule add fwmark 0x1 table 51820
PostUp = ip route add default via <HOST_GATEWAY> dev <HOST_NIC> table 51820
PostUp = iptables -t nat -A POSTROUTING -o %i -j MASQUERADE

PreDown = iptables -t nat -D POSTROUTING -o %i -j MASQUERADE
PreDown = ip rule del fwmark 0x1 table 51820
PreDown = ip route flush table 51820
PreDown = iptables -t mangle -D PREROUTING -i <HOST_NIC> -p tcp --dport 22 -j CONNMARK --set-mark 0x1
PreDown = iptables -t mangle -D OUTPUT -m connmark --mark 0x1 -j CONNMARK --restore-mark
PreDown = ip route del default dev %i metric 50
PreDown = ip route del <ENDPOINT_IP>/32

[Peer]
PublicKey = <peer public key>
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = <ENDPOINT_IP>:51820
PersistentKeepalive = 25
```

Facts to gather fresh per host (never recycle from a previous box):
```
ip -4 route list default        # <HOST_GATEWAY> (via …) and <HOST_NIC> (dev …)
ip route get <ENDPOINT_IP>      # must show via <HOST_GATEWAY> dev <HOST_NIC>, never the wg iface
```

### Single-IP discrimination test (safe: default route untouched)

When a tunnel misbehaves, test the peer *without* any routing commitment:
```
wg-quick up <IFACE>              # conf must already have Table = off
ip route add 1.1.1.1 dev <IFACE>
curl -m 10 -s http://1.1.1.1 > /dev/null && echo TUNNEL-ALIVE || echo STILL-DEAD
ip route del 1.1.1.1 dev <IFACE>
```
`wg show` reading: `received ≳ sent` = healthy; `sent` in MiB/GiB with `received`
in bytes = self-encapsulation loop or session throttled by the exit. Tcpdump on the
wg interface showing only outbound transport to the endpoint = the loop, live.

### Rotating the endpoint (exit change, e.g. CH → SE)

1. Proton portal → create a **new device/key generation** (new key pair) → download
   the conf for the desired server.
2. Verify freshness: interface pubkey and peer pubkey must **both differ** from every
   previously used generation. `wg pubkey < <(grep PrivateKey conf | awk '{print $3}')`
   derives and compares.
3. Graft the runbook additions onto the fresh conf: `MTU = 1280`, `Table = off`, and
   the full PostUp/PreDown block with the **new** endpoint IP in the pin route.
4. Ritual: dead man's switch → `wg-quick down <OLD>` → `wg-quick up <NEW>` →
   data-gate (`ping 10.2.0.1`) → `curl https://api.ipify.org` (expect the new exit)
   → second-terminal SSH check → down/up rotation once → then enable, if desired.
5. Update any rotation scripts (vpn-up/vpn-down) with the new endpoint pin values.
6. Stash the new conf to the secrets orbit (see Part IV).

### Lockout recovery (when rules are violated anyway)

- Panel reboot heals a bare `wg-quick up` mistake (up is not boot-persistent).
- `systemctl enable`d wg units **re-arm at boot** — boot the box into recovery/rescue
  or use the provider console and `systemctl disable wg-quick@<IFACE>` on the mounted
  disk.
- Rescue via console: `wg-quick down <IFACE>` restores native routing.

### Permanent-cloak operational notes

- Container egress (model APIs, Telegram, Drive uploads) exits via the VPN; expect
  exit-region RTT added to everything (observed ~550 ms SG→SE).
- Host DNS resolver route (DHCP-pinned) usually bypasses the tunnel — DNS leaks native
  by default; acceptable for this use, noted for completeness.
- First `docker compose build` after cloak engagement pulls images through the exit.

---

## Part IV — Secret handling

- WG confs contain private keys: **never** in chat, repo, or plain backups. Vault:
  `env/wg<IFACE>.conf.secrets` (chmod 600, gitignored) → Proton Drive via
  `filesystem upload -f create-new-revision` into the same folder as the secrets
  stash. Keys that transit chat get rotated, full stop.
- Restore chain priority: state archive (irreplaceable: ledgers, journals, agent DBs)
  → secrets stash (.env, gateway token) → config (regenerable). Config is never
  precious; memory always is.

---

## Part V — Upstream fixes owed to the repo

1. Makefile: proton-drive flag dialects (download `-f remove -d merge`;
   upload `-f replace` / `create-new-revision`) — no `-c` on CLI ≥ 0.9.
2. `OPENCLAW_REPAIR_VERSION` should default from `.env`'s `OPENCLAW_VERSION`,
   never a frozen constant (too-old doctor refuses the patient).
3. `make restore` must detect/quarantine platform-invalid topology files in the
   archive (any `docker-compose*.yml` beyond the generated one).
4. Rebuild inspection should assert **merged** compose config (`docker compose config`),
   not just grep files — file-level checks miss override shadowing.
5. Warn or hard-pin `OPENCLAW_VERSION=latest` at generation time.
6. Generator default `VOL_UID`/`VOL_GID` from the platform uid, not Mac constants.
7. Compose `command:` override for current OpenClaw builds if the default entrypoint
   service-mode gate misfires (observed once; verify against current build before
   adopting).
8. Docs: WG endpoint-pin rule beside the rotation machinery (PR #15 inherits exactly
   the self-encapsulation risk when scripts rotate exits without updating the pin).

---

## Standing orders (short form)

- Firewall first. Dead man's switch always. `Table = off` always. Pin the endpoint.
- Quarantine compose overrides after every restore.
- Verify data, then engage routes. Unverified does not proceed.
- Healthcheck by hand; ask the judge to recollect.
- Canonize offsite state before celebrating.
- The ledger is truth. File defects loudly, including against the infrastructure.
