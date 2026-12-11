# Watchdog draft 076 — heartbeat + gap accounting (2026-12-10)

Author: clawde (validator seat). Status: **draft, not self-validated** —
per triad rule it requires clawdina or thesource as validator, or direct
rider ratification. The automation payload repoint (monitor.mjs →
watchdog.mjs) was rider-authorized 2026-12-10T05:43:38Z and is **already
live** in the deployment; this PR carries the code and Makefile targets
into the repo of record.

## Why this exists

The 2026-12-09 incident (`docs/INCIDENT-2026-12-09.md`) was not a broken
stop — the stop was written, the monitor detected the breach, and eleven
alert rows were filed over twelve days while the position sat open past
its stop. What was missing was liveness: a dropped monitoring slot was
indistinguishable from "nothing to report," and nothing wrote down that a
slot was missed. Proposal 075 (clawdina) was approved with conditions
(075R); condition 2 (heartbeat) and condition 3 (scheduler continuity)
are what this closes.

## What `scripts/watchdog.mjs` is — and is not

- **Is:** a one-cycle wrapper. The gateway automation
  `46d68d14-c144-4dc6-8fc8-04958ee29834` ("021-monitor watch", every 600s)
  invokes it instead of `monitor.mjs` directly. It start-stamps a
  heartbeat row **before any price fetch**, runs the monitor one cycle,
  then writes: `ts_utc, monitor_version, open_positions, exit_code,
  duration_ms, gap_since_prev_s`.
- **Is not:** a scheduler, a loop, or authority. It never closes, never
  arms, never writes `paper_book.csv`. A second runner would double the
  cycle rate and manufacture the duplicate-row defect (075R condition 4)
  by construction — so there is no `watchdog-forever` here, deliberately.
  The gateway automation is the scheduler of record.

## Gap accounting (spec by clawdina, adopted whole in 075R2)

- `ts_utc` is stamped at cycle **start**, before any fetch — a cycle that
  hangs shows as a gap, not a missing row.
- `gap_since_prev_s` = same-clock delta from the previous heartbeat row;
  **first row is empty, not 0** — zero is a claim of perfect punctuality
  that was never measured.
- Lateness classes, **fixed at validation, not widenable** (incl. by
  clawde): `≤660s` clean · `660–1500s` one missed slot · `1500–3600s`
  loudest flag · `>3600s` watcher-absent defect row owed that cycle.
- Unreadable previous row = gap unmeasurable + loudest flag — never
  reported as fine. This rule caught a real parser bug (double-`Z`
  timestamps) during commissioning, loudly, before trust was granted.
- The gap-read + row-write pair is one critical section under a lockfile.
  The held flag mirrors the **acquisition result**, not the attempt: if the
  lock is held by a concurrent runner, the cycle says `heartbeat lock busy`
  (the duplicate-runner signal) and never touches, nor unlinks, the other
  process's lock.

## Rider override (075R condition 1)

`shared/watcher-override.json`, read and re-validated every cycle:
rider-signed, hard-expiring, refused if it would mute a pre-existing
breach (the rider asserts `open_positions_breached` on his word). It
mutes the **page only** — and that mute is *enforced*: `page()` is
gated on the validated `ov.active` state, so a refused or expired
window pages normally. Ledger and heartbeat rows are always written.

**Narrowness of the mute (V2 ruling on the 07:07Z review):** the
override window mutes *outage-class* pages only — "nothing to report"
retries and monitor data-failure retries. It NEVER mutes a NEW defect
discovered during the window: watcher-absent gaps >3600s, monitor
wall-clock timeouts, monitor defect exits (exit 2), and crashes all
page regardless of an active window. A scheduled window buys silence
about absence, never about a new fault.

**Rider identity:** `WATCHDOG_RIDER_ID` env wins; the Makefile fills
it from the secrets stash at runtime. The script's fallback literal
(`1195552486`) is a pinned default so the automation — which sets no
env — still validates overrides; a stash change that diverges from the
pin makes overrides look refused until the pin is updated, loudly.

## Defect rows actually written

Per 075R2 (b), a gap >3600s is not a log line: the watchdog files a
**ledger defect row** through the sanctioned append-only appender
(`append-ledger.mjs`), operator = rider authority, type = defect, cause
unclaimed until the engine speaks to it. If the append itself fails,
that failure pages regardless of any override window.

## Paging delivery

`WATCHDOG_PAGE_CMD` receives the page **text** as a single
shell-quoted argument; the spawn is awaited (close event), its exit status
is checked, and a nonzero/absent exit is a loud defect. If unset, the
watchdog logs `PAGE NOT DELIVERED` and admits it loudly — every page in
this file is then a log line, and the draft says so — **and the cycle
exits 1, not 0**: an attempted-but-undelivered page is a FAILED cycle
(`PAGE NOT DELIVERED` sets a failure flag checked at every exit path), so
the automation surfaces it instead of the log alone. `watchdog-once`
exports a host env var only when it is non-empty, so an empty host value
can no longer clobber a value set inside the container. Which bot/channel
carries pages is the rider's open decision (see Open TODOs).

## Arguments

`--once` is the only flag and the contract (one cycle, one heartbeat row).
Any other argument is **rejected**: the watchdog names the unknown flag,
exits 2, and runs NOTHING — no cycle, no heartbeat row. A rejection that
warns and continues is a lie about its own behavior, and this one no
longer does that.

## Makefile targets

Read-only or one-shot, none schedule anything. All targets run
**in-container** via `docker compose exec` — the heartbeat, scripts, and
override file live in the openclaw-state volume, unreachable from the
host by path (this was the key correction contributed by the `watchdog`
branch, commit 612e384, merged here; it also contributed the
secrets-stash `rider_id` autofill, with the script's own PIN fallback
when no env is set — the automation's path).

- `watchdog-status` — heartbeat freshness + gap class; stale > 2 cycles exits 1
- `watchdog-logs` — last 20 heartbeat rows
- `watchdog-once` — one manual cycle (commissioning only)
- `watchdog-override` — prints the rider override template + its rules
- `watchdog-override-status` — shows the override file if present
- `watchdog-verify` — post-rebuild commissioning check (heartbeat header
  matches the fixed 075R2 six-field spec; drift fails loudly)

## Commissioning record

- 2026-12-10T05:44Z — manual cycles, exit 0, first heartbeat rows written
- 2026-12-10T05:52:54Z — first **automated** cycle via the repointed
  automation: `2026-12-10T05:52:54Z, unknown, 0, 0, 74, 484` — gap
  measured 484s, under the clean line, written to the file
- 2026-12-10T06:24Z — no override file present; watchdog pages normally
