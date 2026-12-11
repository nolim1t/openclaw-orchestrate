#!/usr/bin/env bash
# T4 — Generated-artifact boots (clawdina proposal 2026-12-11T03:25Z §2.T4).
#
# The Dockerfile is a heredoc INSIDE scripts/setup-openclaw-triad.sh
# (cat << 'EODF'). No linter ever sees the generated Dockerfile, and the
# image cannot be built without running the generator first. A generation
# step that produces an unbootable image is invisible to CI otherwise.
#
# Shallow by design (proposal §3.3): proves boot, not function. Does NOT
# claim the fetch path works end-to-end.
#
# Usage: IMAGE=<built-image-ref> tests/e2e/test_image_boots.sh
set -euo pipefail

IMAGE="${IMAGE:?IMAGE=<built-image-ref> must be set}"

fail() { echo "FAIL: $*" >&2; exit 1; }

# 1. bare boot — entry can exec at all
if docker run --rm "$IMAGE" true >/dev/null 2>&1; then
    echo "ok: image boots (true)"
else
    fail "image cannot run 'true' — generated image is broken"
fi

# 2. the runtime binary answers --version (functional, still keyless)
# `if v="$(...)"; then` tests the ASSIGNMENT, which succeeds whenever the
# substitution runs — so a runtime that exits 0 while printing NOTHING read as
# healthy ("ok: openclaw --version -> "). Judge the OUTPUT, not just the exit.
if v="$(docker run --rm "$IMAGE" openclaw --version 2>&1)" && [[ -n "${v//[[:space:]]/}" ]]; then
    echo "ok: openclaw --version -> $v"
else
    fail "openclaw --version did not answer inside image (empty or failed): $v"
fi

echo "T4 PASS: generated image boots and the runtime answers"