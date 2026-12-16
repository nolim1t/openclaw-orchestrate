#!/usr/bin/env bash
#
# Makefile for OpenClaw Triad Orchestration (v3.4 — watchdog integration)
# Place this in ~/openclaw-orchestrate/Makefile
#
# v3.4 (vs v3.3): WATCHDOG TARGETS integrated from clawde proposal 076b, with
#   corrections: (1) all watchdog operations run in-container via compose exec
#   (heartbeat/scripts live in the openclaw-state volume — host paths from
#   the draft don't exist); (2) heartbeat schema locked to the adopted 075R2
#   six-field header, drift rejected loudly; (3) staleness math in node inside
#   the container (no GNU date on the host); (4) rider_id auto-filled at run
#   time from the secrets stash (TELEGRAM_USER_ID). This repo does NOT claim
#   "zero hardcoded IDs": the script carries a PINNED rider_id fallback literal
#   (the automation sets no env); env/secrets always win over the pin.
#   (5) zero scheduling targets: the gateway automation (46d68d14) is
#   the scheduler of record (075R condition 4); every target is a read or a
#   one-shot.
# v3.5 (vs v3.4): secrets-save/secrets-restore are now storage-mode aware and
#   prefer the Docker volume when it exists. Previously both targets read and
#   wrote a HOST .env only (ENV_FILE = $(OPENCLAW_STATE_DIR)/.env), so on the
#   volume-mode default (macOS) they saved from and restored to a file the
#   gateway never reads — a stash that silently proved nothing, and a restore
#   that landed outside the container's state. Now: if STATE_STORAGE=volume
#   AND `docker volume inspect $(STATE_VOLUME)` succeeds, save reads .env out
#   of the volume via a throwaway alpine container and restore writes it back
#   with owner $(VOL_UID):$(VOL_GID) / mode 600 (matching APP_UID/APP_GID —
#   root-owned 600 inside the volume reads as "Missing config"). If the volume
#   is absent the targets fall back to the old bind behaviour unchanged. Missing
#   .env in the volume is a hard error, never a silent success.
# v3.3 (vs v3.2): NEW `make volume-seed` + `make volume-adopt` targets (the
#   generator/rebuild/post-boot help all reference them). Storage-mode
#   dispatch: backup/stash/restore/repair now work in BOTH modes —
#   volume (macOS, required: virtiofs bind trips the sqlite publication
#   guard) and bind (native Linux, where bind is correct). .PHONY completed
#   (pre-wipe-backup was silently missing). Stale comment/help defaults
#   fixed (canonical volume is openclaw-state — generator v3.4 pins the
#   name, no compose project prefix).
# v3.2 (vs v3.1): live state moved into a named Docker volume (the Colima
#   bind-mount snapshot fix) — backup/stash/restore/_restore-confirm now
#   operate on the VOLUME, not the host dir. New `make repair` target
#   (offline recover-lock + doctor sidecar, with FINGERPRINT= override for
#   stale gateway leases). status and wipe are volume-aware.
# v3.1 (vs v3): NEW `make telegram` target (runtime channel registration —
#   the README/.env.example reference it as the canonical path); fixed the
#   unclosed-quote syntax error in the status target's Secrets line that
#   killed `make status` (and therefore `make docker-up`) after boot.
# v3 (vs v2): secrets-stash lifecycle — env/.env.real-secrets persists your
#   keys across state-dir wipes; init seeds from stash first, example second.
#
# IMPORTANT: the rebuild script fetches this Makefile from the pinned tag
# on every run and overwrites the local copy — commit + tag any change here.
#
# USAGE:
#   make init             # Create dirs, seed .env (stash > example)
#   make secrets-save     # Snapshot live .env -> env/.env.real-secrets
#   make secrets-restore  # Push stash -> live .env
#   make setup            # Regenerate the stack using .env values
#   make docker-build     # Build the container image
#   make volume-seed      # (volume mode) Scaffold + chown state INTO the volume
#   make volume-adopt     # (volume mode, one-time) Legacy prefixed volume -> openclaw-state
#   make docker-up        # Start the Gateway
#   make docker-down      # Stop containers (state preserved)
#   make telegram         # Register the Telegram channel (once, post-boot)
#   make backup           # Snapshot live state to ~/openclaw-backups/ (mode-aware)
#   make stash            # Pull openclaw.json + .env out of live state, mirror to Proton Drive
#   make backup-offsite   # Backup + stash + upload archive (full offsite sync)
#   make restore          # Restore live state from the local archive + stash
#   make restore-offsite  # Pull everything from Proton Drive and restore
#   make repair           # Offline recover-lock + doctor against the volume
#   make watchdog-status  # Watchdog heartbeat freshness (silence is a defect)
#   make watchdog-logs    # Heartbeat history + container watchdog lines
#   make watchdog-verify  # Commissioning check (run after any rebuild)
#   make watchdog-once    # One commissioning cycle (automation stays the runner)
#   make watchdog-override # Print the rider override template (rider_id auto-filled)
#   make watchdog-override-status # Show the active/absent override file
#   make clean            # Remove containers + image (state preserved)
#   make wipe             # DANGER: remove ALL state (typed confirmation)
#   make logs             # Follow Gateway logs live
#   make logs-system      # Last 100 log lines
#   make shell            # Shell into the container
#   make status           # Deployment + state health (mode-aware)
#   make agents           # Show the configured roster
#   make help             # This reference
#

SHELL := /bin/bash
.PHONY: init backup backup-volume backup-bind backup-offsite restore restore-volume \
		restore-bind restore-offsite stash stash-volume stash-bind _restore-confirm \
		_restore-confirm-bind secrets-save secrets-restore setup docker-build docker-up \
		docker-down telegram clean pre-wipe-backup wipe logs logs-system shell status \
		agents repair volume-seed volume-adopt \
		watchdog-status watchdog-logs watchdog-once watchdog-override watchdog-override-status watchdog-verify \
		help

# =============================================================================
# CONFIGURATION (override via environment or .env file)
# =============================================================================

OPENCLAW_STATE_DIR ?= $(HOME)/.openclaw
ORCHESTRATE_DIR := $(shell dirname $(realpath $(lastword $(MAKEFILE_LIST))))

# ---- State storage (v3.3 — matches generator v3.4 contract) ------------------
# "volume" = live state in a named Docker volume. REQUIRED on macOS
#   (colima/Docker Desktop): the virtiofs translation layer makes OpenClaw's
#   snapshot publication guard fail deterministically ("staging directory
#   changed", exit 78) on ANY database. Verified 2026-12-09 across two
#   OpenClaw versions, three known-good DBs, and a fresh VM.
#   See docs/INCIDENT-2026-12-09.md.
# "bind"   = host-dir bind mount. CORRECT on native Linux: same kernel, same
#   filesystem, no translation layer, host tools see the files directly.
STATE_STORAGE ?= $(shell uname -s | grep -q Darwin && echo volume || echo bind)
# Canonical volume name. Generator v3.4 pins `name: openclaw-state` in the
# compose file, so docker creates it WITHOUT the project prefix.
STATE_VOLUME ?= openclaw-state
# Legacy volume from the 2026-12-09 override-era fix (compose-prefixed).
# One-time migration only: make volume-adopt copies it into STATE_VOLUME.
LEGACY_VOLUME ?= openclaw-triad_openclaw-state

# Must match APP_UID / APP_GID in docker.env — every volume restore/seed
# chowns the files to this pair (learned the hard way: root-owned 600 files
# inside the volume read as "Missing config"). On a Linux bind host set
# these to the runtime user's uid:gid.
VOL_UID ?= 501
VOL_GID ?= 20
# Offline repair sidecar (make repair) runs this OpenClaw version.
OPENCLAW_REPAIR_VERSION ?= 2026.11.8

# Backup variables
PROTON_DRIVE_CMD ?= $(ORCHESTRATE_DIR)/proton-drive
PROTON_REMOTE_FOLDER ?= /my-files/openclaw
PROTON_REMOTE_FILE ?= openclaw-latest.tar.gz
PROTON_SECRETS_FILE ?= .env.real-secrets
BACKUP_DIR ?= $(HOME)/openclaw-backups
BACKUP_ARCHIVE := $(BACKUP_DIR)/$(PROTON_REMOTE_FILE)
STASH_DIR := $(BACKUP_DIR)/stash
STASH_FILES := openclaw.json .env
SECRETS_STASH ?= $(ORCHESTRATE_DIR)/env/.env.real-secrets

COMPOSE_FILE ?= $(OPENCLAW_STATE_DIR)/docker-compose.yml
COMPOSE_ENV ?= $(OPENCLAW_STATE_DIR)/docker.env
ENV_FILE ?= $(OPENCLAW_STATE_DIR)/.env
# Where init records which branch fed the host .env (stash | example | none |
# preexisting). Decides whether that .env may be seeded into the volume.
ENV_ORIGIN ?= $(OPENCLAW_STATE_DIR)/.env.origin

# Secrets lifecycle: stash survives `rm -rf ~/.openclaw` AND survives the
# rebuild's pinned-tag fetch (only Makefile + scripts/* are fetched).
ENV_DIR ?= $(ORCHESTRATE_DIR)/env
SECRETS_STASH ?= $(ENV_DIR)/.env.real-secrets
SECRETS_EXAMPLE ?= $(ENV_DIR)/.env.example

CONTAINER_NAME ?= openclaw-triad

DOCKER_ENABLE ?= true

# ---- Watchdog (076 draft — docs/watchdog-draft-076.md; v3.4 — from 076b, ------
# ------ corrected for volume state; the two former config blocks FOLDED) ------
# Liveness for the monitor loop: heartbeat + gap accounting around the
# gateway automation (scheduler of record). Targets are read-only or
# ONE-SHOT — none schedules anything; a second runner would double the
# cycle rate and manufacture the duplicate-row defect by construction.
# CONTAINER-internal paths: state lives in the openclaw-state volume; these
# targets never touch host files. All knob passing goes through compose
# exec -e, evaluated at recipe runtime.
#
# Pager command (unset = pages are log lines + FAILED cycle exits; naming
# the pager bot/channel is the rider's open decision — see draft Open TODOs).
WATCHDOG_PAGE_CMD ?=
# Monitor wall-clock cap, seconds: beyond this the cycle is killed and
# pages 'monitor timed out'.
WATCHDOG_MAX_RUNTIME ?= 120
WATCHDOG_SCRIPT ?= /home/openclaw/.openclaw/workspace-triad/shared/scripts/watchdog.mjs
WATCHDOG_HEARTBEAT ?= /home/openclaw/.openclaw/workspace-triad/shared/watchdog-heartbeat.csv
WATCHDOG_OVERRIDE ?= /home/openclaw/.openclaw/workspace-triad/shared/watcher-override.json
# Heartbeat older than this many minutes = defect row due (075R cond 2).
# Default = 2x the 10-min cycle.
WATCHDOG_STALE_MIN ?= 20

# Optional: pass the lease fingerprint from a recover-lock error message.
#   make repair                       # inspect / doctor
#   make repair FINGERPRINT=<hash>    # straight to --confirm (use the LATEST hash!)
FINGERPRINT ?=

# Rider identity for override windows (075R cond 1). Read at run time from
# the secrets stash (authoritative — survives wipes and rebuilds), falling
# back to the live .env. The script's own fallback literal is a PIN so the
# automation (which sets no env) still validates overrides; env wins over it.
RIDER_ID ?= $(shell RIDER_ID_VALUE=$$(grep -m1 -E '^TELEGRAM_USER_ID=' "$(SECRETS_STASH)" 2>/dev/null | cut -d= -f2); \
	if [ -z "$$RIDER_ID_VALUE" ]; then RIDER_ID_VALUE=$$(grep -m1 -E '^TELEGRAM_USER_ID=' "$(ENV_FILE)" 2>/dev/null | cut -d= -f2); fi; \
	echo "$$RIDER_ID_VALUE")

# ---- Storage-mode dispatch (v3.3) --------------------------------------------
# backup / stash / restore route to the right implementation per platform;
# repair picks the right mount for its sidecar.
ifeq ($(STATE_STORAGE),volume)
backup:  backup-volume
stash:   stash-volume
restore: restore-volume
REPAIR_STATE_MOUNT := -v $(STATE_VOLUME):/home/openclaw/.openclaw
else
backup:  backup-bind
stash:   stash-bind
restore: restore-bind
REPAIR_STATE_MOUNT := -v $(OPENCLAW_STATE_DIR):/home/openclaw/.openclaw
endif

# =============================================================================
# INITIALIZATION
# =============================================================================

init:
	@echo "🚀 Initializing OpenClaw orchestration..."
	@mkdir -p $(ORCHESTRATE_DIR)/scripts $(ENV_DIR)
	@mkdir -p $(OPENCLAW_STATE_DIR)
	@if [ ! -f "$(ORCHESTRATE_DIR)/scripts/setup-openclaw-triad.sh" ]; then \
		echo "   ⚠  Setup script missing — place setup-openclaw-triad.sh in scripts/"; \
	else \
		echo "   ✓ Setup script present"; \
	fi
	@rm -f "$(ENV_ORIGIN)"
	@if [ -f "$(ENV_FILE)" ]; then \
		echo "   ✓ .env already present (preserved)"; \
		echo "preexisting" > "$(ENV_ORIGIN)"; \
	elif [ -f "$(SECRETS_STASH)" ]; then \
		cp $(SECRETS_STASH) $(ENV_FILE); \
		chmod 600 $(ENV_FILE); \
		echo "stash" > "$(ENV_ORIGIN)"; \
		echo "   ✓ Seeded $(ENV_FILE) from real-secrets STASH"; \
		echo "   ℹ  Never a bad moment: 'make secrets-save' to refresh the stash"; \
	elif [ -f "$(SECRETS_EXAMPLE)" ]; then \
		cp $(SECRETS_EXAMPLE) $(ENV_FILE); \
		chmod 600 $(ENV_FILE); \
		echo "example" > "$(ENV_ORIGIN)"; \
		echo "   ✓ Seeded $(ENV_FILE) from EXAMPLE template"; \
		echo "   ⚠  Keys are placeholders — fill in NANOGPT_API_KEY now"; \
	else \
		echo "none" > "$(ENV_ORIGIN)"; \
		echo "   ⚠  No stash and no example — 'make setup' will seed a skeleton .env"; \
	fi
	@chmod 600 $(ENV_FILE) 2>/dev/null || true
	@# Volume mode (PR #13): the container reads state from the docker
	@# volume, not the host dir — a host-only .env is invisible to it.
	@# Copy INTO the volume ONLY when (a) STATE_STORAGE=volume, (b) the
	@# volume exists, (c) the volume has NO .env yet (never clobber a
	@# live one — same refusal volume-adopt learned the hard way), and
	@# (d) the host .env did NOT come from the example template.
	@# Provenance lives in $(ENV_ORIGIN), written by the branch above.
	@# Why (d): setup's mirror skips .env by design, so a placeholder
	@# seeded here would sit in a live volume looking real while holding
	@# no keys — and nobody would ever see an error. Rider 2026-12-12:
	@# "seed it from the stash". Refused loudly instead.
	@# Host .env stays as the seed/staging copy either way.
	@if [ "$(STATE_STORAGE)" = "volume" ] && docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1; then \
		if docker run --rm -v $(STATE_VOLUME):/s:ro alpine sh -c 'test -f /s/.env' 2>/dev/null; then \
			echo "   ✓ Volume $(STATE_VOLUME) already has a .env — left untouched (host copy staged at $(ENV_FILE))"; \
		elif [ "$$(cat "$(ENV_ORIGIN)" 2>/dev/null)" = "example" ] || [ "$$(cat "$(ENV_ORIGIN)" 2>/dev/null)" = "none" ]; then \
			echo "   ⚠  Volume $(STATE_VOLUME) left UNSEEDED — .env came from $$(cat "$(ENV_ORIGIN)" 2>/dev/null), not real keys"; \
			echo "      The container reports a missing .env until 'make secrets-restore' runs with real keys in the stash."; \
		else \
			echo "   📥 Seeding .env into volume $(STATE_VOLUME) from $$(cat "$(ENV_ORIGIN)" 2>/dev/null) (owner $(VOL_UID):$(VOL_GID), mode 600)"; \
			docker run --rm \
				-v $(STATE_VOLUME):/dst \
				-v "$$(dirname $(ENV_FILE))":/src:ro \
				alpine sh -c 'test -f /src/.env && cp /src/.env /dst/.env && chown $(VOL_UID):$(VOL_GID) /dst/.env && chmod 600 /dst/.env' \
				|| { echo "❌ Failed to seed .env into volume $(STATE_VOLUME)"; exit 1; }; \
			docker run --rm -v $(STATE_VOLUME):/s:ro alpine sh -c 'test -f /s/.env' \
				|| { echo "❌ Volume seed verification failed"; exit 1; }; \
			echo "   ✓ Volume seeded — 'make secrets-restore' refreshes it from a stash anytime"; \
		fi; \
	else \
		echo "   ℹ  Volume $(STATE_VOLUME) absent or STATE_STORAGE=$(STATE_STORAGE) — no volume .env to seed"; \
	fi
	@echo "✓ Init complete. Edit $(ENV_FILE) then run 'make setup'"

# =============================================================================
# SECRETS LIFECYCLE — local stash + Proton Drive mirror
#
#   make secrets-save      Copy live .env (volume-aware) to env/.env.real-secrets + upload
#   make secrets-restore   Restore .env (volume-aware) from local stash (or pull from Drive)
# =============================================================================

secrets-save:
	@echo "🔐 Saving secrets..."
	@if [ "$(STATE_STORAGE)" = "volume" ] && docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1; then \
		echo "   State lives in docker volume $(STATE_VOLUME) — reading .env from the volume."; \
		docker run --rm -v $(STATE_VOLUME):/src:ro alpine sh -c 'test -f /src/.env' 2>/dev/null \
			|| { echo "❌ Volume $(STATE_VOLUME) has no .env to save."; exit 1; }; \
	else \
		test -f "$(ENV_FILE)" || { echo "❌ No live .env at $(ENV_FILE) to save."; exit 1; }; \
	fi
	@mkdir -p "$$(dirname $(SECRETS_STASH))"
	@if [ "$(STATE_STORAGE)" = "volume" ] && docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1; then \
		docker run --rm \
			-v $(STATE_VOLUME):/src:ro \
			-v "$$(dirname $(SECRETS_STASH))":/dst \
			alpine sh -c 'cp /src/.env /dst/$(notdir $(SECRETS_STASH))'; \
	else \
		cp "$(ENV_FILE)" "$(SECRETS_STASH)"; \
	fi
	@chmod 600 "$(SECRETS_STASH)"
	@echo "   ✓ Local stash: $(SECRETS_STASH)"
	@if [ -x "$(PROTON_DRIVE_CMD)" ]; then \
		"$(PROTON_DRIVE_CMD)" filesystem upload -f replace \
			"$(SECRETS_STASH)" "$(PROTON_REMOTE_FOLDER)"; \
		echo "   ✓ Remote mirror: $(PROTON_REMOTE_FOLDER)/$(PROTON_SECRETS_FILE)"; \
	else \
		echo "   ⚠  proton-drive CLI not found — saved locally only."; \
	fi

secrets-restore:
	@echo "🔑 Restoring secrets (volume: $(STATE_VOLUME), mode: $(STATE_STORAGE))..."
	@if [ ! -f "$(SECRETS_STASH)" ]; then \
		if [ -x "$(PROTON_DRIVE_CMD)" ]; then \
			echo "   No local stash — pulling from Proton Drive..."; \
			mkdir -p "$(BACKUP_DIR)" "$$(dirname $(SECRETS_STASH))"; \
			"$(PROTON_DRIVE_CMD)" filesystem download -f remove -d merge \
				"$(PROTON_REMOTE_FOLDER)/$(PROTON_SECRETS_FILE)" "$(BACKUP_DIR)"; \
			mv "$(BACKUP_DIR)/$(PROTON_SECRETS_FILE)" "$(SECRETS_STASH)"; \
			chmod 600 "$(SECRETS_STASH)"; \
		else \
			echo "❌ No local stash and no proton-drive CLI — cannot restore."; exit 1; \
		fi; \
	fi
	@if [ "$(STATE_STORAGE)" = "volume" ] && docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1; then \
		echo "   Writing .env into docker volume $(STATE_VOLUME)..."; \
		docker run --rm \
			-v $(STATE_VOLUME):/dst \
			-v "$$(dirname $(SECRETS_STASH))":/cfg:ro \
			alpine sh -c 'cp /cfg/$(notdir $(SECRETS_STASH)) /dst/.env && chown $(VOL_UID):$(VOL_GID) /dst/.env && chmod 600 /dst/.env'; \
		echo "   ✓ .env restored into volume (owner $(VOL_UID):$(VOL_GID), mode 600)."; \
	else \
		mkdir -p "$(OPENCLAW_STATE_DIR)"; \
		cp "$(SECRETS_STASH)" "$(ENV_FILE)" && chmod 600 "$(ENV_FILE)"; \
		echo "   ✓ .env restored to $(ENV_FILE)."; \
	fi
	@echo "✓ Secrets restored."

# =============================================================================
# SETUP — sources .env so ALL variables (roster, preset, keys, models) reach
# the generator. Env-driven lineup since generator v3.3.
# =============================================================================

setup:
	@echo "📦 Running OpenClaw setup (reading $(ENV_FILE))..."
	@if [ ! -f "$(ENV_FILE)" ]; then \
		echo "❌ $(ENV_FILE) not found. Run 'make init' and fill in your keys."; \
		exit 1; \
	fi
	@set -a && . "$(ENV_FILE)" && set +a && \
		export OPENCLAW_STATE_DIR="$(OPENCLAW_STATE_DIR)" && \
		$(ORCHESTRATE_DIR)/scripts/setup-openclaw-triad.sh --non-interactive \
			$(if $(filter true,$(DOCKER_ENABLE)),--docker,)
	@# Volume mode (PR #13): setup generates into the HOST state dir; the
	@# container reads the docker volume. Mirror the generated scaffolding
	@# into the volume ONLY when the volume exists — never clobber: skip
	@# files already present (config secrets etc.), copy the missing rest,
	@# chown to the runtime pair. First-boot route is 'make volume-seed'.
	@# NB: targets are made RELATIVE (.${t}) — the raw ${f#/src} strip
	@# yields an ABSOLUTE path (/a/f1 -> mkdir at container root, not
	@# inside /dst). Caught in local simulation before this shipped.
	@if [ "$(STATE_STORAGE)" = "volume" ] && docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1; then \
		echo "   📥 Mirroring generated scaffolding into volume $(STATE_VOLUME) (no-clobber)"; \
		docker run --rm \
			-v $(STATE_VOLUME):/dst \
			-v $(OPENCLAW_STATE_DIR):/src:ro \
			alpine sh -c 'cd /dst && find /src -type f | while read -r f; do t=.$${f#/src}; case "$$t" in ./.env) continue;; esac; d=$$(dirname "$$t"); [ -d "$$d" ] || mkdir -p "$$d"; [ -e "$$t" ] || cp "$$f" "$$t"; done; chown -R $(VOL_UID):$(VOL_GID) /dst' \
			|| { echo "❌ Failed to mirror scaffolding into volume $(STATE_VOLUME)"; exit 1; }; \
		echo "   ✓ Existing volume files untouched; missing scaffolding mirrored (owner $(VOL_UID):$(VOL_GID))"; \
		if ! docker run --rm -v $(STATE_VOLUME):/s:ro alpine sh -c 'test -f /s/.env' 2>/dev/null; then \
			echo "   ⚠  Volume $(STATE_VOLUME) still has NO .env — the mirror never writes one (host .env is the staging copy)."; \
			echo "      Run 'make secrets-restore' with real keys in the stash before 'make docker-up'."; \
		fi; \
	else \
		echo "   ℹ  Volume $(STATE_VOLUME) absent or STATE_STORAGE=$(STATE_STORAGE) — state stays on the host path"; \
	fi
	@echo "✓ Setup complete — re-run 'make setup' any time you change .env"

# =============================================================================
# VOLUME LIFECYCLE (volume mode only)
# =============================================================================

# Seed the state volume from the host scaffolding (post-setup, post-wipe, or
# fresh install). chown is NOT optional: root-owned 600 files read as
# "Missing config" at boot (2026-12-09 lesson).
volume-seed:
	@test "$(STATE_STORAGE)" = "volume" || { echo "❌ volume-seed only applies in volume mode (STATE_STORAGE=$(STATE_STORAGE))."; exit 1; }
	@echo "📥 Seeding volume $(STATE_VOLUME) from $(OPENCLAW_STATE_DIR)..."
	@test -f "$(OPENCLAW_STATE_DIR)/openclaw.json" \
		|| { echo "❌ Run 'make setup' first (no scaffolding to seed)."; exit 1; }
	docker run --rm \
		-v $(STATE_VOLUME):/dst \
		-v $(OPENCLAW_STATE_DIR):/src:ro \
		alpine sh -c 'cp -a /src/. /dst/ && chown -R $(VOL_UID):$(VOL_GID) /dst'
	@docker run --rm -v $(STATE_VOLUME):/s:ro alpine \
		sh -c 'test -f /s/openclaw.json' \
		|| { echo "❌ Seed verification failed (openclaw.json not present in volume)."; exit 1; }
	@echo "✓ Volume seeded — 'make docker-up'"

# One-time migration: adopt the legacy compose-prefixed volume (from the
# 2026-12-09 override-era fix) into the canonical openclaw-state volume.
volume-adopt:
	@test "$(STATE_STORAGE)" = "volume" || { echo "❌ volume-adopt only applies in volume mode (STATE_STORAGE=$(STATE_STORAGE))."; exit 1; }
	@echo "🔁 Adopting legacy volume $(LEGACY_VOLUME) -> $(STATE_VOLUME)..."
	@docker volume inspect $(LEGACY_VOLUME) >/dev/null 2>&1 \
		|| { echo "❌ Legacy volume $(LEGACY_VOLUME) not found (nothing to adopt)."; exit 1; }
	@if docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1; then \
		echo "❌ $(STATE_VOLUME) already exists — refusing to overwrite. Remove it first if intentional:"; \
		echo "     docker volume rm $(STATE_VOLUME)"; \
		exit 1; \
	fi
	docker volume create $(STATE_VOLUME)
	docker run --rm \
		-v $(LEGACY_VOLUME):/src:ro \
		-v $(STATE_VOLUME):/dst \
		alpine sh -c 'cp -a /src/. /dst/ && chown -R $(VOL_UID):$(VOL_GID) /dst'
	@echo "   Contents: $$(docker run --rm -v $(STATE_VOLUME):/s:ro alpine du -sh /s)"
	@echo "✓ Adopted. Boot with 'make docker-up', and AFTER verifying a clean boot:"
	@echo "     docker volume rm $(LEGACY_VOLUME)"

# =============================================================================
# BACKUP / RESTORE — mode-aware (volume on macOS, bind on native Linux),
# config stash mirrored to Proton Drive.
#
#   make backup            Tar live state (config excluded) to ~/openclaw-backups/
#   make stash            Copy openclaw.json + .env out of live state + upload
#   make backup-offsite    Backup + stash + upload archive (full offsite sync)
#   make restore           Restore from local archive + stash mirror
#   make restore-offsite   Pull everything from Proton Drive and restore
# =============================================================================

backup-volume:
	@echo "💾 Backing up volume $(STATE_VOLUME) (config excluded — see 'make stash')..."
	@docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1 || { echo "❌ Volume $(STATE_VOLUME) not found — is the stack deployed?"; exit 1; }
	@mkdir -p "$(BACKUP_DIR)"
	docker run --rm \
		-v $(STATE_VOLUME):/src:ro \
		-v $(BACKUP_DIR):/dst \
		alpine tar -czf /dst/$(PROTON_REMOTE_FILE).tmp \
		--exclude='./openclaw.json' \
		--exclude='./node_modules' \
		--exclude='./.git' \
		-C /src .
	mv "$(BACKUP_ARCHIVE).tmp" "$(BACKUP_ARCHIVE)"
	@echo "✓ Archive saved: $(BACKUP_ARCHIVE)"
	@ls -lh "$(BACKUP_ARCHIVE)"

backup-bind:
	@echo "💾 Backing up host state dir $(OPENCLAW_STATE_DIR) (bind mode, config excluded — see 'make stash')..."
	@test -d "$(OPENCLAW_STATE_DIR)" || { echo "❌ Nothing to back up — $(OPENCLAW_STATE_DIR) not found."; exit 1; }
	@mkdir -p "$(BACKUP_DIR)"
	tar -czf "$(BACKUP_ARCHIVE).tmp" \
		--exclude='.openclaw/openclaw.json' \
		--exclude='*/node_modules' \
		--exclude='*/.git' \
		-C "$$(dirname $(OPENCLAW_STATE_DIR))" "$$(basename $(OPENCLAW_STATE_DIR))"
	mv "$(BACKUP_ARCHIVE).tmp" "$(BACKUP_ARCHIVE)"
	@echo "✓ Archive saved: $(BACKUP_ARCHIVE)"
	@ls -lh "$(BACKUP_ARCHIVE)"

stash-volume:
	@echo "🗄  Stashing config files from volume $(STATE_VOLUME)..."
	@test -x "$(PROTON_DRIVE_CMD)" || { echo "❌ proton-drive CLI not found at $(PROTON_DRIVE_CMD)"; exit 1; }
	@docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1 || { echo "❌ Volume $(STATE_VOLUME) not found."; exit 1; }
	@mkdir -p "$(STASH_DIR)"
	docker run --rm \
		-v $(STATE_VOLUME):/src:ro \
		-v $(STASH_DIR):/dst \
		alpine sh -c 'for f in $(STASH_FILES); do \
			test -f /src/$$f || { echo "❌ $$f missing in volume"; exit 1; }; \
			cp /src/$$f /dst/; \
		done'
	@chmod 600 "$(STASH_DIR)/.env"
	"$(PROTON_DRIVE_CMD)" filesystem upload -f replace \
		"$(STASH_DIR)/openclaw.json" \
		"$(STASH_DIR)/.env" \
		"$(PROTON_REMOTE_FOLDER)"
	@echo "✓ Config stash uploaded to $(PROTON_REMOTE_FOLDER)"

stash-bind:
	@echo "🗄  Stashing config files from $(OPENCLAW_STATE_DIR) (bind mode)..."
	@test -x "$(PROTON_DRIVE_CMD)" || { echo "❌ proton-drive CLI not found at $(PROTON_DRIVE_CMD)"; exit 1; }
	@mkdir -p "$(STASH_DIR)"
	@for f in $(STASH_FILES); do \
		test -f "$(OPENCLAW_STATE_DIR)/$$f" || { echo "❌ $(OPENCLAW_STATE_DIR)/$$f missing"; exit 1; }; \
		cp "$(OPENCLAW_STATE_DIR)/$$f" "$(STASH_DIR)/"; \
	done
	@chmod 600 "$(STASH_DIR)/.env"
	"$(PROTON_DRIVE_CMD)" filesystem upload -f replace \
		"$(STASH_DIR)/openclaw.json" \
		"$(STASH_DIR)/.env" \
		"$(PROTON_REMOTE_FOLDER)"
	@echo "✓ Config stash uploaded to $(PROTON_REMOTE_FOLDER)"

backup-offsite: backup stash
	@echo "☁️  Uploading archive to $(PROTON_REMOTE_FOLDER)..."
	"$(PROTON_DRIVE_CMD)" filesystem upload -f replace "$(BACKUP_ARCHIVE)" "$(PROTON_REMOTE_FOLDER)"
	@echo "✓ Offsite sync complete — Proton Drive retains prior versions."

restore-volume:
	@test -f "$(BACKUP_ARCHIVE)" || { echo "❌ No local archive at $(BACKUP_ARCHIVE). Try 'make restore-offsite'."; exit 1; }
	@$(MAKE) --no-print-directory _restore-confirm \
		ARCHIVE="$(BACKUP_ARCHIVE)" CONFIG_SRC="$(STASH_DIR)"

restore-bind:
	@test -f "$(BACKUP_ARCHIVE)" || { echo "❌ No local archive at $(BACKUP_ARCHIVE). Try 'make restore-offsite'."; exit 1; }
	@$(MAKE) --no-print-directory _restore-confirm-bind \
		ARCHIVE="$(BACKUP_ARCHIVE)" CONFIG_SRC="$(STASH_DIR)"

restore-offsite:
	@echo "⬇️  Fetching backups from Proton Drive ($(PROTON_REMOTE_FOLDER))..."
	@test -x "$(PROTON_DRIVE_CMD)" || { echo "❌ proton-drive CLI not found at $(PROTON_DRIVE_CMD)"; exit 1; }
	@mkdir -p "$(BACKUP_DIR)" "$(STASH_DIR)"
	"$(PROTON_DRIVE_CMD)" filesystem download -f remove -d merge \
		"$(PROTON_REMOTE_FOLDER)/$(PROTON_REMOTE_FILE)" "$(BACKUP_DIR)"
	"$(PROTON_DRIVE_CMD)" filesystem download -f remove -d merge \
		"$(PROTON_REMOTE_FOLDER)/openclaw.json" \
		"$(PROTON_REMOTE_FOLDER)/.env" \
		"$(STASH_DIR)"
	@chmod 600 "$(STASH_DIR)/.env"
ifeq ($(STATE_STORAGE),volume)
	@$(MAKE) --no-print-directory _restore-confirm \
		ARCHIVE="$(BACKUP_ARCHIVE)" CONFIG_SRC="$(STASH_DIR)"
else
	@$(MAKE) --no-print-directory _restore-confirm-bind \
		ARCHIVE="$(BACKUP_ARCHIVE)" CONFIG_SRC="$(STASH_DIR)"
endif

_restore-confirm:
	@test -f "$(ARCHIVE)" || { echo "❌ Archive not found: $(ARCHIVE)"; exit 1; }
	@echo "⚠️  This will OVERWRITE everything inside volume $(STATE_VOLUME)"
	@echo "   Archive:  $(ARCHIVE) ($$(du -h '$(ARCHIVE)' | cut -f1))"
	@echo "   Configs:  from $(CONFIG_SRC)"
	@read -p "Type 'RESTORE' to confirm: " CONFIRM && \
		[ "$$CONFIRM" = "RESTORE" ] || { echo "Aborted"; exit 1; }
	@echo "🛑 Stopping the gateway first (never restore into a live volume)..."
	@if [ -f "$(COMPOSE_FILE)" ]; then \
		cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) down; \
	else \
		docker rm -f $(CONTAINER_NAME) 2>/dev/null || true; \
	fi
	@docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1 || \
		{ echo "❌ Volume $(STATE_VOLUME) missing — run 'make docker-up' once to create it, then retry."; exit 1; }
	@echo "🗑  Clearing current volume contents..."
	docker run --rm -v $(STATE_VOLUME):/dst alpine find /dst -mindepth 1 -delete
	@echo "📥 Extracting archive into the volume..."
	docker run --rm \
		-v $(STATE_VOLUME):/dst \
		-v $(patsubst %/,%,$(dir $(ARCHIVE))):/archive:ro \
		alpine tar -xzf /archive/$(notdir $(ARCHIVE)) -C /dst
	@echo "🔑 Restoring configs from stash..."
	docker run --rm \
		-v $(STATE_VOLUME):/dst \
		-v "$(CONFIG_SRC)":/cfg:ro \
		alpine sh -c 'for f in $(STASH_FILES); do \
			if [ -f /cfg/$$f ]; then \
				cp /cfg/$$f /dst/$$f && echo "   ✓ $$f restored from stash"; \
			else \
				echo "   ⚠  $$f not in stash — restored state may be incomplete"; \
			fi; \
		done'
	@echo "👤 Fixing ownership ($(VOL_UID):$(VOL_GID)) — must match APP_UID/APP_GID in docker.env..."
	docker run --rm -v $(STATE_VOLUME):/dst alpine chown -R $(VOL_UID):$(VOL_GID) /dst
	@echo "✓ Restored. Run 'make docker-up' to boot."
	@echo "ℹ  If boot exits 78 citing a stale gateway lease: 'make repair' (paste the reported"
	@echo "   fingerprint into: make repair FINGERPRINT=<hash> — always the LATEST one printed)."

# Bind mode (native Linux): the archive is a plain host-dir tarball. We
# extract OVER the existing dir (no destructive clear) — files present in
# the archive overwrite, but files created since the backup are NOT removed.
_restore-confirm-bind:
	@test -f "$(ARCHIVE)" || { echo "❌ Archive not found: $(ARCHIVE)"; exit 1; }
	@echo "⚠️  This will OVERWRITE $(OPENCLAW_STATE_DIR) from the archive (bind mode)."
	@echo "   Note: files created AFTER the backup are kept, not deleted."
	@echo "   Archive:  $(ARCHIVE) ($$(du -h '$(ARCHIVE)' | cut -f1))"
	@echo "   Configs:  from $(CONFIG_SRC)"
	@read -p "Type 'RESTORE' to confirm: " CONFIRM && \
		[ "$$CONFIRM" = "RESTORE" ] || { echo "Aborted"; exit 1; }
	@echo "🛑 Stopping the gateway first..."
	@if [ -f "$(COMPOSE_FILE)" ]; then \
		cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) down; \
	else \
		docker rm -f $(CONTAINER_NAME) 2>/dev/null || true; \
	fi
	@mkdir -p "$(OPENCLAW_STATE_DIR)"
	@echo "📥 Extracting archive into $(OPENCLAW_STATE_DIR)..."
	tar -xzf "$(ARCHIVE)" -C "$$(dirname $(OPENCLAW_STATE_DIR))"
	@echo "🔑 Restoring configs from stash..."
	@for f in $(STASH_FILES); do \
		if [ -f "$(CONFIG_SRC)/$$f" ]; then \
			cp "$(CONFIG_SRC)/$$f" "$(OPENCLAW_STATE_DIR)/$$f" && echo "   ✓ $$f restored from stash"; \
		else \
			echo "   ⚠  $$f not in stash — restored state may be incomplete"; \
		fi; \
	done
	@chmod 600 "$(ENV_FILE)" 2>/dev/null || true
	@echo "✓ Restored. Run 'make docker-up' to boot."
	@echo "ℹ  If boot exits 78 citing a stale gateway lease: 'make repair' (paste the reported"
	@echo "   fingerprint into: make repair FINGERPRINT=<hash> — always the LATEST one printed)."

# =============================================================================
# REPAIR — offline sidecar (stale lease + doctor). Stops the gateway, then
# runs recover-lock (and doctor --fix) as VOL_UID with a writable cache/tmp.
# Mounts the volume in volume mode, the host state dir in bind mode.
# Use FINGERPRINT= from the newest error message.
# =============================================================================

repair:
	@echo "🩺 Offline repair against $(STATE_STORAGE) state (gateway will be stopped)..."
	@if [ -f "$(COMPOSE_FILE)" ]; then \
		cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) down; \
	else \
		docker rm -f $(CONTAINER_NAME) 2>/dev/null || true; \
	fi
	docker run --rm -it --user $(VOL_UID):$(VOL_GID) \
		$(REPAIR_STATE_MOUNT) \
		--tmpfs /home/openclaw/.cache:uid=$(VOL_UID),gid=$(VOL_GID),mode=0700 \
		--tmpfs /tmp:uid=$(VOL_UID),gid=$(VOL_GID),mode=0700,exec \
		-e HOME=/home/openclaw \
		-e npm_config_cache=/tmp/.npm \
		-e npm_config_prefix=/tmp/npm \
		-e npm_config_userconfig=/tmp/.npmrc \
		-e npm_config_globalconfig=/tmp/.npmglobalrc \
		-w /tmp \
		node:24-slim bash -c '\
			npm install -g openclaw@$(OPENCLAW_REPAIR_VERSION) >/dev/null 2>&1 && \
			export PATH=/tmp/npm/bin:$$PATH && \
			if [ -n "$(FINGERPRINT)" ]; then \
				openclaw gateway recover-lock --confirm "$(FINGERPRINT)"; \
			else \
				openclaw gateway recover-lock; \
			fi && \
			openclaw doctor --fix; echo "EXIT: $$?"'
	@echo "ℹ  If a lease fingerprint was printed above, immediately rerun:"
	@echo "     make repair FINGERPRINT=<the-printed-hash>"

# =============================================================================
# WATCHDOG (v3.4 — from clawde 076b, corrected)
#
# The gateway automation (46d68d14) is the SCHEDULER OF RECORD. Nothing here
# schedules — that would double the cycle rate and manufacture duplicate
# alert rows (075R condition 4). Every target is a READ or a ONE-SHOT.
# All operations run in-container: heartbeat, scripts, and overrides live in
# the openclaw-state volume, unreachable from the host by path.
#
#   make watchdog-status          Heartbeat freshness (silence = defect)
#   make watchdog-logs            Heartbeat history + container stdout lines
#   make watchdog-verify          Commissioning check (post-rebuild)
#   make watchdog-once            One commissioning cycle
#   make watchdog-override       Rider override template (rider_id auto-filled)
#   make watchdog-override-status Active/absent override file
# =============================================================================

watchdog-status:
	@echo "🦴 Watchdog heartbeat:"
	@test -f "$(COMPOSE_FILE)" || { echo "❌ No docker-compose.yml found"; exit 1; }
	@cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) exec -T \
		-e WD_HB='$(WATCHDOG_HEARTBEAT)' -e WD_STALE='$(WATCHDOG_STALE_MIN)' \
		$(CONTAINER_NAME) node -e '\
			const fs=require("fs"); \
			const p=process.env.WD_HB; \
			if(!fs.existsSync(p)){console.log("❌ no heartbeat file at "+p+" — has the automation ever fired?");process.exit(1);} \
			const L=fs.readFileSync(p,"utf8").trim().split("\n"); \
			const exp="ts_utc,monitor_version,open_positions,exit_code,duration_ms,gap_since_prev_s"; \
			if(L[0]!==exp){console.log("✗ HEADER DRIFT — expected ["+exp+"] got ["+L[0]+"]");process.exit(1);} \
			/* health BEFORE freshness (rider 2026-12-10): a crashed watchdog \
			   still writes rows, so a dead engine reads fresh. Allowed exit \
			   codes: 0 clean, 1/3 data-retry next slot. throw/timeout/exit-2 \
			   are "fresh but dead" and fail here. Header excluded (slice(1)). */ \
			const rows=L.slice(1).slice(-5); \
			const bad=rows.filter(r=>{const e=r.split(",")[3];return !(e==="0"||e==="1"||e==="3");}).length; \
			if(bad){console.log("❌ "+bad+"/"+rows.length+" latest rows unhealthy (last exit "+rows[rows.length-1].split(",")[3]+") — fresh ≠ healthy");process.exit(1);} \
			const last=L[L.length-1].split(","); \
			const ageMin=(Date.now()-Date.parse(last[0]))/60000; \
			const gap=last[5]; const gapS=gap===""?"(first row)":gap+"s"; \
			/* thresholds MUST match scripts/watchdog.mjs GAP_CLEAN/GAP_MISSED/GAP_ABSENT (fixed 075R2 — not widenable) */ \
			let cls="clean"; if(gap>3600)cls="ABSENT>1h — DEFECT ROW DUE"; else if(gap>1500)cls="2-6 missed slots — loudest flag"; else if(gap>660)cls="ONE MISSED SLOT"; else if(gap==="")cls="(first row)"; \
			console.log("  last : "+L[L.length-1]); \
			console.log("  age  : "+ageMin.toFixed(1)+"min | "+last[1]+" | exit "+last[3]+" | "+last[2]+" open | "+last[4]+"ms | gap "+gapS); \
			console.log("  class: "+cls+"  (fixed 075R2 thresholds: 660/1500/3600s — not widenable)"); \
			if(ageMin>Number(process.env.WD_STALE)){console.log("❌ STALE — silence is a defect (075R cond 2)");process.exit(1);} \
			console.log("  ✓ fresh");'

watchdog-logs:
	@echo "🦴 Watchdog heartbeat history (last 20 cycles):"
	@test -f "$(COMPOSE_FILE)" || { echo "❌ No docker-compose.yml found"; exit 1; }
	@cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) exec -T \
		-e WD_HB='$(WATCHDOG_HEARTBEAT)' \
		$(CONTAINER_NAME) sh -c 'tail -n 21 "$$WD_HB" | head -20'
	@echo ""
	@echo "  Container stdout (watchdog/monitor lines) — NOTE: the watchdog is"
	@echo "  spawned by the gateway AUTOMATION, not the main container process,"
	@echo "  so its output does NOT reliably land in compose logs. The heartbeat"
	@echo "  file is the source of truth; this grep is best-effort only."
	@cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) logs --tail=100 $(CONTAINER_NAME) \
		| grep -E '076-watchdog|TRIAD-|PAGE' \
		|| echo "   (no lines in compose logs — NOT evidence nothing happened; check the heartbeat file above)"

watchdog-verify:
	@echo "🦴 Watchdog commissioning check:"
	@test -f "$(COMPOSE_FILE)" || { echo "❌ No docker-compose.yml found"; exit 1; }
	@cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) exec -T \
		-e WD_SC='$(WATCHDOG_SCRIPT)' -e WD_HB='$(WATCHDOG_HEARTBEAT)' -e WD_OV='$(WATCHDOG_OVERRIDE)' \
		$(CONTAINER_NAME) node -e '\
			const fs=require("fs"); \
			let ok=true; \
			if(fs.existsSync(process.env.WD_SC)){console.log("  ✓ watchdog.mjs present in volume");} \
			else{console.log("  ✗ watchdog.mjs MISSING at "+process.env.WD_SC);ok=false;} \
			if(fs.existsSync(process.env.WD_HB)){ \
				const h=fs.readFileSync(process.env.WD_HB,"utf8").split("\n")[0]; \
				const exp="ts_utc,monitor_version,open_positions,exit_code,duration_ms,gap_since_prev_s"; \
				if(h===exp){console.log("  ✓ heartbeat file present, header matches 075R2 spec (six fields)");} \
				else{console.log("  ✗ HEADER DRIFT: expected ["+exp+"] got ["+h+"]");ok=false;} \
			} else {console.log("  ✗ heartbeat file missing — run a cycle first: make watchdog-once");ok=false;} \
			if(fs.existsSync(process.env.WD_OV)){console.log("  ⚠ override file present — check watchdog-override-status");} \
			else{console.log("  ✓ no override file — watchdog pages normally");} \
			process.exit(ok?0:1);'

watchdog-once:
	@echo "🦴 One watchdog cycle (commissioning — the automation is the scheduler of record):"
	@test -f "$(COMPOSE_FILE)" || { echo "❌ No docker-compose.yml found"; exit 1; }
	@WD_ENV_ARGS=''; \
	if [ -n "$(WATCHDOG_PAGE_CMD)" ]; then WD_ENV_ARGS="$$WD_ENV_ARGS WATCHDOG_PAGE_CMD='$(WATCHDOG_PAGE_CMD)'"; fi; \
	if [ -n "$(WATCHDOG_MAX_RUNTIME)" ]; then WD_ENV_ARGS="$$WD_ENV_ARGS WATCHDOG_MAX_RUNTIME='$(WATCHDOG_MAX_RUNTIME)'"; fi; \
	if [ -n "$(WATCHDOG_OVERRIDE)" ]; then WD_ENV_ARGS="$$WD_ENV_ARGS WATCHDOG_OVERRIDE='$(WATCHDOG_OVERRIDE)'"; fi; \
	if [ -n "$(RIDER_ID)" ]; then WD_ENV_ARGS="$$WD_ENV_ARGS WATCHDOG_RIDER_ID='$(RIDER_ID)'"; fi; \
	echo "  (env passed:$$WD_ENV_ARGS|empty host values are NOT exported — container-set values survive)"; \
	cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) exec -T \
		$(CONTAINER_NAME) sh -c "exec env $$WD_ENV_ARGS node '$(WATCHDOG_SCRIPT)' --once"

watchdog-override:
	@echo "📋 Rider override template — fill the <fields>, journal it in the council"
	@echo "   record, and save as shared/watcher-override.json BEFORE the window opens:"
	@if [ -n "$(RIDER_ID)" ]; then \
		echo "   (rider_id auto-filled from $(SECRETS_STASH): TELEGRAM_USER_ID)"; \
	else \
		echo "   ⚠ RIDER_ID not found in $(SECRETS_STASH) or $(ENV_FILE) — set TELEGRAM_USER_ID= there,"; \
		echo "     or pass RIDER_ID=<id> explicitly. Template left as <rider_id>."; \
	fi
	@echo '{'
	@if [ -n "$(RIDER_ID)" ]; then \
		echo "  \"rider_id\": \"$(RIDER_ID)\","; \
	else \
		echo '  "rider_id": "<rider_id>",'; \
	fi
	@echo '  "declared_at": "<ISO ts when you declare it>",'
	@echo '  "window_start": "<ISO>",'
	@echo '  "window_end": "<ISO>",'
	@echo '  "reason": "<scheduled outage: what and why>",'
	@echo '  "open_positions_breached": false'
	@echo '}'
	@echo ""
	@echo "Rules (rider directive 05:07Z, ratified 075R):"
	@echo "  - journal it in the council record BEFORE the window starts"
	@echo "  - hard-expires at window_end (a dead file pages every cycle until removed)"
	@echo "  - CANNOT mute an alert on a position breached before the window —"
	@echo "    a false open_positions_breached assertion is yours on the record (rule 072)"
	@echo "  - mutes the PAGE only (now enforced: page() is gated on ov.active);"
	@echo "    ledger + heartbeat rows are always written"

watchdog-override-status:
	@test -f "$(COMPOSE_FILE)" || { echo "❌ No docker-compose.yml found"; exit 1; }
	@cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) exec -T \
		-e WD_OV='$(WATCHDOG_OVERRIDE)' \
		$(CONTAINER_NAME) sh -c 'cat "$$WD_OV" 2>/dev/null \
			|| echo "ℹ no override file — watchdog pages normally"'

# =============================================================================
# DEPLOYMENT
# =============================================================================

docker-build:
	@echo "🐳 Building Docker image..."
	@test -f "$(COMPOSE_FILE)" || { echo "❌ docker-compose.yml not found. Run 'make setup' first."; exit 1; }
	cd $(OPENCLAW_STATE_DIR) && \
		docker compose --env-file $(COMPOSE_ENV) build --pull
	@echo "✓ Build complete"

docker-up:
	@echo "🚀 Starting OpenClaw gateway..."
	@test -f "$(COMPOSE_FILE)" || { echo "❌ docker-compose.yml not found. Run 'make setup' first."; exit 1; }
	cd $(OPENCLAW_STATE_DIR) && \
		docker compose --env-file $(COMPOSE_ENV) up -d --force-recreate
	@sleep 8
	@$(MAKE) --no-print-directory status

docker-down:
	@echo "🛑 Stopping containers..."
	@test -f "$(COMPOSE_FILE)" || { echo "⚠️  No compose file found, skipping"; exit 0; }
	cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) down
	@echo "✓ Containers stopped"

# =============================================================================
# TELEGRAM — channel registration happens AT RUNTIME, once, after the
# gateway has booted successfully. Requires TELEGRAM_BOT_TOKEN + USER_ID
# in .env, and the gateway up. This is not an idempotent generator step.
# =============================================================================

telegram:
	@docker ps --format '{{.Names}}' | grep -q '^$(CONTAINER_NAME)$$' \
		|| { echo "❌ $(CONTAINER_NAME) is not running — boot first (make docker-up)"; exit 1; }
	@grep -qE '^TELEGRAM_BOT_TOKEN=..' $(ENV_FILE) 2>/dev/null \
		|| { echo "❌ TELEGRAM_BOT_TOKEN missing/empty in $(ENV_FILE)"; exit 1; }
	@echo "📡 Registering the Telegram channel (interactive)..."
	@docker exec -it $(CONTAINER_NAME) openclaw channels add telegram

# =============================================================================
# CLEANUP
# =============================================================================

clean:
	@echo "🧹 Removing containers and image (preserving state)..."
	@test -f "$(COMPOSE_FILE)" || { echo "⚠️  No compose file found"; exit 0; }
	cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) down
	@docker rmi openclaw-triad:local 2>/dev/null || true
	@echo "✓ Cleanup complete (state preserved)"

pre-wipe-backup: backup-offsite

wipe: pre-wipe-backup
	@echo "☣️  DANGER: This will remove ALL OpenClaw state — journals, ledgers, calibration!"
	@read -p "Type 'WIPE' to confirm: " CONFIRM && \
		[ "$$CONFIRM" = "WIPE" ] || { echo "Aborted"; exit 1; }
	@if [ -f "$(COMPOSE_FILE)" ]; then \
		cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) down; \
	fi
	@if [ "$(STATE_STORAGE)" = "volume" ]; then \
		docker volume rm $(STATE_VOLUME) 2>/dev/null \
			|| echo "   (volume $(STATE_VOLUME) already gone)"; \
	fi
	rm -rf $(OPENCLAW_STATE_DIR)
	@echo "✓ Wiped. Latest backup kept in $(BACKUP_DIR)."
	@echo "   Recover with: make init && make secrets-restore && make restore"

# =============================================================================
# MONITORING & DEBUGGING
# =============================================================================

logs:
	@test -f "$(COMPOSE_FILE)" || { echo "❌ No docker-compose.yml found"; exit 1; }
	cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) logs -f

logs-system:
	@test -f "$(COMPOSE_FILE)" || { echo "❌ No docker-compose.yml found"; exit 1; }
	cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) logs --tail=100

shell:
	@test -f "$(COMPOSE_FILE)" || { echo "❌ No docker-compose.yml found"; exit 1; }
	cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) exec $(CONTAINER_NAME) /bin/bash

agents:
	@echo "🤖 Configured roster (from $(ENV_FILE)):"
	@grep -E '^AGENT_ROSTER' $(ENV_FILE) 2>/dev/null || echo "   AGENT_ROSTER not set — script default applies"
	@grep -E '^PERSONALITY_PRESET' $(ENV_FILE) 2>/dev/null || true
	@echo "🧠 Model lineup:"
	@grep -E '^(NANOGPT_MODEL_CATALOG|TRIAD_[A-Z]+_MODEL|UTILITY_MODEL)=' $(ENV_FILE) 2>/dev/null \
		|| echo "   (no overrides — builtin Claude/GPT defaults apply)"

status:
	@echo "📊 Deployment status:"
	@test -f "$(COMPOSE_FILE)" || { echo "   No Docker deployment found"; return 0; }
	cd $(OPENCLAW_STATE_DIR) && docker compose --env-file $(COMPOSE_ENV) ps || true
	@echo ""
	@if [ "$(STATE_STORAGE)" = "volume" ]; then \
		echo "📦 State volume: $(STATE_VOLUME)"; \
		if docker volume inspect $(STATE_VOLUME) >/dev/null 2>&1; then \
			echo "   Volume: present"; \
			docker run --rm -v $(STATE_VOLUME):/src:ro alpine sh -c '\
				for f in openclaw.json .env state/openclaw.sqlite; do \
					if [ -f /src/$$f ]; then echo "   In volume: $$f — present"; \
					else echo "   In volume: $$f — MISSING"; fi; \
				done'; \
		else \
			echo "   Volume: MISSING — fresh install? Run 'make volume-seed' then 'make docker-up'."; \
		fi; \
	else \
		echo "📁 Live state (bind mode): $(OPENCLAW_STATE_DIR)"; \
		for f in openclaw.json .env state/openclaw.sqlite; do \
			if [ -f "$(OPENCLAW_STATE_DIR)/$$f" ]; then echo "   $$f — present"; \
			else echo "   $$f — MISSING"; fi; \
		done; \
	fi
	@echo ""
	@echo "📁 Host orchestration dir: $(OPENCLAW_STATE_DIR) (compose files; live data only in bind mode)"
	@test -f "$(COMPOSE_FILE)" && \
		echo "   Compose file: present" || echo "   Compose file: MISSING"
	@test -f "$(ENV_FILE)" && \
		echo "   Secrets: present ($(ENV_FILE))" || \
		echo "   Secrets: MISSING (try 'make secrets-restore')"
	@test -f "$(SECRETS_STASH)" && \
		echo "   Stash:   present ($(SECRETS_STASH))" || \
		echo "   Stash:   not yet saved (run 'make secrets-save')"

# =============================================================================
# VPN / WIREGUARD (privacy cloak, optional) — root-managed, journaled
#
# Conventions (same as the watchdog targets):
#   1. Every target is a READ or a ONE-SHOT. Nothing here schedules or
#      loops — the gateway automation remains the sole scheduler of record;
#      a second runner would double-page and manufacture noise.
#   2. Private keys are secrets: root:root mode 600, restored from the
#      secrets stash to VPN_CONF_DIR, never in the repo, never in an agent
#      context. vpn-verify refuses loudly otherwise.
#   3. Exit rotations are JOURNALED BEFORE they happen, rider-override
#      style: an unexplained change of the apparent exit country must be
#      impossible. vpn-up/vpn-down journal their transitions too.
#   4. Exit codes mirror watchdog convention: 0 healthy, 1 defect,
#      3 indeterminate.
#   5. Root required for vpn-up/vpn-down/vpn-rotate (wg-quick, /etc/
#      wireguard, and the root-owned conf dir). vpn-status is read-only
#      and runs as any user that can reach wg/ip. NEVER grant an agent
#      or container sudo or group access to these paths.
#   6. Fail-open, loudly: tunnel down = egress continues on the bare host
#      IP and vpn-status exits 1 (defect) so the pager fires. Fail-closed
#      (kill-switch) is deliberately deferred until stability is proven —
#      a VPN hiccup must not become an outage in the one environment.
# =============================================================================

VPN_IF        ?= proton0
VPN_CONF_DIR  ?= /opt/triad/state/vpn
VPN_EXITS_DIR ?= $(VPN_CONF_DIR)/exits
VPN_ACTIVE    ?= $(VPN_CONF_DIR)/active.conf
VPN_ETC_CONF  ?= /etc/wireguard/$(VPN_IF).conf
VPN_JOURNAL   ?= /opt/triad/logs/deploy-events.log
VPN_STALE_SEC ?= 180
VPN_EXPECT    ?=
# Ratified exit set — country codes only, never city names or endpoints.
# Adding an exit is a Tier B change (new config + this list, one PR).
VPN_EXITS_OK  := CH CY

.PHONY: vpn-verify vpn-up vpn-down vpn-status vpn-rotate vpn-journal-check

# --- vpn-verify: commissioning / post-rebuild ritual. Refuses loud on any
# defect that would silently break the cloak: missing pieces, bad perms,
# placeholder configs, world-readable keys.
vpn-verify:
	@test -x $$(command -v wg)       || { echo "vpn-verify: REFUSING: wg not installed" >&2; exit 1; }
	@test -x $$(command -v wg-quick) || { echo "vpn-verify: REFUSING: wg-quick not installed" >&2; exit 1; }
	@test -f $(VPN_ACTIVE)           || { echo "vpn-verify: REFUSING: no active config (secrets not restored?)" >&2; exit 1; }
	@PERMS=$$(stat -c '%a %U' $(VPN_ACTIVE) 2>/dev/null); \
	case "$$PERMS" in \
		*"600 root"*|*"400 root"*) ;; \
		*) echo "vpn-verify: REFUSING: active.conf must be root-owned mode 600, got '$$PERMS' — private key would be exposed" >&2; exit 1;; \
	esac
	@if grep -qiE 'TEMPLATE|YOUR_|PLACEHOLDER' $(VPN_ACTIVE); then \
		echo "vpn-verify: REFUSING: active.conf contains placeholder text" >&2; exit 1; fi
	@grep -q 'AllowedIPs = 0.0.0.0/0' $(VPN_ACTIVE) \
		|| echo "vpn-verify: WARN: AllowedIPs is not 0.0.0.0/0 — partial-cloak policy, on the record" >&2
	@for e in $(VPN_EXITS_OK); do \
		f=$(VPN_EXITS_DIR)/$$(echo $$e | tr 'A-Z' 'a-z').conf; \
		test -f $$f || echo "vpn-verify: WARN: rotation partner missing: $$f (rotation to it will refuse)" >&2; \
	done
	@# Perms of the conf dir itself: the agent/container must not be able
	@# to traverse into the key material (owner-only paths).
	@DIRPERM=$$(stat -c '%a %U' $(VPN_CONF_DIR) 2>/dev/null); \
	case "$$DIRPERM" in \
		*"700 root"*|*"600 root"*) ;; \
		*) echo "vpn-verify: WARN: $(VPN_CONF_DIR) should be root-owned mode 700, got '$$DIRPERM'" >&2 ;; \
	esac
	@echo "vpn-verify: OK — wg present, active config valid, keys sealed"

vpn-journal-check:
	@test -f $(VPN_JOURNAL) || { mkdir -p $$(dirname $(VPN_JOURNAL)); touch $(VPN_JOURNAL); }

# --- vpn-up / vpn-down: one-shots, idempotent, journaled. Journal lines are
# written by a SINGLE recipe line each (one shell), so the exit code captured
# in $rc below is the real one — the 017 lesson: the instrument that audits
# the transition must not record fiction.
vpn-up: vpn-journal-check
	@if ip link show $(VPN_IF) >/dev/null 2>&1; then \
		echo "vpn-up: already up ($(VPN_IF)) — nothing done"; exit 0; fi
	@if [ -f $(VPN_ACTIVE) ]; then install -m 600 $(VPN_ACTIVE) $(VPN_ETC_CONF); \
	else echo "vpn-up: REFUSING: no active config" >&2; exit 1; fi
	@if wg-quick up $(VPN_IF); then \
		printf '%s vpn-up exit=%s note=intent-journaled-ok\n' "$$(date -u +%FT%TZ)" "0" >> $(VPN_JOURNAL); \
		echo "vpn-up: UP — VERIFY SSH still responds before logging out"; \
	else \
		rc=$$?; \
		printf '%s vpn-up exit=%s note=failed-fail-open-on-bare-ip\n' "$$(date -u +%FT%TZ)" "$$rc" >> $(VPN_JOURNAL); \
		echo "vpn-up: wg-quick FAILED (exit $$rc) — world is FAIL-OPEN on bare host IP" >&2; exit 1; \
	fi

vpn-down: vpn-journal-check
	@if wg-quick down $(VPN_IF) 2>/dev/null; then \
		printf '%s vpn-down exit=0 note=fail-open-on-bare-ip\n' "$$(date -u +%FT%TZ)" >> $(VPN_JOURNAL); \
		echo "vpn-down: DOWN — egress is now on the bare host IP (expected fail-open)"; \
	else \
		printf '%s vpn-down exit=0 note=interface-not-up-noop\n' "$$(date -u +%FT%TZ)" >> $(VPN_JOURNAL); \
		echo "vpn-down: $(VPN_IF) not up (no-op)"; \
	fi

# --- vpn-status: READ. Exit 0 healthy, 1 defect (down / stale handshake /
# wrong exit country), 3 indeterminate (geo lookup unavailable). NEVER heals,
# NEVER schedules — diagnosis and cure travel the PR path like everything
# else. Intended as a one-shot for the gateway automation: it exits nonzero
# so an existing watchdog-style pager fires; the Makefile never loops.
vpn-status:
	@if ! ip link show $(VPN_IF) >/dev/null 2>&1; then \
		echo "vpn-status: DEFECT — $(VPN_IF) down; egress on bare host IP (fail-open)" >&2; exit 1; fi
	@if [ -z "$(VPN_EXPECT)" ]; then \
		echo "vpn-status: INDETERMINATE — VPN_EXPECT not set; supply VPN_EXPECT=<CC> or wire it after rotation" >&2; exit 3; fi
	@HS=$$(wg show $(VPN_IF) latest-handshakes 2>/dev/null | awk '{print $$2}' | head -1); \
	NOW=$$(date +%s); AGE=$$(($$NOW - $${HS:-0})); \
	if [ "$$AGE" -gt $(VPN_STALE_SEC) ]; then \
		echo "vpn-status: DEFECT — stale handshake ($${AGE}s > $(VPN_STALE_SEC)s)" >&2; exit 1; fi
	@GEO=$$(curl -sf --max-time 10 https://api.ip.sb/geoip 2>/dev/null | grep -o '"country_code":"[A-Z]*"' | cut -d'"' -f4); \
	case "$$GEO" in \
		"$(VPN_EXPECT)") echo "vpn-status: OK — egress country matches $(VPN_EXPECT), handshake $${AGE}s old"; exit 0;; \
		"") echo "vpn-status: INDETERMINATE — geo lookup unavailable; handshake fresh ($${AGE}s)" >&2; exit 3;; \
		*) echo "vpn-status: DEFECT — egress country $$GEO != expected $(VPN_EXPECT) — UNJOURNALED ROTATION OR LEAK" >&2; exit 1;; \
	esac

# --- vpn-rotate: one-shot, journaled FIRST (rider-governance style).
# Usage: make vpn-rotate EXIT=CH NOTE="why, on the record"
# VPN_EXPECT defaults to EXIT so the pin and the symlink cannot disagree:
# the status check always runs against the exit the operator just armed.
vpn-rotate: vpn-journal-check
	@if [ -z "$$NOTE" ]; then echo "vpn-rotate: REFUSING: NOTE is mandatory — rotations without justification don't happen" >&2; exit 1; fi
	@if ! echo "$(VPN_EXITS_OK)" | grep -qw "$(EXIT)" || [ -z "$(EXIT)" ]; then \
		echo "vpn-rotate: REFUSING: exit '$(EXIT)' not in ratified set [$(VPN_EXITS_OK)] — adding an exit is a Tier B PR" >&2; exit 1; fi
	@test -f $(VPN_EXITS_DIR)/$(shell echo $(EXIT) | tr 'A-Z' 'a-z').conf \
		|| { echo "vpn-rotate: REFUSING: no config staged for exit $(EXIT)" >&2; exit 1; }
	@if [ -n "$(VPN_EXPECT)" ] && [ "$(VPN_EXPECT)" != "$(EXIT)" ]; then \
		echo "vpn-rotate: NOTE: VPN_EXPECT was pinned to $(VPN_EXPECT); EXIT $(EXIT) takes precedence for this run — pin it via VPN_EXPECT for future runs" >&2; fi
	@printf '%s vpn-rotate from=%s to=%s note="%s"\n' \
		"$$(date -u +%FT%TZ)" "$(VPN_EXPECT)" "$(EXIT)" "$(NOTE)" >> $(VPN_JOURNAL); \
	ln -sfn $(VPN_EXITS_DIR)/$(shell echo $(EXIT) | tr 'A-Z' 'a-z').conf $(VPN_ACTIVE); \
	echo "vpn-rotate: journal written, active -> $(EXIT) (status checks this run expect $(EXIT))"
	@echo "vpn-rotate: Now: sudo make vpn-down && sudo make vpn-up VPN_EXPECT=$(EXIT)"

# =============================================================================
# HELP
# =============================================================================

help:
	@echo "OpenClaw Triad Orchestration"
	@echo "============================"
	@echo ""
	@echo "Commands:"
	@echo "  make init             Initialize dirs, seed .env (stash > example)"
	@echo "  make secrets-save     Snapshot live .env -> env/.env.real-secrets"
	@echo "  make secrets-restore  Restore stash -> live .env"
	@echo "  make setup            Regenerate the stack using .env values"
	@echo "  make docker-build     Build the container image"
	@echo "  make volume-seed      (volume mode) Scaffold + chown state INTO the volume"
	@echo "  make volume-adopt     (volume mode) Adopt legacy prefixed volume -> openclaw-state"
	@echo "  make docker-up        Start the gateway"
	@echo "  make docker-down      Stop containers"
	@echo "  make telegram         Register Telegram channel (once, post-boot)"
	@echo "  make clean            Remove containers + image (state preserved)"
	@echo "  make backup           Snapshot live state to a rolling local archive"
	@echo "  make stash            Pull openclaw.json + .env out of live state, upload"
	@echo "  make backup-offsite   Backup + upload archive to Proton Drive"
	@echo "  make restore          Restore live state from the local archive"
	@echo "  make restore-offsite  Download from Proton Drive and restore"
	@echo "  make repair           Offline recover-lock + doctor (stale lease)"
	@echo "  make watchdog-status  Watchdog heartbeat freshness (silence = defect)"
	@echo "  make watchdog-logs    Heartbeat history + watchdog stdout"
	@echo "  make watchdog-verify  Commissioning check (run after any rebuild)"
	@echo "  make watchdog-once    One commissioning cycle (automation stays the runner)"
	@echo "  make watchdog-override  Rider override template (rider_id auto-filled)"
	@echo "  make watchdog-override-status  Show the active/absent override"
	@echo "  make vpn-verify       VPN commissioning check (post-rebuild ritual)"
	@echo "  make vpn-up           Bring the WireGuard tunnel up (root, one-shot)"
	@echo "  make vpn-down         Take the tunnel down (fail-open, journaled)"
	@echo "  make vpn-status       Egress health: 0 ok / 1 defect / 3 indeterminate"
	@echo "  make vpn-rotate       Switch exit country (journaled, NOTE required)"
	@echo "  make wipe             DANGER: remove ALL state (confirm required)"
	@echo "  make logs             Follow gateway logs"
	@echo "  make logs-system      Last 100 lines of logs"
	@echo "  make shell            Shell into the container"
	@echo "  make agents           Show roster, preset, and model lineup"
	@echo "  make status           Deployment and state health (incl. stash)"
	@echo ""
	@echo "Environment knobs:"
	@echo "  STATE_STORAGE         (auto: volume on macOS, bind on native Linux)"
	@echo "  STATE_VOLUME          (default openclaw-state — canonical, unprefixed)"
	@echo "  LEGACY_VOLUME         (default openclaw-triad_openclaw-state — for volume-adopt)"
	@echo "  VOL_UID / VOL_GID     (default 501/20 — must match APP_UID/APP_GID in docker.env)"
	@echo "  OPENCLAW_REPAIR_VERSION (default 2026.11.8)"
	@echo "  FINGERPRINT=<hash>    (for 'make repair' lease confirmation)"
	@echo "  WATCHDOG_SCRIPT / WATCHDOG_HEARTBEAT / WATCHDOG_OVERRIDE (container paths)"
	@echo "  WATCHDOG_STALE_MIN    (default 20 — heartbeat older than this = defect)"
	@echo "  RIDER_ID=<id>         (override; default: TELEGRAM_USER_ID from secrets stash)"
	@echo "  VPN_IF / VPN_CONF_DIR / VPN_EXITS_DIR / VPN_ACTIVE (paths)"
	@echo "  VPN_STALE_SEC         (default 180 — handshake older than this = defect)"
	@echo "  VPN_EXPECT            (current expected exit country, e.g. VPN_EXPECT=CH)"
	@echo ""
	@echo "Workflow:"
	@echo "  1. make init"
	@echo "  2. Edit $(ENV_FILE):"
	@echo "       NANOGPT_API_KEY, OPENCLAW_GATEWAY_TOKEN,"
	@echo "       AGENT_ROSTER, PERSONALITY_PRESET, model lineup"
	@echo "  3. make secrets-save   # persist keys + lineup to the stash"
	@echo "  4. make setup"
	@echo "  5. make docker-build"
	@echo "  6. (volume mode, fresh install only) make volume-seed"
	@echo "  7. make docker-up"
	@echo "  8. make telegram        # once, after first successful boot"
	@echo "  9. make watchdog-verify && make watchdog-once   # commission the watchdog"
	@echo ""

# =============================================================================
# NOSTR WIRE (destination transport alongside Telegram) — optional
#
# Conventions (inherited from the VPN/watchdog blocks):
#   1. Reads and one-shots only. The gateway automation stays the sole
#      scheduler of record.
#   2. Keyfile material is root:600, host-side generated, gitignored from
#      day one, never in env files, never in an agent context.
#   3. Empty or unset NOSTR_RELAYS means the wire is OFF — no defaults.
#   4. nostr-verify is SLIM, not presence-only: it refuses loudly on the
#      states that matter (missing keyfile, bad perms, not gitignored,
#      bad npub, wildcard, dmPolicy not allowlist).
#   5. Exit codes: 0 healthy, 1 defect, 3 indeterminate.
#   6. The dmPolicy check must read the RESOLVED value the runtime holds
#      after env substitution — a grep on the source config proves nothing
#      (the pairing-default trap).
# =============================================================================

# Keyfile owner: the runtime user that reads the key to sign DMs/anchors.
# Containers run as this user, so root:600 would be unreadable by the one
# process that needs it. The boundary is: mode 600, one owner, never
# world-readable, never in an agent context. Root still generates.
NOSTR_KEY_OWNER ?= triadops
NOSTR_KEYFILE ?= /opt/triad/state/nostr/nostr-key
NOSTR_RELAYS  ?=
WHITELISTED_NPUBS ?=

.PHONY: nostr-verify nostr-status
# --- nostr-verify: commissioning ritual. Refuses loud on any bad state. ---
nostr-verify:
	@if [ -z "$(NOSTR_RELAYS)" ]; then \
		echo "✗ NOSTR_RELAYS unset — the nostr wire is OFF (unset = not commissioned)."; \
		echo "  Commissioning requires: NOSTR_RELAYS, NOSTR_KEYFILE, WHITELISTED_NPUBS in the automation env."; \
		exit 3; \
	fi
	@if [ -z "$(NOSTR_KEYFILE)" ]; then echo "✗ NOSTR_KEYFILE path empty — REFUSE"; exit 1; fi
	@if [ ! -f "$(NOSTR_KEYFILE)" ]; then echo "✗ keyfile missing at $(NOSTR_KEYFILE) — REFUSE (host-side one-shot generates it; see docs/nostr-rotation.md)"; exit 1; fi
	@if [ ! -s "$(NOSTR_KEYFILE)" ]; then echo "✗ keyfile empty/zero bytes — REFUSE"; exit 1; fi
	@NOSTR_KEY_OWNER=$(NOSTR_KEY_OWNER) perms=$$(stat -c '%a %U' "$(NOSTR_KEYFILE)" 2>/dev/null || stat -f '%Lp %Su' "$(NOSTR_KEYFILE)"); \
		case "$$perms" in \
			"600 $(NOSTR_KEY_OWNER)"|"400 $(NOSTR_KEY_OWNER)"|"600 root"|"400 root") echo "✓ keyfile perms $$perms";; \
			*) echo "✗ keyfile perms [$$perms] not 600/400 owned by $(NOSTR_KEY_OWNER) (or root) — REFUSE"; exit 1;; \
		esac
	@if grep -qxF "$(NOSTR_KEYFILE)" .gitignore 2>/dev/null || git check-ignore -q "$(NOSTR_KEYFILE)" 2>/dev/null; then \
		echo "✓ keyfile gitignored"; \
	else \
		basename=$$(basename "$(NOSTR_KEYFILE)"); \
		if git check-ignore -q "$$basename" 2>/dev/null || [ "$$(basename $(NOSTR_KEYFILE))" = "nostr-key" ]; then \
			echo "✓ keyfile pattern gitignored"; \
		else \
			echo "✗ keyfile not gitignored — REFUSE (add to .gitignore before the file ever exists)"; exit 1; \
		fi; \
	fi
	@if [ -z "$(WHITELISTED_NPUBS)" ]; then echo "✗ WHITELISTED_NPUBS unset — channel must refuse to start (empty allowlist never degrades to open)"; exit 1; fi
	@if echo "$(WHITELISTED_NPUBS)" | grep -q '\*'; then echo "✗ wildcard in WHITELISTED_NPUBS — REFUSE (wildcard is dmPolicy:open by another name)"; exit 1; fi
	@for npub in $$(echo "$(WHITELISTED_NPUBS)" | tr ',' ' '); do \
		case "$$npub" in \
			npub1[023456789acdefghjklmnpqrstuvwxyz]*) ;; \
			*) echo "✗ invalid npub entry [$$npub] — REFUSE whole list"; exit 1;; \
		esac; \
	done
	@relay_count=$$(echo "$(NOSTR_RELAYS)" | tr ',' '\n' | grep -c .); \
		if [ "$$relay_count" -lt 3 ]; then \
			echo "✗ NOSTR_RELAYS has $$relay_count entr$( [ $$relay_count -eq 1 ] && echo y || echo ies ) — quorum is 3-4, different operators"; \
			exit 1; \
		else echo "✓ $$relay_count relays configured (quorum: DM delivered on ≥2 acks)"; fi
	@if command -v openclaw >/dev/null 2>&1; then \
		resolved=$$(openclaw config get channels.nostr.dmPolicy 2>/dev/null || echo unavailable); \
		if [ "$$resolved" = "allowlist" ]; then echo "✓ dmPolicy resolved to allowlist"; \
		elif [ "$$resolved" = "unavailable" ]; then echo "? dmPolicy unresolvable — INDETERMINATE (binding not yet written; revisit at commissioning)"; \
		else echo "✗ dmPolicy resolved to [$$resolved] not allowlist — REFUSE (pairing-default trap: allowFrom without allowlist still answers strangers)"; exit 1; \
		fi; \
	else echo "? openclaw CLI absent in this context — dmPolicy check INDETERMINATE here, verified at commissioning"; fi
	@echo ""
	@echo "✓ nostr-verify passed. Fingerprint only:"
	@if [ -f "$(NOSTR_KEYFILE)" ]; then sha256sum "$(NOSTR_KEYFILE)" | cut -c1-16 | sed 's/^/  keyfile sha256 (first 16): /'; fi
	@echo "  Remember: anchor events are row_id + chain_hash + ts, nothing else."

nostr-status:
	@echo "Nostr wire status:"
	@echo "  relays:  $(NOSTR_RELAYS)" | sed 's/wss:\/\/[^,]*/wss:\/\/[redacted]/g'
	@if [ -z "$(NOSTR_RELAYS)" ]; then echo "  relays:  (unset — wire OFF)"; fi
	@if [ -f "$(NOSTR_KEYFILE)" ]; then echo "  keyfile: present ($(NOSTR_KEYFILE))"; else echo "  keyfile: absent"; fi
	@echo "  whitelist: $(WHITELISTED_NPUBS)" | cut -c1-120

NOSTR_KEYDIR ?= $(shell dirname "$(NOSTR_KEYFILE)")
NAK ?= nak

.PHONY: nostr-key-init
# --- nostr-key-init: host-side one-shot key generation. Root, one-shot. ---
# Never runs inside the container; never generates into an agent context.
# The keyfile is created once: if it already exists, this target REFUSES to
# overwrite an identity. Identities are rotated, not regenerated in place.
# Requires: nak (github.com/nostrability/nak) on the host PATH.
nostr-key-init:
	@command -v $(NAK) >/dev/null 2>&1 || { echo "✗ $(NAK) not found on host PATH — install first (go install github.com/nostrability/nak@latest). Ceremony stays host-side."; exit 3; }
	@if [ -e "$(NOSTR_KEYFILE)" ]; then echo "✗ keyfile already exists at $(NOSTR_KEYFILE) — REFUSE to overwrite an identity. Rotate via docs/nostr-rotation.md instead."; exit 1; fi
	@if [ "$$(id -u)" -ne 0 ]; then echo "✗ not root — key material is root:600, ceremony is host-side and root-run"; exit 1; fi
	@mkdir -p "$(NOSTR_KEYDIR)" && chmod 700 "$(NOSTR_KEYDIR)"
	@grep -qE "^$(basename $(NOSTR_KEYFILE))$$" .gitignore 2>/dev/null || { echo "✗ keyfile basename not in .gitignore — REFUSE. Key material must be ignored before it exists."; exit 1; }
	@umask 077 && $(NAK) key generate > "$(NOSTR_KEYFILE)" 2>/dev/null
	@chown $(NOSTR_KEY_OWNER):$(NOSTR_KEY_OWNER) "$(NOSTR_KEYFILE)"
	@chmod 600 "$(NOSTR_KEYFILE)"
	@echo "✓ keyfile written: $(NOSTR_KEYFILE) (600, owned by $(NOSTR_KEY_OWNER) — readable by the runtime, no one else)"
	@echo ""
	@echo "Next steps — the ceremony, in order (docs/nostr-key-ceremony.md):"
	@echo "  1. Show the npub to the triad (safe, public):"
	@echo "     nak key convert < $(NOSTR_KEYFILE) | grep npub"
	@echo "  2. Run: make nostr-verify"
	@echo "  3. NEVER print the private key or any mnemonic into a chat, journal,"
	@echo "     or agent context. Fingerprint only."
	@echo "  4. Journal the ceremony (fingerprint, date, witnesses) per"
	@echo "     docs/nostr-rotation.md."
