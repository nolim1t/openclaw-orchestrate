#!/usr/bin/env bash
#
# rebuild-openclaw.sh (v1.5)
# One-command, from-scratch rebuild of the OpenClaw triad stack.
#
#
# CHANGELOG v1.6 (vs v1.5) — "volume era"
#   - Portable sed: GNU (Linux) and BSD (macOS) -i both work via si() shim.
#     v1.5 used `sed -i ''` which GNU sed rejects ('' is read as a filename).
#   - NEW Phase 1.5: `make backup` BEFORE any teardown — the state dir now
#     holds a living trading committee, not disposable scaffolding.
#   - Storage-aware heals + inspection points 18/19: the generated compose
#     must match STATE_STORAGE (volume on macOS, bind on Linux), and in
#     volume mode the volume must exist and be seeded.
#   - Legacy-volume adoption hint: openclaw-triad_openclaw-state (the
#     project-prefixed volume from the override-era fix) -> openclaw-state.
#   - Post-boot help now teaches `make repair` (stale lease) instead of the
#     obsolete bind-mount doctor invocation.
#

# CHANGELOG v1.5 (vs v1.4) — "match generator v3.3"
#   - NEW heals, matching what the v3.3 generator emits:
#       * .tmp tmpfs + TMPDIR in compose (read_only fs requires a real
#         private temp root; /tmp fallback denial killed boots once).
#       * agents.ownership "explicit" in config (schema requirement for
#         multi-agent rosters).
#       * Schema-ghost strip: theme:/role:/bindings/swarm lines removed
#         (v3.1-and-older generators emitted them; the runtime rejects).
#   - Inspection grown 14 -> 17 points: tmpfs/TMPDIR, ownership,
#     schema-ghost absence, and (nanogpt era) model catalog/reference
#     consistency — every TRIAD_*_MODEL / AGENT_*_MODEL / UTILITY_MODEL
#     reference must appear in NANOGPT_MODEL_CATALOG.
#   - Reads the model lineup from .env for the inspection (env-driven
#     models arrived with generator v3.3).
#
# CHANGELOG v1.4 — strips json:ro mounts from generated compose; asserts
#   openclaw.json is a regular file; version-marker grep matches v3.x.
# CHANGELOG v1.3 — nanogpt-era self-heals (provider block, bare ids,
#   prefixed refs, sandbox off, systemAgent); mem_limit 3g.
# CHANGELOG v1.2 — BASE_IMAGE forced node:24-slim across all surfaces.
# CHANGELOG v1.1 — pinned-tag fetch; roster contamination inspection.
# CHANGELOG v1.0 — backup -> teardown -> regenerate -> inspect -> build -> boot.
#
# USAGE:
#   ./rebuild-openclaw.sh              # standard rebuild (keeps colima VM)
#   ./rebuild-openclaw.sh --fresh-vm   # also delete + recreate the colima VM
#   ./rebuild-openclaw.sh --no-build   # tear down + generate + validate only
#   ./rebuild-openclaw.sh --yes        # skip the confirmation prompt
#
# FETCH BEHAVIOUR (env-tunable):
#   OPENCLAW_PINNED_TAG=v1.0   # GitHub tag to pull recipe from (default now v1.1.2)
#   OPENCLAW_FETCH_MODE=auto|always|never
#
set -euo pipefail

###############################################################################
# CONFIG
###############################################################################

ORCHESTRATE_DIR="${OPENCLAW_ORCHESTRATE_DIR:-${HOME}/openclaw-orchestrate}"
STATE_DIR="${OPENCLAW_STATE_DIR:-${HOME}/.openclaw}"
ENV_FILE="${STATE_DIR}/.env"
BACKUP_DIR="${HOME}"
SCRIPTS_DIR="${ORCHESTRATE_DIR}/scripts"
SETUP_SCRIPT="${SCRIPTS_DIR}/setup-openclaw-triad.sh"
MAKEFILE_PATH="${ORCHESTRATE_DIR}/Makefile"

# --- Pinned recipe fetching -------------------------------------------------
# Rider directive 2026-12-11T03:19Z: bump the default pinned tag to v1.1.2 —
# that is the tag the next merge will carry (PR #11 + pending fixes).
PINNED_TAG="${OPENCLAW_PINNED_TAG:-v1.1.3}"
FETCH_REPO_BASE="https://raw.githubusercontent.com/nolim1t/openclaw-orchestrate/refs/tags/${PINNED_TAG}"
FETCH_MODE="${OPENCLAW_FETCH_MODE:-auto}"   # auto | always | never

# --- Runtime guardrails ------------------------------------------------------
FORCED_BASE_IMAGE="node:24-slim"
MEM_LIMIT_DESIRED="${OPENCLAW_MEM_LIMIT:-3g}"
DEFAULT_CONTAINER_STATE_DIR="/home/openclaw/.openclaw"
APP_UID_ACTUAL="$(id -u)"
APP_GID_ACTUAL="$(id -g)"

FRESH_VM=false
DO_BUILD=true
ASSUME_YES=false

STALE_PATTERNS='BASE_IMAGE=python'
DEFAULT_ROSTER_RE='clawdia|clawdio|arbiter'

###############################################################################
# HELPERS
###############################################################################

# si — portable in-place sed (v1.6). GNU sed treats `sed -i ''` as a file
# named ''; BSD sed requires the empty arg. Detect once, dispatch always.
si() {
    if sed --version >/dev/null 2>&1; then
        sed -i "$@"
    else
        sed -i '' "$@"
    fi
}
# detect_state_storage — v3.4 contract: volume on macOS, bind on Linux.
detect_state_storage() {
    case "$(uname -s)" in
        Darwin) echo "volume" ;;
        *)      echo "bind"   ;;
    esac
}
step() { printf '\n\033[1m▸ %s\033[0m\n' "$1"; }
ok()   { printf '   [ok] %s\n' "$1"; }
warn() { printf '   [!!] %s\n' "$1"; }
die()  { printf '\n   [FAIL] %s\n\n' "$1" >&2; exit 1; }

confirm() {
    local answer
    printf '%s [y/N]: ' "$1"
    read -r answer
    [[ "$answer" == "y" || "$answer" == "Y" || "$answer" == "yes" ]] || die "Aborted by user"
}

usage() {
    cat << 'USAGEEOF'
Usage: ./rebuild-openclaw.sh [OPTIONS]

Options:
  --fresh-vm    Delete and recreate the colima VM (virgin Docker estate).
  --no-build    Tear down + regenerate + validate, but skip build/boot.
  --yes         Skip the confirmation prompt.
  --help        This message.

Environment:
  OPENCLAW_PINNED_TAG   GitHub tag for Makefile + generator (default v1.0).
  OPENCLAW_FETCH_MODE   auto (default) | always | never
  OPENCLAW_MEM_LIMIT    Container mem_limit to enforce (default 3g).

Defence policy (v1.5):
  Beyond base-image forcing, the script self-heals the generated files to
  match generator v3.3's contract: .tmp tmpfs + TMPDIR, ownership "explicit",
  schema-ghost strip (theme/role/bindings/swarm), nanogpt provider wiring,
  bare catalog ids, prefixed refs, sandbox off, systemAgent, mem_limit 3g.
  The seventeen-point inspection verifies all of it BEFORE the build, and
  (nanogpt era) that every model reference exists in NANOGPT_MODEL_CATALOG.

What gets DELETED (irrecoverably):
  - ~/.openclaw/ and running openclaw containers/images
  - with --fresh-vm: the entire colima VM

What gets PRESERVED:
  - ~/.openclaw/.env secrets (backed up first)
  - ~/openclaw-orchestrate/env/.env.real-secrets stash (untouched)
  - ~/openclaw-orchestrate/ local copies (overwritten by pinned tag on fetch)
USAGEEOF
    exit 0
}

fetch_pinned() {
    local remote="$1" dest="$2" kind="$3"
    local url="${FETCH_REPO_BASE}/${remote}"

    [[ "$FETCH_MODE" == "never" ]] && return 1
    command -v curl >/dev/null 2>&1 || { warn "curl not on PATH — cannot fetch"; return 1; }

    if ! curl -fsSL --connect-timeout 15 "$url" -o "${dest}.fetch" 2>/dev/null; then
        rm -f "${dest}.fetch"
        return 1
    fi
    [[ -s "${dest}.fetch" ]] || { rm -f "${dest}.fetch"; return 1; }

    case "$kind" in
        shell)
            bash -n "${dest}.fetch" 2>/dev/null \
                || { rm -f "${dest}.fetch"; warn "fetched script failed bash -n"; return 1; }
            ;;
        makefile)
            grep -q '^docker-build:' "${dest}.fetch" 2>/dev/null \
                || { rm -f "${dest}.fetch"; warn "fetched Makefile lacks docker-build target"; return 1; }
            ;;
    esac

    mv -f "${dest}.fetch" "$dest"
    [[ "$kind" == "shell" ]] && chmod +x "$dest"
    return 0
}

fetch_required() {
    local remote="$1" dest="$2" kind="$3" label="$4"
    if fetch_pinned "$remote" "$dest" "$kind"; then
        ok "${label}: pulled from pinned tag ${PINNED_TAG}"
    elif [[ "$FETCH_MODE" == "always" ]]; then
        die "${label}: fetch from tag ${PINNED_TAG} failed (FETCH_MODE=always)"
    elif [[ -f "$dest" ]]; then
        warn "${label}: fetch failed — using existing LOCAL copy (may be stale!)"
    else
        die "${label}: fetch failed and no local copy exists at ${dest}"
    fi
}

enforce_base_image() {
    local file="$1"
    [[ -f "$file" ]] || return 1
    if grep -E '^BASE_IMAGE=' "$file" >/dev/null 2>&1; then
        si -E 's/^BASE_IMAGE=.*/BASE_IMAGE='"${FORCED_BASE_IMAGE}"'/' "$file"
    else
        echo "BASE_IMAGE=${FORCED_BASE_IMAGE}" >> "$file"
    fi
    if [[ "$(grep -c '^BASE_IMAGE=' "$file")" -gt 1 ]]; then
        local tmp_lines
        tmp_lines="$(grep -v '^BASE_IMAGE=' "$file")"
        { printf '%s\n' "$tmp_lines"; echo "BASE_IMAGE=${FORCED_BASE_IMAGE}"; } > "$file"
        warn "collapsed duplicate BASE_IMAGE lines in $(basename "$file")"
    fi
    return 0
}

# heal_compose_config_mount <docker-compose.yml>
# Belt-over-braces: strip any openclaw.json:ro mount (bind-type mismatch).
heal_compose_config_mount() {
    local cmp="$1" stripped=0
    if [[ -f "$cmp" ]] && grep -q 'openclaw.json:ro' "$cmp"; then
        si '/openclaw.json:ro/d' "$cmp"
        stripped=1
    fi
    return "$stripped"
}

# heal_compose_tmp <docker-compose.yml> <uid> <gid>   (v1.5)
# read_only container: runtime needs a REAL private temp dir. Ensure both
# the /home/openclaw/.tmp tmpfs and the TMPDIR/TMP env are wired.
heal_compose_tmp() {
    local cmp="$1" uid="$2" gid="$3" healed=0

    if grep -q '/home/openclaw/.tmp:' "$cmp"; then
        :
    else
        perl -0pi -e 's|(    tmpfs:\n)|${1}      - /home/openclaw/.tmp:uid=\$\{APP_UID\},gid=\$\{APP_GID\},mode=0700\n|' "$cmp"
        # fall back to literal uid/gid if compose vars weren't interpolated
        grep -q '/home/openclaw/.tmp:' "$cmp" \
            || si "/tmpfs:/a\\
      - /home/openclaw/.tmp:uid=${uid},gid=${gid},mode=0700" "$cmp"
        healed=$((healed + 1))
    fi

    if grep -q 'TMPDIR: /home/openclaw/.tmp' "$cmp"; then
        :
    else
        si 's|      OPENCLAW_CONFIG_PATH: ${CONTAINER_STATE_DIR}/openclaw.json|&\n      TMPDIR: /home/openclaw/.tmp\n      TMP: /home/openclaw/.tmp|' "$cmp"
        healed=$((healed + 1))
    fi
    return "$healed"
}

# heal_ownership_explicit <openclaw.json>   (v1.5)
heal_ownership_explicit() {
    local cfg="$1"
    grep -q 'ownership:' "$cfg" && return 1
    si 's/^  agents: {$/  agents: {\n    ownership: "explicit",/' "$cfg"
    grep -q 'ownership:' "$cfg"
}

# heal_schema_ghosts <openclaw.json>   (v1.5)
# Strip the keys the runtime schema rejected on 2026-11-07 (they arrived
# from v3.1-and-older generators): theme:/role: lines, the bindings array,
# and the root swarm key — each WITH the comma that precedes it where the
# item ends its block, so no dangling commas survive.
heal_schema_ghosts() {
    local cfg="$1" healed=0

    if grep -qE '^\s+(theme|role): "' "$cfg"; then
        si -E '/^[[:space:]]+(theme|role): "/d' "$cfg"
        healed=$((healed + 1))
    fi
    if grep -q 'bindings:' "$cfg"; then
        perl -0pi -e 's/    \},\n    bindings: \[[^\]]*\]\n/    }\n/s' "$cfg"
        grep -q 'bindings:' "$cfg" && { si '/bindings:/d' "$cfg"; warn "bindings strip needed a blunt pass — check trailing commas"; }
        healed=$((healed + 1))
    fi
    if grep -q 'swarm:' "$cfg"; then
        perl -0pi -e 's/  \},\n  swarm: (?:false|true)\n/  }\n/s' "$cfg"
        grep -q 'swarm:' "$cfg" && { si '/swarm:/d' "$cfg"; warn "swarm strip needed a blunt pass — check trailing commas"; }
        healed=$((healed + 1))
    fi
    return "$healed"
}

# inject_nanogpt_provider <openclaw.json> — idempotent.
inject_nanogpt_provider() {
    local cfg="$1"
    grep -q 'providers: {' "$cfg" && return 1

    local block
    block=$(cat << 'BLKEOF'
models: {
  mode: "merge",
  providers: {
    nanogpt: {
      baseUrl: "https://nano-gpt.com/api/v1",
      apiKey: "${NANOGPT_API_KEY}",
      api: "openai-completions",
      models: [
        { id: "anthropic/claude-sonnet-4-6", name: "Claude Sonnet 4.6" },
        { id: "anthropic/claude-opus-4-6", name: "Claude Opus 4.6" },
        { id: "openai/gpt-5.4-mini", name: "GPT-5.4 Mini" }
      ]
    }
  }
},
BLKEOF
)
    { head -n 1 "$cfg"; printf '%s\n' "$block"; tail -n +2 "$cfg"; } > "${cfg}.new" \
        && mv "${cfg}.new" "$cfg"
    grep -q 'providers: {' "$cfg"
}

# heal_model_refs <openclaw.json> — catalog ids bare, refs prefixed. Idempotent.
heal_model_refs() {
    local cfg="$1" healed=0

    if grep -q 'id: "nanogpt/' "$cfg"; then
        si 's/id: "nanogpt\//id: "/g' "$cfg"
        healed=$((healed + 1))
    fi

    local pat
    for pat in 'primary: "anthropic/' 'primary: "openai/' \
               'utilityModel: "anthropic/' 'utilityModel: "openai/' \
               'fallbacks: ["anthropic/' 'fallbacks: ["openai/' \
               'primary: "deepseek/' 'primary: "z-ai/' \
               'utilityModel: "deepseek/' 'utilityModel: "z-ai/' \
               'fallbacks: ["deepseek/' 'fallbacks: ["z-ai/'; do
        if grep -qF "${pat}" "$cfg"; then
            local repl
            repl="$(printf '%s' "$pat" | sed 's|\(["[]\)|\1nanogpt/|')"
            si "s|${pat}|${repl}|g" "$cfg"
            healed=$((healed + 1))
        fi
    done
    return "$healed"
}

# heal_sandbox_off <openclaw.json>
heal_sandbox_off() {
    local cfg="$1"
    if grep -q 'sandbox: { mode: "all"' "$cfg"; then
        si 's/sandbox: { mode: "all", scope: "agent", workspaceAccess: "none" }/sandbox: { mode: "off" }/' "$cfg"
        si '/sandbox/s/mode: "all"/mode: "off"/g' "$cfg"
        return 0
    fi
    return 1
}

# inject_system_agent <openclaw.json> <first-roster-name> — idempotent.
inject_system_agent() {
    local cfg="$1" first="$2"
    grep -q 'systemAgent' "$cfg" && return 1

    awk -v agent="$first" '
        {
            if (!done && $0 ~ /defaults: *\{/ && (ctx || $0 ~ /agents: *\{/)) {
                line = $0
                match(line, /^ */)
                sp = substr(line, RSTART, RLENGTH)
                print line
                printf "%ssystemAgent: { agentId: \"%s\" },\n", sp, agent
                done = 1
                next
            }
            if ($0 ~ /agents: *\{/) ctx = 1
            print
        }
    ' "$cfg" > "${cfg}.new" && mv "${cfg}.new" "$cfg"

    grep -q 'systemAgent' "$cfg"
}

###############################################################################
# ARGUMENTS
###############################################################################

while [[ $# -gt 0 ]]; do
    case "$1" in
        --fresh-vm) FRESH_VM=true; shift ;;
        --no-build) DO_BUILD=false; shift ;;
        --yes|-y)   ASSUME_YES=true; shift ;;
        --help|-h)  usage ;;
        *) die "Unknown option: $1 (try --help)" ;;
    esac
done

###############################################################################
# PHASE 0 — PREFLIGHT + PINNED-RECIPE FETCH
###############################################################################

step "Preflight: fetching pinned recipe (tag ${PINNED_TAG})"

[[ -d "$ORCHESTRATE_DIR" ]] || mkdir -p "$ORCHESTRATE_DIR"
[[ -d "$SCRIPTS_DIR" ]]     || mkdir -p "$SCRIPTS_DIR"

fetch_required "Makefile"                        "$MAKEFILE_PATH" "makefile" "Makefile"
fetch_required "scripts/setup-openclaw-triad.sh" "$SETUP_SCRIPT"  "shell"   "Generator script"

bash -n "$SETUP_SCRIPT" || die "Setup script fails syntax check — fetch produced garbage or local copy is broken."
GEN_VERSION="$(grep -oE 'v[0-9]+\.[0-9]+' "$SETUP_SCRIPT" | head -1)"
ok "Generator syntax OK (version marker: ${GEN_VERSION:-unknown})"

if grep -q 'set -a && . ' "$MAKEFILE_PATH"; then
    ok "Makefile is .env-aware"
else
    die "Makefile does NOT source .env (old v1) — roster/preset/models would be dropped."
fi

command -v docker >/dev/null 2>&1 || die "docker CLI not found on PATH"
command -v colima >/dev/null 2>&1 || warn "colima CLI not found (skipping VM management)"

step "Confirm the destruction"
printf '  Recipe source:        %s (mode: %s)\n' "tag ${PINNED_TAG}" "$FETCH_MODE"
printf '  State dir to delete:   %s\n' "$STATE_DIR"
printf '  Colima VM wiped too:   %s\n' "$FRESH_VM"
printf '  Secrets backed up to:  %s\n' "${BACKUP_DIR}/openclaw-env-backup-<date>"
printf '  Forced base image:     %s (tag defaults NOT trusted)\n' "$FORCED_BASE_IMAGE"
printf '  Mem limit enforced:    %s\n' "$MEM_LIMIT_DESIRED"
printf '  Model wiring:          nanogpt provider + ref hygiene + catalog check (self-healed)\n'
echo
[[ "$ASSUME_YES" == "true" ]] || confirm "Proceed with complete rebuild?"

###############################################################################
# PHASE 1 — SECRETS BACKUP
###############################################################################

step "Backing up secrets"

BACKUP_FILE="${BACKUP_DIR}/openclaw-env-backup-$(date +%Y-%m-%d)"

if [[ -f "$ENV_FILE" ]]; then
    cp "$ENV_FILE" "$BACKUP_FILE"
    chmod 600 "$BACKUP_FILE"
    ok "Secrets saved to ${BACKUP_FILE} ($(wc -c < "$BACKUP_FILE" | tr -d ' ') bytes)"
else
    # Stash fallback: if the state .env is gone but the orchestration stash
    # exists, restore IT so the roster/models ride along (Makefile v3.1).
    STASH="${ORCHESTRATE_DIR}/env/.env.real-secrets"
    if [[ -f "$STASH" ]]; then
        mkdir -p "$STATE_DIR"
        cp "$STASH" "$ENV_FILE"
        chmod 600 "$ENV_FILE"
        cp "$ENV_FILE" "$BACKUP_FILE"
        chmod 600 "$BACKUP_FILE"
        ok "State .env absent — restored from stash ${STASH} and backed up"
    else
        warn "No .env and no stash — you will need to fill in keys after generation"
        BACKUP_FILE=""
    fi
fi

###############################################################################
# PHASE 1.5 — BACK UP LIVE STATE BEFORE TEARDOWN (v1.6)
# The state is a trading committee now: journals, ledgers, calibration.
# Teardown without a backup is not an acceptable mode of failure.
###############################################################################

step "Backing up live state (make backup)"

if ( cd "$ORCHESTRATE_DIR" && make backup ) >/dev/null; then
    ok "Live state archived to ${HOME}/openclaw-backups/"
else
    warn "make backup failed (fresh install, or no state yet)"
    [[ "$ASSUME_YES" == "true" ]] || confirm "Continue WITHOUT a live-state backup?"
    warn "Continuing without state backup at operator request"
fi


###############################################################################
# PHASE 2 — STOP EVERYTHING
###############################################################################

step "Stopping containers"

if [[ -f "${STATE_DIR}/docker-compose.yml" ]]; then
    ( cd "$STATE_DIR" && docker compose --env-file docker.env down ) \
        && ok "Containers stopped" \
        || warn "Compose down failed (continuing — will be deleted anyway)"
else
    ok "No compose file (nothing to stop)"
fi

docker rm -f openclaw-triad >/dev/null 2>&1 || true
docker rmi openclaw-triad:local >/dev/null 2>&1 || true

if [[ "$FRESH_VM" == "true" ]] && command -v colima >/dev/null 2>&1; then
    step "Recreating colima VM (virgin Docker estate)"
    colima stop >/dev/null 2>&1 || true
    colima delete --force || warn "colima delete failed — continuing"
    colima start --cpu 4 --memory 6 || die "colima start failed"
    ok "Fresh VM running (4 CPU / 6GB — headroom for the Node runtime at 3g limit)"
else
    ok "Keeping existing colima VM (use --fresh-vm to nuke it too)"
fi

docker info >/dev/null 2>&1 || die "Docker daemon not reachable — is colima running? (colima start)"
ok "Docker daemon responsive"

###############################################################################
# PHASE 3 — FLATTEN THE STATE DIR
###############################################################################

step "Removing state directory: ${STATE_DIR} (host-side artifacts)"

if [[ -d "$STATE_DIR" ]]; then
    if [[ "$(detect_state_storage)" == "volume" ]] \
       && docker volume inspect openclaw-state >/dev/null 2>&1; then
        ok "Live state is volume-backed (openclaw-state) — deleting HOST dir only;"
        ok "runtime databases, journals and ledgers SURVIVE in the volume."
    else
        warn "Bind mode: deleting the host dir deletes ALL live state (backup taken above)."
    fi
    rm -rf "$STATE_DIR"
else
    ok "No state directory existed"
fi

###############################################################################
# PHASE 4 — RESTORE SECRETS, SCRUB, THEN FORCE CRITICAL VALUES
###############################################################################

step "Restoring secrets, scrubbing stale overrides, forcing critical values"

mkdir -p "$STATE_DIR"

if [[ -n "$BACKUP_FILE" && -f "$BACKUP_FILE" ]]; then
    cp "$BACKUP_FILE" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    ok "Secrets restored to ${ENV_FILE}"
else
    touch "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    warn "Empty .env created — fill in NANOGPT_API_KEY after generation"
fi

if grep -E '^BASE_IMAGE=' "$ENV_FILE" >/dev/null 2>&1; then
    si '/^BASE_IMAGE=/d' "$ENV_FILE"
    ok "Scrubbed existing BASE_IMAGE lines from .env"
fi
enforce_base_image "$ENV_FILE"
ok "BASE_IMAGE forced to ${FORCED_BASE_IMAGE} in .env"

if ! grep -E '^OPENCLAW_GATEWAY_TOKEN=..+' "$ENV_FILE" >/dev/null 2>&1; then
    echo "OPENCLAW_GATEWAY_TOKEN=$(openssl rand -hex 32)" >> "$ENV_FILE"
    ok "Generated fresh OPENCLAW_GATEWAY_TOKEN"
else
    ok "OPENCLAW_GATEWAY_TOKEN present"
fi

if ! grep -E '^AGENT_ROSTER=..+' "$ENV_FILE" >/dev/null 2>&1; then
    echo "AGENT_ROSTER=seer,guardian,sage" >> "$ENV_FILE"
    warn "AGENT_ROSTER was empty — defaulted to seer,guardian,sage"
else
    ok "AGENT_ROSTER present: $(grep -E '^AGENT_ROSTER=' "$ENV_FILE" | cut -d= -f2)"
fi
ROSTER_CHECK="$(grep -E '^AGENT_ROSTER=' "$ENV_FILE" | cut -d= -f2)"
ROSTER_FIRST="$(echo "$ROSTER_CHECK" | cut -d, -f1 | tr -d ' ')"

if ! grep -E '^PERSONALITY_PRESET=..+' "$ENV_FILE" >/dev/null 2>&1; then
    echo "PERSONALITY_PRESET=mystic" >> "$ENV_FILE"
    ok "PERSONALITY_PRESET defaulted to mystic"
fi

# Model lineup (env-driven since generator v3.3) — surfaced for inspection.
NANOGPT_MODEL_CATALOG_VAL="$(grep -E '^NANOGPT_MODEL_CATALOG=' "$ENV_FILE" | cut -d= -f2 || true)"

NANOGPT_ERA=false
if grep -E '^NANOGPT_API_KEY=..+' "$ENV_FILE" >/dev/null 2>&1; then
    NANOGPT_ERA=true
    ok "NANOGPT_API_KEY present — model-wiring heals will apply"
else
    warn "NANOGPT_API_KEY missing/empty — model checks skipped; fill key after generation"
fi

###############################################################################
# PHASE 5 — GENERATE THE STACK
###############################################################################

step "Generating stack via make setup"

( cd "$ORCHESTRATE_DIR" && make setup ) || die "make setup failed — inspect output above"
ok "Generation complete"

###############################################################################
# PHASE 5.5 — SELF-HEAL GENERATED FILES (do NOT trust tag defaults)
###############################################################################

step "Self-healing generated files against tag defaults"

HEALED=0
CFG_FILE="${STATE_DIR}/openclaw.json"
COMPOSE_FILE="${STATE_DIR}/docker-compose.yml"
DOCKER_ENV_FILE="${STATE_DIR}/docker.env"

# 5.5.1 docker.env: the file compose ACTUALLY interpolates from.
if [[ -f "$DOCKER_ENV_FILE" ]]; then
    if grep -E '^BASE_IMAGE=' "$DOCKER_ENV_FILE" >/dev/null 2>&1; then
        CUR_BASE="$(grep -m1 '^BASE_IMAGE=' "$DOCKER_ENV_FILE" | cut -d= -f2)"
        if [[ "$CUR_BASE" != "$FORCED_BASE_IMAGE" ]]; then
            enforce_base_image "$DOCKER_ENV_FILE"
            warn "docker.env healed: BASE_IMAGE ${CUR_BASE} -> ${FORCED_BASE_IMAGE}"
            HEALED=$((HEALED + 1))
        else
            ok "docker.env BASE_IMAGE already ${FORCED_BASE_IMAGE}"
        fi
    else
        enforce_base_image "$DOCKER_ENV_FILE"
        warn "docker.env had no BASE_IMAGE — pinned ${FORCED_BASE_IMAGE} defensively"
        HEALED=$((HEALED + 1))
    fi
else
    warn "docker.env not found after generation — generator layout changed?"
fi

# 5.5.1b compose: strip the redundant/harmful per-file config mount.
if [[ -f "$COMPOSE_FILE" ]]; then
    if heal_compose_config_mount "$COMPOSE_FILE"; then
        warn "docker-compose.yml healed: removed openclaw.json:ro mount (parent bind delivers config)"
        HEALED=$((HEALED + 1))
    else
        ok "compose has no redundant openclaw.json:ro mount"
    fi
else
    warn "docker-compose.yml not found after generation — generator layout changed?"
fi

# 5.5.1c config regular-file assertion: catches the config-shaped-directory
# ghost (image-side OR host-side) before the build burns time.
if [[ -f "$CFG_FILE" && ! -d "$CFG_FILE" ]]; then
    ok "openclaw.json is a regular file"
elif [[ -d "$CFG_FILE" ]]; then
    rm -rf "$CFG_FILE"
    die "openclaw.json was a config-shaped DIRECTORY — removed; rerun the rebuild"
else
    die "openclaw.json not found after generation — generator output layout changed"
fi

# 5.5.2 compose / Dockerfile python ghosts
if [[ -f "$COMPOSE_FILE" ]] && grep -q 'python:3.11-slim' "$COMPOSE_FILE"; then
    si 's/python:3.11-slim/node:24-slim/g' "$COMPOSE_FILE"
    warn "docker-compose.yml healed: replaced hardcoded python base"
    HEALED=$((HEALED + 1))
fi
if grep -q 'python:3.11-slim' "${STATE_DIR}/Dockerfile" 2>/dev/null; then
    si 's/python:3.11-slim/node:24-slim/g' "${STATE_DIR}/Dockerfile"
    warn "Dockerfile healed: replaced hardcoded python base"
    HEALED=$((HEALED + 1))
fi

# 5.5.3 mem_limit (exit 137 = OOM; 1.6GiB rss under the 2g cap).
if [[ -f "$COMPOSE_FILE" ]] && grep -q 'mem_limit:' "$COMPOSE_FILE"; then
    CUR_MEM="$(grep -m1 'mem_limit:' "$COMPOSE_FILE" | awk '{print $2}')"
    if [[ "$CUR_MEM" != "$MEM_LIMIT_DESIRED" ]]; then
        si "s/mem_limit:.*/mem_limit: ${MEM_LIMIT_DESIRED}/" "$COMPOSE_FILE"
        warn "mem_limit healed: ${CUR_MEM} -> ${MEM_LIMIT_DESIRED}"
        HEALED=$((HEALED + 1))
    else
        ok "mem_limit already ${MEM_LIMIT_DESIRED}"
    fi
fi

# 5.5.3b compose .tmp tmpfs + TMPDIR (read_only fs temp-root requirement).
if [[ -f "$COMPOSE_FILE" ]]; then
    TMP_HEALS="$(heal_compose_tmp "$COMPOSE_FILE" "$APP_UID_ACTUAL" "$APP_GID_ACTUAL" || true)"
    if [[ "${TMP_HEALS:-0}" -gt 0 ]]; then
        warn "compose healed: .tmp tmpfs / TMPDIR wiring (${TMP_HEALS} repair(s))"
        HEALED=$((HEALED + TMP_HEALS))
    else
        ok "compose .tmp tmpfs + TMPDIR already wired"
    fi
fi

# 5.5.4 sandbox off (containerized Gateway cannot resolve sandbox binds)
if heal_sandbox_off "$CFG_FILE"; then
    warn "openclaw.json healed: sandbox mode all -> off (container IS the sandbox)"
    HEALED=$((HEALED + 1))
else
    ok "sandbox already off (or absent) in openclaw.json"
fi

# 5.5.4b schema-ghost strip (theme/role/bindings/swarm — v3.1-era emissions).
SCHEMA_HEALS="$(heal_schema_ghosts "$CFG_FILE" || true)"
if [[ "${SCHEMA_HEALS:-0}" -gt 0 ]]; then
    warn "openclaw.json healed: ${SCHEMA_HEALS} schema-ghost strip(s) (theme/role/bindings/swarm)"
    HEALED=$((HEALED + SCHEMA_HEALS))
else
    ok "no schema ghosts (theme/role/bindings/swarm absent)"
fi

# 5.5.4c agents.ownership "explicit" (multi-agent roster requirement).
if heal_ownership_explicit "$CFG_FILE"; then
    warn "openclaw.json healed: ownership -> explicit"
    HEALED=$((HEALED + 1))
else
    ok "agents.ownership already declared"
fi

# 5.5.5 nanogpt model wiring (only in the nanogpt era)
if [[ "$NANOGPT_ERA" == "true" ]]; then
    if inject_nanogpt_provider "$CFG_FILE"; then
        warn "openclaw.json healed: injected models.providers.nanogpt block"
        HEALED=$((HEALED + 1))
    else
        ok "nanogpt provider already present in openclaw.json"
    fi

    REF_HEALS="$(heal_model_refs "$CFG_FILE" || true)"
    if [[ "${REF_HEALS:-0}" -gt 0 ]]; then
        warn "openclaw.json healed: ${REF_HEALS} model-ref/catalog-id repair(s) applied"
        HEALED=$((HEALED + REF_HEALS))
    else
        ok "model refs already correctly prefixed; catalog ids already bare"
    fi
else
    ok "Skipping model-wiring heals (no NANOGPT_API_KEY)"
fi

# 5.5.6 systemAgent: make the TUI land on YOUR first agent
if [[ -n "$ROSTER_FIRST" ]]; then
    if inject_system_agent "$CFG_FILE" "$ROSTER_FIRST"; then
        warn "openclaw.json healed: systemAgent -> ${ROSTER_FIRST} (TUI default slot)"
        HEALED=$((HEALED + 1))
    else
        ok "systemAgent already configured"
    fi
fi

if [[ "$HEALED" -gt 0 ]]; then
    ok "Self-heal complete: ${HEALED} repair(s) applied — generated files now override tag defaults"
else
    ok "No healing needed — generated files already correct"
fi

# 5.5.7 (v1.6) storage-mode alignment: generated compose must match the
# platform contract. Catches a stale generator tag emitting bind on macOS.
DESIRED_STORAGE="$(detect_state_storage)"
if grep -q 'openclaw-state:' "$COMPOSE_FILE"; then
    FOUND_STORAGE="volume"
else
    FOUND_STORAGE="bind"
fi
if [[ "$FOUND_STORAGE" != "$DESIRED_STORAGE" ]]; then
    warn "storage mismatch: compose is ${FOUND_STORAGE}, platform wants ${DESIRED_STORAGE} —"
    warn "re-run 'make setup' with a v3.4+ generator (tag fetch may have pulled an old tag)"
    HEALED=$((HEALED + 1))
else
    ok "compose storage mode matches platform (${DESIRED_STORAGE})"
fi

###############################################################################
# PHASE 6 — SEVENTEEN-POINT INSPECTION (fail-fast BEFORE the expensive build)
###############################################################################

step "Seventeen-point inspection of (healed) generated files"

fail_count=0
soft_warn=0
inspect() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        ok "${desc}"
    else
        warn "${desc} — CHECK FAILED"
        fail_count=$((fail_count + 1))
    fi
}
inspect_absent() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then
        warn "${desc} — CHECK FAILED"
        fail_count=$((fail_count + 1))
    else
        ok "${desc}"
    fi
}

# 1. getent guard present in Dockerfile (macOS GID 20 fix)
inspect "1. Dockerfile has getent group guard" \
    grep -q 'getent group' "${STATE_DIR}/Dockerfile"

# 2. Node base in the Dockerfile
if grep -qE '(FROM node:24-slim)|(ARG BASE_IMAGE=node:24-slim)' "${STATE_DIR}/Dockerfile"; then
    ok "2. Dockerfile resolves to node base image"
else
    warn "2. Dockerfile base is NOT node:24-slim — CHECK FAILED"
    fail_count=$((fail_count + 1))
fi

# 3. No python ANYWHERE in the build chain
PY_GHOST=0
for f in Dockerfile docker.env docker-compose.yml; do
    if [[ -f "${STATE_DIR}/${f}" ]] && grep -q 'python:3.11-slim' "${STATE_DIR}/${f}"; then
        warn "3. python base image found in ${f} — CHECK FAILED"
        PY_GHOST=$((PY_GHOST + 1))
    fi
done
if [[ "$PY_GHOST" -eq 0 ]]; then
    ok "3. No python base ghost in Dockerfile/docker.env/compose"
else
    fail_count=$((fail_count + 1))
fi

# 4. docker.env positively carries the forced node base
inspect "4. docker.env carries BASE_IMAGE=${FORCED_BASE_IMAGE}" \
    grep -q "^BASE_IMAGE=${FORCED_BASE_IMAGE}\$" "$DOCKER_ENV_FILE"

# 5. gateway.mode (schema requirement)
inspect "5. openclaw.json has gateway.mode" \
    grep -q 'gateway: { mode: "local" }' "$CFG_FILE"

# 6. Correct entrypoint
inspect "6. Dockerfile CMD is openclaw gateway" \
    grep -q 'CMD \["openclaw", "gateway"\]' "${STATE_DIR}/Dockerfile"

# 6b. Standalone image-side rm -rf guard in the Dockerfile
inspect "6b. Dockerfile has image-side rm -rf openclaw.json guard" \
    grep -q 'rm -rf "${CONTAINER_STATE_DIR}/openclaw.json"' "${STATE_DIR}/Dockerfile"

# 6c. Compose must NOT contain the redundant per-file config mount
inspect_absent "6c. compose has no openclaw.json:ro mount" \
    grep -q 'openclaw.json:ro' "$COMPOSE_FILE"

# 7. Roster members present; NO default-roster contamination
ok "7. Roster from .env: ${ROSTER_CHECK}"
IFS=',' read -ra CHECK_NAMES <<< "$ROSTER_CHECK"
for name in "${CHECK_NAMES[@]}"; do
    inspect "   - agent '${name}' present in openclaw.json" \
        grep -q "${name}" "$CFG_FILE"
done
if grep -Eq "${DEFAULT_ROSTER_RE}" "$CFG_FILE"; then
    warn "   DEFAULT-ROSTER NAMES in openclaw.json — AGENT_ROSTER not applied!"
    fail_count=$((fail_count + 1))
else
    ok "   No default-roster contamination in config"
fi

# 8. agents/ contains ONLY roster members
if [[ -d "${STATE_DIR}/agents" ]]; then
    orphan_found=false
    for d in "${STATE_DIR}/agents"/*/; do
        [[ -d "$d" ]] || continue
        n="$(basename "$d")"
        if ! echo ",${ROSTER_CHECK}," | grep -q ",${n},"; then
            warn "8. agents/ contains non-roster entry: ${n} (orphan DB)"
            orphan_found=true
        fi
    done
    if [[ "$orphan_found" == "true" ]]; then
        fail_count=$((fail_count + 1))
    else
        ok "8. agents/ contains only roster members"
    fi
else
    ok "8. No agents/ dir yet (DBs created at first boot — clean slate)"
fi

# 9-11. Nanogpt-era checks (conditional)
if [[ "$NANOGPT_ERA" == "true" ]]; then
    inspect "9. models.providers.nanogpt present (baseUrl /api/v1)" \
        grep -q 'baseUrl: "https://nano-gpt.com/api/v1"' "$CFG_FILE"

    inspect_absent "10. catalog ids bare (no id: \"nanogpt/...) in provider list" \
        grep -q 'id: "nanogpt/' "$CFG_FILE"

    if grep -q '"nanogpt/' "$CFG_FILE"; then
        ok "11. model refs are nanogpt/-prefixed"
    else
        warn "11. Model refs not nanogpt/-prefixed — CHECK FAILED"
        fail_count=$((fail_count + 1))
    fi
else
    ok "9-11. Skipped (nanogpt era off — no NANOGPT_API_KEY)"
fi

# 12. sandbox off + mem_limit enforced (+ systemAgent, soft)
inspect_absent "12. sandbox mode 'all' absent from config" \
    grep -q 'mode: "all"' "$CFG_FILE"
inspect "    sandbox mode 'off' present" \
    grep -q 'sandbox: { mode: "off" }' "$CFG_FILE"
inspect "    mem_limit is ${MEM_LIMIT_DESIRED}" \
    grep -q "mem_limit: ${MEM_LIMIT_DESIRED}" "$COMPOSE_FILE"
if grep -q "systemAgent" "$CFG_FILE"; then
    ok "    systemAgent set (TUI lands on ${ROSTER_FIRST})"
else
    warn "    systemAgent not set — TUI may land on the clawdia default slot"
    soft_warn=$((soft_warn + 1))
fi

# 13. (v1.5) compose carries the .tmp private temp root tmpfs
inspect "13. compose has /home/openclaw/.tmp tmpfs (uid-owned, 0700)" \
    grep -q '/home/openclaw/.tmp:uid=' "$COMPOSE_FILE"

# 14. (v1.5) compose wires TMPDIR at the private temp root
inspect "14. compose wires TMPDIR -> /home/openclaw/.tmp" \
    grep -q 'TMPDIR: /home/openclaw/.tmp' "$COMPOSE_FILE"

# 15. (v1.5) multi-agent ownership declared explicitly
inspect "15. agents.ownership is explicit" \
    grep -q 'ownership: "explicit"' "$CFG_FILE"

# 16. (v1.5) schema ghosts absent (the 2026-11-07 validator rejections)
inspect_absent "16. no 'theme:'/'role:' keys in agent entries" \
    grep -qE '^\s+(theme|role): "' "$CFG_FILE"
inspect_absent "    no 'bindings:' key under agents" \
    grep -q 'bindings:' "$CFG_FILE"
inspect_absent "    no root 'swarm' key" \
    grep -q 'swarm:' "$CFG_FILE"

# 17. (v1.5, nanogpt era) model catalog/reference consistency:
# every model the agents reference must appear in the catalog, or the
# runtime may reject it at transport time. Soft warn (generation-time
# advisories exist in the generator) but LOUD.
if [[ "$NANOGPT_ERA" == "true" && -n "$NANOGPT_MODEL_CATALOG_VAL" ]]; then
    CATALOG_SET=",${NANOGPT_MODEL_CATALOG_VAL},"
    REF_VARS_OK=true
    for rv in TRIAD_SCOUT_MODEL TRIAD_RISK_MODEL TRIAD_JUDGE_MODEL UTILITY_MODEL; do
        RV_VAL="$(grep -E "^${rv}=" "$ENV_FILE" | cut -d= -f2 || true)"
        [[ -z "$RV_VAL" ]] && continue
        for mid in $(echo "$RV_VAL" | tr ',' ' '); do
            mid="$(echo "$mid" | tr -d '[:space:]')"
            [[ -z "$mid" ]] && continue
            if ! echo "$CATALOG_SET" | grep -q ",${mid},"; then
                warn "17. ${rv}='${mid}' NOT in NANOGPT_MODEL_CATALOG — transport may reject it"
                REF_VARS_OK=false
            fi
        done
    done
    if [[ "$REF_VARS_OK" == "true" ]]; then
        ok "17. all seat/utility models present in NANOGPT_MODEL_CATALOG"
    else
        soft_warn=$((soft_warn + 1))
    fi
else
    ok "17. Skipped (no catalog override or nanogpt era off — builtin defaults assumed consistent)"
fi

# 18. (v1.6) compose storage mode matches the platform contract
DESIRED_STORAGE="$(detect_state_storage)"
if [[ "$DESIRED_STORAGE" == "volume" ]]; then
    inspect "18. compose mounts named volume openclaw-state" \
        grep -q 'openclaw-state:' "$COMPOSE_FILE"
else
    inspect "18. compose bind-mounts the host state dir" \
        grep -q 'OPENCLAW_HOST_STATE_DIR}' "$COMPOSE_FILE"
fi

# 19. (v1.6, volume mode) the volume exists and is seeded — an EMPTY
# volume boots to "Missing config" (the 2026-12-09 chown/seed lesson).
if [[ "$DESIRED_STORAGE" == "volume" ]]; then
    if docker volume inspect openclaw-state >/dev/null 2>&1; then
        SEEDED="$(docker run --rm -v openclaw-state:/s:ro alpine \
            sh -c 'test -f /s/openclaw.json && echo yes || echo no' 2>/dev/null || echo no)"
        if [[ "$SEEDED" == "yes" ]]; then
            ok "19. volume openclaw-state present and seeded"
        else
            warn "19. volume openclaw-state EXISTS but is EMPTY — seed it:"
            warn "      make volume-seed   # copies scaffolding + chowns 501:20"
            soft_warn=$((soft_warn + 1))
        fi
    else
        ok "19. volume not yet created (fresh install) — run 'make volume-seed' then boot"
    fi
fi

if [[ "$fail_count" -gt 0 ]]; then
    die "${fail_count} inspection check(s) failed — NOT building.
    Even after self-heal, something is wrong upstream (generator or tag).
    Fix, then re-run. No build time wasted."
fi

ok "All inspection checks passed (${soft_warn} soft warning(s) — review above)"

###############################################################################
# PHASE 7 — BUILD
###############################################################################

if [[ "$DO_BUILD" != "true" ]]; then
    step "Skipping build (--no-build)"
    cat << EOF

======================================================
  REBUILD COMPLETE (generation only)
======================================================
  State dir:   ${STATE_DIR}
  Recipe tag:  ${PINNED_TAG}
  Next steps:
    1. nano ${ENV_FILE}          # review remaining keys
    2. cd ${ORCHESTRATE_DIR}
    3. make docker-build && make docker-up && make logs
    4. make telegram             # once, after first successful boot
======================================================
EOF
    exit 0
fi

step "Building Docker image (the long step: apt + npm layers)"

( cd "$ORCHESTRATE_DIR" && make docker-build ) \
    || die "docker build failed — paste the failing step output"

ok "Image built"

###############################################################################
# PHASE 8 — BOOT AND WATCH
###############################################################################

step "Starting the Gateway"

( cd "$ORCHESTRATE_DIR" && make docker-up ) || die "docker up failed"

ok "Container started — capturing first logs"

sleep 15

step "Gateway logs (first look)"
docker logs openclaw-triad --tail 60 2>&1 || true

CSTATE="$DEFAULT_CONTAINER_STATE_DIR"
if [[ -f "$DOCKER_ENV_FILE" ]]; then
    DETECTED="$(grep -E '^CONTAINER_STATE_DIR=' "$DOCKER_ENV_FILE" | cut -d= -f2)"
    [[ -n "$DETECTED" ]] && CSTATE="$DETECTED"
fi

cat << EOF

======================================================
  REBUILD COMPLETE
======================================================
  State dir:   ${STATE_DIR}
  Recipe tag:  ${PINNED_TAG}
  Backup:      ${BACKUP_FILE:-none}
  Base image:  ${FORCED_BASE_IMAGE} (forced)
  Mem limit:   ${MEM_LIMIT_DESIRED} (enforced)
  Roster:      ${ROSTER_CHECK} (systemAgent: ${ROSTER_FIRST})
  Fresh VM:    ${FRESH_VM}

  Watch it live:      make logs
  Stop everything:    make docker-down
======================================================

First contact (after your NanoGPT balance is topped up):

  docker exec -it openclaw-triad openclaw agent \\
      --agent ${ROSTER_FIRST} --message "Hello — introduce yourself in one sentence."

IF the logs show an agent-database integrity gate:

  cd ${STATE_DIR}
  docker compose --env-file docker.env down
  docker run --rm -it \\
    -v "${STATE_DIR}:${CSTATE}" \\
    --entrypoint openclaw openclaw-triad:local doctor --fix
  cd ${ORCHESTRATE_DIR} && make docker-up

Confirmation the triad is alive:
  [gateway] ready
  no 'exit 137', no 'restart-loop breaker', no admission errors
  model-transport lines WITHOUT 'nanogpt/nanogpt/' double prefixes

Then register the Telegram channel (once):
  make telegram

IF boot exits 78 on a stale gateway lease (expected after ANY restore):

  make repair                 # inspects the lease, prints the fingerprint
  make repair FINGERPRINT=<the-printed-hash>   # confirm IMMEDIATELY
                                             # (the hash rotates per attempt)
  then: make docker-up

IF boot reports 'Missing config' in volume mode:

  make volume-seed            # scaffold + chown into openclaw-state
  make docker-up

Legacy migration (one-time, from the 2026-12-09 override-era volume):

  make volume-adopt            # copies openclaw-triad_openclaw-state ->
                               # openclaw-state, then removes the legacy volume
EOF
