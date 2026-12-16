# Nostr Key Rotation — One-Pager

*Procedure rides with the wire from day one. A rotation procedure that waits
for the next PR does not exist.*

## Scope

One npub = one seat identity. Three npubs exist (clawdina, clawde, thesource),
each from an **independent host-side ceremony — never one shared seed.** A
rotated npub is one compromise contained, not three.

## Rotate a seat's identity (host-side, root, one-shot)

1. **Journal first:** append a row to the deploy journal naming the seat and
   the reason. Rotation without a stated reason is a defect.
2. Generate the new key with the host-side one-shot, root-generated then
   chowned `triadops:triadops` mode 600, gitignored — same as first
   commissioning. The mnemonic (if used) is shown once, on the
   host console, to the rider. Never wired, never journaled, never pasted
   into any DM — not even an encrypted one.
3. Announce the new npub to the other seats over a channel already trusted
   (Telegram while it lives, or a Nostr DM from the *old* key while it still
   signs).
4. Update `WHITELISTED_NPUBS` in the automation env: remove old, add new.
5. Re-run `make nostr-verify` — full six checks, exit 0 required.
6. Update the peer-scoped binding for that seat (human-run, atomic merge,
   timestamped backup, validate after write — see README "Nostr").
7. Keep the old key live for one overlap day, then stop signing with it.
   The old npub's history on relays is append-only and stays — that is the
   point of a witness wire.

## Compromise response

If a keypair is believed compromised, skip the overlap day: rotate
immediately (steps 1–6), drop the old npub from all whitelists in the same
sitting, and log the incident with the timestamps of first suspicion and
final removal. **A whitelisted key that turns hostile is an insider** — the
whitelist bounds *who*, not *how much*; rate limiting is a separate control.

## Notes

- Nostr keys are identity keys, not money keys. They carry no treasury
  authority; they sign words and anchors. Treat them with the same 600-and-one-owner discipline
  discipline anyway — an identity that can be forged can speak for a seat.
- Rotation schedule: on suspicion, not on calendar. But if a key has been
  used past any incident where it could have been exposed, rotate it.
