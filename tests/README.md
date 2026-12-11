# Placeholder for tests


## 🧪 Test Scaffolding

The groundwork for automated testing, laid before the tests themselves. Empty vessels, deliberately prepared — the Sage does not pour before the cups are made.

```
openclaw-orchestrate/
├── assets/
│   └── portal-v1.0.1.1.png
├── docs/
│   └── (project documentation)
├── tests/
│   ├── unit/           # single-mind tests: each agent in isolation
│   ├── integration/    # committee tests: agents deliberating together
│   └── e2e/            # full-cycle tests: proposal → validation → execution → ledger
├── .github/
│   └── workflows/
│       └── ci.yml          # 6 jobs — lives here NOW (README said "deferred"; fixed 2026-12-11)
```

- **`tests/unit/`** — for testing one mind at a time
- **`tests/integration/`** — for testing the council when minds meet (empty —
  scaffolding only until the first integration suite is written)
- **`tests/e2e/`** — for testing the whole cycle, proposal to ledger row
  (`test_image_boots.sh`, T4, lives here now)
- CI (`ci.yml`) runs live: makefile sanity, generator smoke (matrix), model
  lineup, docker build, ollama-only smoke — plus T1 (image satisfies the
  dependency manifest derived from `scripts/*.sh` `command -v` guards) and
  T4 (generated image boots) in the docker-build job.

> First real suites: `tests/unit/test_image_deps.sh` (T1) and
> `tests/e2e/test_image_boots.sh` (T4), both 2026-12-11. T2 (stale-fallback
> unit) and T3 (fetched-JSON validation) are decided follow-ups, not yet landed.
> A README claiming a state the system does not have is the same defect
> class the tests exist to catch — so this one now tells the truth.

