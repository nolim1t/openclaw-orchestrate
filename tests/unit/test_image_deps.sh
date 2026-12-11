#!/usr/bin/env bash
# T1 — Image dependency contract (clawdina proposal 2026-12-11T03:25Z §2.T1,
# clawde amendment: manifest sanity asserts; rider approved T1+T4+README
# subset 2026-12-11T03:36Z in the seat conversation, not a filed ledger row).
#
# Derives the image-tool dependency manifest from the scripts' own
# `command -v` guards, then asserts the BUILT image satisfies each.
# Tests the image, not the claim: after this passes for curl it can still
# fail on the NEXT missing binary, because the manifest is the scripts.
#
# Exclusions are HARD-CODED on purpose (host tools, not image tools):
#   docker   — host CLI; rebuild/smoke guards are host-side
#   colima   — macOS host VM manager
#   openclaw — installed by the image itself; guards are `-x`/conditional
# A naive manifest would false-positive on its first run (proposal §3.1).
#
# Usage: IMAGE=<built-image-ref> tests/unit/test_image_deps.sh
set -euo pipefail

IMAGE="${IMAGE:?IMAGE=<built-image-ref> must be set}"
EXCLUDE_HOST_TOOLS='docker colima openclaw'

# Image promises (rider review 2026-12-11T05:07Z finding 1): tools the image
# installs that NO script guards yet. jq is installed by the Dockerfile's apt
# layer (merged PR #11) but has no `command -v jq` consumer in scripts/ — so
# the derived manifest alone cannot see it. This list asserts the image's own
# declared payload. A tool that gains a guard later becomes redundant here —
# harmless — and one REMOVED from the image stays caught here. Keep the
# Dockerfile apt layer and this list in lockstep.
IMAGE_PROMISE_EXTRAS='jq'

fail() { echo "FAIL: $*" >&2; exit 1; }

# --- derive manifest from the scripts' own guards ---
manifest_raw=()
for f in scripts/*.sh; do
    while IFS= read -r line; do
        name="$(printf '%s' "$line" | sed -n 's/.*command -v \([a-zA-Z0-9_-]\+\).*/\1/p')"
        [[ -z "$name" ]] && continue
        skip=0
        for x in $EXCLUDE_HOST_TOOLS; do [[ "$name" == "$x" ]] && skip=1; done
        [[ $skip -eq 1 ]] && continue
        manifest_raw+=("$name")
    done < <(grep 'command -v' "$f" || true)
done
# plus the image-promise extras, then sort -u (bash3.2-safe dedupe)
for x in $IMAGE_PROMISE_EXTRAS; do manifest_raw+=("$x"); done
mapfile -t manifest < <(printf '%s\n' "${manifest_raw[@]}" | sort -u)

# clawde amendment: manifest sanity — empty manifest means the derivation
# broke and the test would pass forever, which is the defect class itself.
[[ ${#manifest[@]} -gt 0 ]] || fail "derived manifest is EMPTY — derivation is broken"

# --- assert each image tool exists IN THE BUILT IMAGE ---
# `command -v` is a shell BUILTIN, not a binary: docker execs the
# container command directly with no shell, so `docker run IMAGE
# command -v curl` fails with exit 127 ("executable not found") even
# when the tool is present — the exact false negative that reddened
# every CI run since the wiring landed (2026-12-11). Run a shell IN
# the image and let it evaluate the builtin. T4 needs no such fix:
# `true` and `openclaw --version` are real binaries.
#
# Tool names are constrained ([a-zA-Z0-9_-]) by the derivation and the
# image-promise list, so interpolation into sh -c is not an injection
# surface; do not widen the charset without revisiting this.
for tool in "${manifest[@]}"; do
    if docker run --rm "$IMAGE" sh -c "command -v '$tool'" >/dev/null 2>&1; then
        echo "ok: image has $tool"
    else
        fail "image is missing $tool (guarded by scripts/, absent from image)"
    fi
done

# --- ca-certificates: not `command -v`-able; assert the file exists ---
if docker run --rm "$IMAGE" test -f /etc/ssl/certs/ca-certificates.crt >/dev/null 2>&1 \
   || docker run --rm "$IMAGE" test -f /etc/pki/tls/certs/ca-bundle.crt >/dev/null 2>&1; then
    echo "ok: image has a CA bundle"
else
    fail "image has no CA bundle (ca-certificates not installed?)"
fi

echo "T1 PASS: image satisfies the scripts' own dependency manifest (${manifest[*]})"