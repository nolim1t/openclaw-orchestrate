#!/usr/bin/env node
// ---------------------------------------------------------------------------
// WATCHDOG — one-cycle wrapper. LIVE 2026-12-10T05:50Z by rider's word
// ("Yes gap account is good. It should go live", Telegram 05:43:38Z).
// Ruled by clawde 075R2; gap spec by clawdina adopted in full (handoff 6.1-6.5).
//
// ROLE, exactly: the gateway automation 46d68d14… ("021-monitor watch", every
// 600s) invokes THIS file instead of monitor.mjs directly. This wrapper runs
// the monitor ONE cycle, then writes a HEARTBEAT row with gap accounting.
// It never loops (the automation is the scheduler of record — a second runner
// would double the cycle rate; 075R condition 4), never closes, never arms,
// never writes paper_book.csv. Monitor's own rule is untouched: alert and
// file, never fire. Closing an already-breached stop is done only by the two
// named actors in 075R: clawde under rider standing instruction, or the rider.
//
// HEARTBEAT SPEC (clawdina, adopted 075R2):
//   ts_utc              cycle START, before any fetch/book read
//   monitor_version     from the monitor itself
//   open_positions      integer read from the book
//   exit_code           the monitor's own, written on ALL paths including throw
//   duration_ms         real cycle cost — a hung fetch shows as a number
//   gap_since_prev_s    same-clock delta from previous heartbeat row;
//                       first row = EMPTY (not 0 — zero is a claim never made)
//
// LATENESS CLASSES (thresholds FIXED at 075R2 — not widenable, incl. by clawde):
//   gap <=  660 s : clean
//   660 < gap <= 1500 s : one missed slot — row written, no alert alone
//   1500 < gap <= 3600 s : loudest monitor flag for that cycle
//   gap > 3600 s : watcher absent 1h+ — its own ledger defect row, this cycle
//
// OVERRIDES (075R condition 1, rider 05:07Z): watcher-override.json mutes the
// PAGE only, never a ledger write; rider-signed, hard-expiring, refused if it
// would mute a pre-existing breach (rider asserts open_positions_breached).
// ---------------------------------------------------------------------------
import { readFileSync, writeFileSync, existsSync, appendFileSync, openSync, closeSync, unlinkSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { spawn } from 'node:child_process';

const HERE = dirname(fileURLToPath(import.meta.url));
const SCRIPTS = HERE;
const SHARED = join(SCRIPTS, '..');
const MONITOR = join(SCRIPTS, 'monitor.mjs');
const HEARTBEAT_PATH = process.env.WATCHDOG_HEARTBEAT || join(SHARED, 'watchdog-heartbeat.csv');
const OVERRIDE_PATH = process.env.WATCHDOG_OVERRIDE || join(SHARED, 'watcher-override.json');
const PAGE_CMD = process.env.WATCHDOG_PAGE_CMD || '';
const MAX_RUNTIME_MS = Math.max(30, Number(process.env.WATCHDOG_MAX_RUNTIME || 120)) * 1000;
// Rider identity (finding 4): env wins — the Makefile passes this from the
// secrets stash at runtime. The literal is a pinned FALLBACK so the automation
// (which sets no env) still validates overrides. The doc no longer claims
// "no hardcoded id"; it states this fallback exactly.
const RIDER_ID = process.env.WATCHDOG_RIDER_ID || '1195552486';
const T0 = Date.now(); // cycle start, shared by main AND the throw path (finding 6)

const WATCHDOG_VERSION = '076-watchdog/2';
const HB_HEAD = 'ts_utc,monitor_version,open_positions,exit_code,duration_ms,gap_since_prev_s';
// FIXED at 075R2 validation. Do not widen without a new proposal.
const GAP_CLEAN = 660, GAP_MISSED = 1500, GAP_ABSENT = 3600; // fixed 075R2 — duplicated in the Makefile watchdog-status snippet; keep both in lockstep

const log = (l) => console.log(`[${WATCHDOG_VERSION}] ${l}`);
const err = (l) => console.error(`[${WATCHDOG_VERSION}] ${l}`);
const shq = (s) => `'` + String(s).replace(/'/g, `'\\''`) + `'`; // single-quote shell escape

// --- heartbeat (append-only; start-stamped; self-declaring lateness) --------
function hbInit() { if (!existsSync(HEARTBEAT_PATH)) writeFileSync(HEARTBEAT_PATH, HB_HEAD + '\n'); }

function hbGapSincePrev(startMs) {
  // same-clock only: both ts from process-clock writes in this same file.
  // unparseable/missing previous row => unmeasurable, reported as such.
  if (!existsSync(HEARTBEAT_PATH)) return { v: null, unmeasurable: true };
  // clawdina 2026-12-10T09:10Z finding (rider-flagged 2026-12-11T03:19Z):
  // the header row is the only guaranteed content of the file — a heartbeat
  // that reads clean and fresh forever with nothing behind it is the silent
  // failure of the whole instrument. Treat header-only (or any unreadable
  // state) as UNMEASURABLE, so the first real row is the first measurable
  // one and never silently passes as healthy.
  let prev;
  try {
    const lines = readFileSync(HEARTBEAT_PATH, 'utf8').trim().split('\n');
    if (lines.length === 0 || lines.every((l) => l.trim() === '' || l.startsWith(HB_HEAD.split(',')[0])))
      return { v: null, unmeasurable: true };
    const last = lines[lines.length - 1].split(',');
    const tsRaw = last[0] && last[0] !== HB_HEAD.split(',')[0] ? last[0] : null;
    if (!tsRaw) return { v: null, unmeasurable: true };
    prev = Date.parse(/[zZ]$/.test(tsRaw) ? tsRaw : tsRaw + 'Z');
    if (Number.isNaN(prev)) return { v: null, unmeasurable: true };
  } catch { return { v: null, unmeasurable: true }; }
  return { v: Math.floor((startMs - prev) / 1000), unmeasurable: false };
}

async function hbWrite(startMs, ver, openPos, exitCode, durationMs, gap) {
  const ts = new Date(startMs).toISOString().replace(/\.\d{3}Z$/, 'Z');
  // finding 5: sanitize cells — no comma/newline can ever shift a column
  const cells = [ts, ver, openPos, exitCode, durationMs, gap === null || gap === undefined ? '' : gap]
    .map((c) => String(c).replace(/[,\r\n]/g, ' '));
  const line = cells.join(',') + '\n';
  // R5 fix (clawdina 07:21Z): when called INSIDE hbCriticalSection the lock
  // is already held — re-acquiring would report our own process as a
  // concurrent cycle, and our earlier V3 did exactly that (the lock "busy"
  // lines and paired near-0s rows were self-inflicted, not overlap). The
  // write is one appendFileSync (O_APPEND, no mid-row interleave).
  if (hbLockHeld) { appendFileSync(HEARTBEAT_PATH, line); return; }
  const held = hbAcquireLock(HEARTBEAT_PATH + '.lock');
  try { appendFileSync(HEARTBEAT_PATH, line); } finally { hbReleaseLock(HEARTBEAT_PATH + '.lock', held); }
}

let hbLockHeld = false;

function hbAcquireLock(lock) {
  try { openSync(lock, 'wx'); return true; } catch {}
  try { const st = statSync(lock); if (Date.now() - st.mtimeMs > 600000) { unlinkSync(lock); err('heartbeat lock was STALE (crashed holder) — removed'); } } catch {}
  try { openSync(lock, 'wx'); return true; } catch { err('heartbeat lock busy — concurrent cycle detected (duplicate-runner signal; see the next gap column)'); return false; }
}
function hbReleaseLock(lock, held) { if (held) { try { unlinkSync(lock); } catch {} } }

// finding 5 (V3): the lock must cover the READ too. Callers wrap the
// gap-read + row-write pair in this; overlap then serializes the whole
// critical section instead of both reading the same last line.
async function hbCriticalSection(fn) {
  const lock = HEARTBEAT_PATH + '.lock';
  if (hbLockHeld) return fn(); // nested — outer section already serializes us
  const held = hbAcquireLock(lock);
  // N1 fix (clawdina 08:20Z): V4 set the flag UNCONDITIONALLY — on a real
  // concurrent runner (acquire failed) the body then ran UNSERIALIZED and the
  // other process's lock was left behind. The flag must mirror the
  // acquisition result, not the attempt. Same class as R5 one layer down:
  // trusting a flag instead of the fact.
  hbLockHeld = held;
  try { return await fn(); } finally { hbLockHeld = false; hbReleaseLock(lock, held); }
}

// --- paging ------------------------------------------------------------------
// N2 fix (clawdina 08:20Z + 08:35Z follow-up): V4 logged-and-returned — an
// undelivered page was invisible to the cycle exit. V5 then fixed the unset
// branch but left the spawn branch lying: the handlers set pageFailed on
// close/error, i.e. AFTER page() returned and the exit was computed —
// "the spawn is awaited (close event)" was prose the code didn't keep.
// page() now returns a promise resolved on close/error, and every caller
// awaits it before computing the exit.
let pageFailed = false;
// clawdina 2026-12-10T10:25Z finding (rider-flagged 2026-12-11T03:19Z):
// the await had no timeout. A hung pager stalls the cycle — and on the
// crash path the throw row lands but process.exit(2) sits after the await,
// so the loudest message in the file is the one that could hang. Race the
// pager against a short timer, proceed on timeout, set pageFailed so the
// exit still tells the truth.
const PAGE_TIMEOUT_MS = 10_000;
async function page(text) {
  // finding 1: the text is DELIVERED — appended to the command, shell-quoted.
  // An unset WATCHDOG_PAGE_CMD logs-and-admits loudly (this is the open
  // rider decision — paging bot/channel — recorded in the draft as owed).
  if (!PAGE_CMD) { err(`PAGE NOT DELIVERED (no WATCHDOG_PAGE_CMD set — log only): ${text}`); pageFailed = true; return; }
  // finding 1 (V3): spawn is awaited via 'close', exit status checked, and a
  // nonzero/absent exit is a loud defect. If the command cannot run at all,
  // the page is logged as NOT DELIVERED — never silently lost.
  try {
    const p = spawn(`${PAGE_CMD} ${shq(text)}`, { shell: true, stdio: ['ignore', 'ignore', 'pipe'] });
    let settled = false;
    await new Promise((resolve) => {
      const t = setTimeout(() => { if (!settled) { settled = true; err(`PAGE NOT DELIVERED (pager timeout ${PAGE_TIMEOUT_MS}ms — hung pager): ${text}`); pageFailed = true; p.kill('SIGKILL'); resolve(); } }, PAGE_TIMEOUT_MS);
      p.on('close', (code, sig) => { if (code !== 0) { err(`PAGE COMMAND FAILED (exit ${code ?? 'signal ' + sig}) — page text was: ${text}`); pageFailed = true; } resolve(); });
      p.on('error', (e) => { err(`PAGE NOT DELIVERED (spawn error: ${e && e.message}) — page text was: ${text}`); pageFailed = true; resolve(); });
      const done = () => { settled = true; clearTimeout(t); };
      p.on('close', () => done());
      p.on('error', () => done());
    });
  } catch (e) { err(`PAGE NOT DELIVERED (${e && e.message}) — page text was: ${text}`); pageFailed = true; }
}

// --- rider outage override (075R condition 1) --------------------------------
function readOverride(nowMs) {
  if (!existsSync(OVERRIDE_PATH)) return null;
  let raw; try { raw = readFileSync(OVERRIDE_PATH, 'utf8'); } catch { return { bad: 'unreadable' }; }
  try {
    const o = JSON.parse(raw);
    for (const k of ['rider_id', 'declared_at', 'window_start', 'window_end', 'reason', 'open_positions_breached'])
      if (!(k in o)) return { bad: `missing field ${k}` };
    if (String(o.rider_id) !== RIDER_ID) return { bad: `rider_id ${o.rider_id} is not the rider (expected ${RIDER_ID})` };
    const s = Date.parse(o.window_start), e = Date.parse(o.window_end);
    if (Number.isNaN(s) || Number.isNaN(e) || e <= s) return { bad: 'bad window' };
    if (nowMs < s) return null;
    if (nowMs >= e) return { expired: true, o };
    if (o.open_positions_breached === true) return { bad: 'window opened with a known breach — refused' };
    return { active: true, o };
  } catch { return { bad: 'malformed JSON' }; }
}

// --- one monitor cycle ---------------------------------------------------------
function runMonitor() {
  return new Promise((resolve) => {
    // R2 fix (clawdina 07:21Z): --quiet suppresses the cycle-header line that
    // carries the version token, so monitor_version read 'unknown' forever.
    // Drop --quiet: the extra output is cheap; a versionless heartbeat is a
    // broken instrument.
    const p = spawn(process.execPath, [MONITOR], { cwd: SCRIPTS, stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', killed = false;
    const t = setTimeout(() => { killed = true; p.kill('SIGKILL'); }, MAX_RUNTIME_MS);
    p.stdout.on('data', (d) => { out += d; });
    p.stderr.on('data', (d) => { out += d; });
    p.on('close', (code) => { clearTimeout(t); resolve({ code: code ?? -1, killed, out }); });
  });
}

// R1 fix (clawdina 07:21Z): the naive /,open,/ regex matches nothing in a
// status-last CSV, and would have counted suffixed correction rows anyway.
// This mirrors the monitor's own reader exactly — parse the header, find
// the status column by NAME, drop terminal rows, drop suffixed correction
// rows, drop parent rows whose close-children exist. The heartbeat must
// agree with the engine that actually watches the book.
const countOpenPositions = () => {
  try {
    const t = readFileSync(join(SHARED, 'paper_book.csv'), 'utf8');
    const lines = t.trim().split('\n');
    if (lines.length < 2) return 0;
    const hdr = lines[0].split(',').map((h) => h.trim());
    const si = hdr.indexOf('status');
    const ii = hdr.indexOf('position_id');
    if (si < 0 || ii < 0) return -1; // header drift — unmeasurable, never 0
    const TERMINAL = new Set(['closed', 'void', 'voided', 'voided-not-filled']);
    const SUFFIXES = ['-close', '-void', '-void2', '-void3', '-fix', '-fix2', '-fix3', '-correction', '-close2', '-retire'];
    const rows = lines.slice(1).map((l) => l.split(','));
    const ids = new Set(rows.map((r) => (r[ii] || '').trim()));
    return rows.filter((r) => {
      const id = (r[ii] || '').trim();
      if (TERMINAL.has((r[si] || '').trim().toLowerCase())) return false;
      if (SUFFIXES.some((s) => id.endsWith(s))) return false;
      for (const o of ids) if (o !== id && o.startsWith(id + '-')) return false;
      return true;
    }).length;
  } catch { return -1; }
};

// --- main -----------------------------------------------------------------------
// R6 fix (clawdina 07:21Z): --once is a real, parsed, documented contract
// (the Makefile passes it) — not a stray ignored argument. Every invocation
// is one cycle either way; --once is explicit and honored; anything else
// with --forever-style intent is rejected loudly rather than silently
// misread.
const WARGV = process.argv.slice(2);
if (WARGV.includes('--once')) { /* one cycle — this is the contract */ }
else if (WARGV.length > 0) {
  // R6 fix (clawdina 08:20Z): V4 *warned and continued* while calling it a
  // rejection. A rejection must reject: exit 2, no cycle, no heartbeat row.
  err(`unknown argument(s): ${WARGV.join(' ')} — --once is the only flag; the automation needs none (one cycle is the script's nature)`);
  process.exit(2);
}

async function main() {
  const startMs = T0;
  hbInit();
  const ov = readOverride(startMs);
  if (ov && ov.bad) err(`override REFUSED — ${ov.bad}; treated as ABSENT`);
  if (ov && ov.expired) err(`override EXPIRED at ${ov.o.window_end} — muting OFF; rider must remove the file`);
  // P3 fix: ov.active is now CONSUMED — page() is gated on it. An active,
  // valid, unexpired window mutes the PAGE (never ledger writes, never
  // heartbeat rows). Refused/expired/absent windows page normally.
  if (ov && ov.active) err(`override ACTIVE (${ov.o.window_start}→${ov.o.window_end}) — OUTAGE pages muted; ledger + heartbeat still written; rider owns unwatched risk`);
  const outageMuted = Boolean(ov && ov.active); // finding 7: outage mute is NARROW

  // finding 5 (V3): gap-read + row-write are ONE critical section under the
  // heartbeat lock, so overlapping cycles serialize instead of both reading
  // the same last line.
  let r, gap, openPos;
  const result = await hbCriticalSection(async () => {
    gap = hbGapSincePrev(startMs); // measured BEFORE this row exists
    r = await runMonitor();
    const exitCode = r.killed ? 'timeout' : String(r.code);
    const ver = (r.out.match(/\[([^\]]*mon[^\]]*)\]/) || [])[1] || 'unknown';
    openPos = countOpenPositions();
    await hbWrite(startMs, ver, openPos, exitCode, String(Date.now() - startMs), gap.unmeasurable ? null : gap.v);
  });
  // R5 fix (clawdina 07:21Z): the second hbWrite below was a pure repeat of
  // the row just written inside the critical section — every cycle since
  // 07:14Z produced TWO rows. Deleted. `r` and `gap` are set above.

  // lateness classes — FIXED at 075R2
  const g = gap.unmeasurable ? null : gap.v;
  // R3 fix (clawdina 07:21Z) — THE highest-consequence gap: the monitor
  // prints TRIAD-ALERT when a stop or target crosses, and the watchdog
  // relayed it nowhere. page() was never handed the one message that says
  // a stop was breached. An alert in monitor output now pages REGARDLESS
  // of any override window (same defect class as gaps/crashes).
  const alerts = (r.out.match(/TRIAD-ALERT[^\n]*/g) || []);
  if (alerts.length > 0) {
    for (const a of alerts) err(`RELAY: ${a}`);
    await page(`WATCHDOG — ${alerts.length} TRIAD-ALERT(s) this cycle:\n${alerts.join('\n')}\n— relay to triad room; no close authority.`);
  }
  if (g === null) err('gap UNMEASURABLE — previous heartbeat row unparseable; loudest flag, never "fine"');
  // finding 2: 660 < gap <= 1500 is explicitly classified, not silently clean
  if (g !== null && g > GAP_CLEAN && g <= GAP_MISSED) err(`gap ${g}s — ONE MISSED SLOT (660 < gap <= 1500): row written, no alert alone`);
  if (g !== null && g > GAP_ABSENT) {
  // finding 3 (V3): defect row built as a REAL JSON object (JSON.stringify —
  // no hand-built text, no interpolation breakage), and the "filed" page is
  // INSIDE the success path — it cannot fire when the append threw.
  // Authorship is honest: agent = watchdog (a machine, not a seat); the row
  // claims no validator. The ledger records an automatic finding, not a
  // council act — no seat validates it, and none is claimed to.
  err(`gap ${g}s > 3600s — WATCHER ABSENT 1h+. Filing ledger defect row now.`);
  const row = {
    proposal_id: `auto-${startMs}`,
    timestamp_utc: new Date(startMs).toISOString().replace(/\.\d{3}Z$/, 'Z'),
    agent: 'watchdog',
    market: 'watchdog gap defect (075R2 duty b)',
    venue_symbol: 'internal:monitor',
    side: 'n/a', entry: '0', stop: '0', target_1: '0', target_2: '0',
    size_shares: '0', size_usd: '0', max_loss_usd: '0', max_reward_usd: '0',
    confidence_pct: 'n/a (defect row)', timeframe: 'n/a',
    thesis: `gap_since_prev_s ${g}s exceeds 3600s — watcher absent 1h+; own defect row per 075R2 (b)`,
    invalidations: 'n/a', status: 'defect',
    validator: 'n/a (automatic row — no seat validated this)',
    note: 'filed automatically by watchdog.mjs; cause unclaimed until the engine speaks to it',
    supersedes: '',
  };
  const tmp = join(SHARED, `defect-${startMs}.json`);
  try {
    writeFileSync(tmp, JSON.stringify([row]));
    const { execFileSync } = await import('node:child_process');
    execFileSync(process.execPath, [join(SCRIPTS, 'append-ledger.mjs'), '--target', join(SHARED, 'ledger.csv'), tmp], { stdio: 'inherit' });
    unlinkSync(tmp);
    log('ledger defect row filed');
    await page(`WATCHDOG: absent ${g}s — defect row filed.`);
  } catch (e) {
    err(`DEFECT ROW FAILED TO FILE: ${e && e.message} — this error is itself a defect; page regardless of mute`);
    await page(`WATCHDOG: gap ${g}s AND defect row failed to file: ${e && e.message}`);
  }
  }
  if (g !== null && g > GAP_MISSED && g <= GAP_ABSENT) err(`gap ${g}s — 2-6 missed slots: loudest flag this cycle`);

  // findings 1+7: every defect-class page fires REGARDLESS of outage mute —
  // a scheduled window silences the "nothing to report" page, never a NEW defect.
  // N2: pageFailed is checked at EVERY exit below — an undelivered page
  // turns "clean" into a FAILED cycle (exit 1) so the automation reports it.
  const pageExit = () => (pageFailed ? 1 : 0);
  if (r.killed) { err(`monitor timed out at ${MAX_RUNTIME_MS}ms`); await page(`WATCHDOG: monitor wall-clock exceeded; investigate.`); return 1; }
  if (r.code === 0) { log(`clean — exit 0, ${openPos} open position(s)`); return pageExit(); }
  if (r.code === 1 || r.code === 3) { err(`monitor exit ${r.code} (data/config) — automation retries next slot`); if (!outageMuted) await page(`WATCHDOG: monitor exit ${r.code}; retry next cycle.`); return pageExit(); }
  // exit 2 = defect in the monitor: HALT AND PAGE (exit-78 doctrine). The next
  // automation slot still fires; the PAGE is the halt, not the crash-loop.
  err(`monitor exit ${r.code} — DEFECT. Paging rider; book unwatched until a human looks.`);
  await page(`WATCHDOG: monitor exited ${r.code} (defect). Investigate monitor.mjs — book unwatched meanwhile.`);
  return pageExit();
}

main().then((c) => process.exit(c)).catch(async (e) => {
  // exit_code written on the THROW path too — spec 6.5: a run that stamped and
  // died must still leave its number behind. Finding 6: stamp T0 (cycle
  // start), NOT the crash time — the next cycle measures its gap from the
  // START, so the hang that caused the throw shows up in the gap, not erased.
  // duration_ms carries the elapsed span at crash time (what we know), and
  // exit_code 'throw' distinguishes it from a monitor 'timeout'. gap column
  // stays EMPTY on the throw path (never measured) — the NEXT cycle's gap,
  // measured from T0, exposes the hang. Comment and code now agree.
  try { hbInit(); await hbCriticalSection(async () => { await hbWrite(T0, 'unknown', -1, 'throw', String(Date.now() - T0), null); }); } catch {}
  err(`CRASH: ${e && e.stack ? e.stack : e}`);
  // finding 7 (V3): the crash page is defect-class — fires REGARDLESS of an
  // active override window. A scheduled outage never silences a new fault.
  await page(`WATCHDOG CRASHED: ${e && e.message}. Book unwatched until a human looks.`);
  process.exit(2);
});
