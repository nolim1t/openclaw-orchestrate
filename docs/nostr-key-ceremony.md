# Nostr Key Ceremony — Host-Side, One-Shot, Per Seat

*Three npubs, three independent ceremonies, never a shared seed. One seed
means one compromise owns all three identities — the blast radius of a
moment's convenience is the whole pack.*

## Who does what

- **The rider (host console, root):** generates, sees, seals. Only human
  hands touch key material. The generator runs as root; the finished file
  is chowned to the runtime user (`triadops`) so the gateway can read it
  to sign — mode 600, one owner, never world-readable.
- **The seats (agents):** witness only. They see the npub (public), verify
  the fingerprint at binding time, and sign the journal row. **They never
  hold, generate, transmit, or back up key material — not even "briefly",
  not even "encrypted".** Context windows are copyable, greppable, and
  preserved into compaction summaries.

## Toolkit

[`nak`](https://github.com/nostrability/nak) is the reference toolkit. On the
host:

```sh
go install github.com/nostrability/nak@latest   # or download the release binary
nak key generate   # prints a hex private key on stdout
```

Everything below is also wrapped as `make nostr-key-init` (refuses to
overwrite an existing identity; refuses if the basename isn't gitignored;
root-only; `umask 077`).

## The ceremony, per seat

1. **Journal first.** Append a row naming the seat and the ceremony date.
   An unexplained key on the host is a defect.
2. **Generate** (root, on the host):
   ```sh
   mkdir -p /opt/triad/state/nostr && chmod 700 /opt/triad/state/nostr
   umask 077
   nak key generate > /opt/triad/state/nostr/nostr-key-<seat>
   chown triadops:triadops /opt/triad/state/nostr/nostr-key-<seat>
   chmod 600 /opt/triad/state/nostr/nostr-key-<seat>
   ```

   The gateway containers run as `triadops`, not root — root:600 would be
   **unreadable by the very process that signs with it**. Ownership goes to
   the runtime user; mode stays 600; no one else on the host can read it.
   One file per seat, one ceremony per file. Never reuse a seed across
   seats.
3. **Read the npub** (public, safe to share with the triad; run as
   `triadops` or copy with `sudo -u` — never paste the private half):
   ```sh
   nak key convert < /opt/triad/state/nostr/nostr-key-<seat> | grep npub
   ```
4. **Whitelist.** Add the npub to `WHITELISTED_NPUBS` in the automation
   env. Each seat's list is the other two seats plus the rider.
5. **Verify.** `make nostr-verify` — all six checks green, exit 0.
6. **Bind** (human-run only): peer-scoped binding for that seat's npub,
   atomic parse-merge into `openclaw.json`, timestamped backup, validate
   after write, fingerprint verified at binding time.
7. **Journal last.** The row records: ceremony happened, seat, date,
   keyfile path, fingerprint (hash of the file — never the contents),
   witnesses. Not the material. Not the npub's private half. Not ever
   a mnemonic.

## If a mnemonic is used

A BIP-39 seed phrase (with NIP-06 derivation) is the **master secret** — it
outranks every key derived from it and its compromise is total and
permanent.

- Generated **host-side**, shown **once**, on the **host console**, to the
  **rider**. Never echoed into chat, never journaled, never pasted into a
  DM — not even an encrypted NIP-17 one.
- **No backup path runs through a seat.** If the words must cross a wire to
  reach the rider, that is a rider-decides Tier C moment done by the rider's
  own hand.
- The default shape for this pack is plain `nak key generate` (no
  mnemonic) precisely because a raw hex key has no seed phrase to protect.
  **Prefer no mnemonic unless there is a reason to have one.**

## Hard rules, restated once

| Never | Why |
|---|---|
| Generate in an agent context | Compaction preserves stray strings; a key that touched a window is compromised forever |
| Overwrite an existing keyfile | Identities rotate (`docs/nostr-rotation.md`), they don't regenerate in place |
| Store the material in `.env` / `.env.example` | Env carries the *path*; the file holds the *material* |
| Commit the keyfile | Gitignore from day one; `nostr-key-init` refuses otherwise |
| Paste the words anywhere | No backup path runs through a seat |

## Verify after the ceremony

`make nostr-verify` must exit 0. It checks: env slots set, keyfile present
and non-empty, perms 600/400 root, gitignored, every npub validates, no
wildcards, relay quorum, and the **resolved** `dmPolicy` (the
pairing-default trap: `allowFrom` without `allowlist` still answers
strangers).
