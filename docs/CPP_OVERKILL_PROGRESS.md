# C++ Overkill progress ledger

Spec: `docs/CPP_OVERKILL_SPEC.md` (copy of `LeVIX_CPP_Overkill_Profile_Spec.md`, kept in the repo root untouched).
Each entry records what was done and the evidence. A phase is `done` only when its gate passed on `main`.

| Phase | Status | Branch/commit | Gate result | Date |
|---|---|---|---|---|
| P0 | done | `main` d18f684, ed78aa1 | `tests/run_all.sh` 77 passed, 0 failed, 0 skipped; syntax check 52 files, 0 failed; `git diff --check` clean | 2026-12-15 |
| P1 | todo | | | |
| P2 | todo | | | |
| P3 | todo | | | |
| P4 | todo | | | |
| P5 | todo | | | |
| P6 | todo | | | |
| P7 | todo | | | |
| P8 | todo | | | |
| P9 | todo | | | |
| P10 | todo | | | |
| P11 | todo | | | |
| P12 | todo | | | |
| P13 | optional | | | |

## Baseline (P0 task 0.1)

Recorded before any P0 change, on `main` at `0127b31`:

| Suite | Result |
|---|---|
| `tests/cpp/test_cpp.lua` | 53 passed, 0 failed, 0 skipped |
| `tests/core/test_newweb.lua` | 3 passed, 0 failed, 0 skipped |
| `tests/core/test_health.lua` | 1 passed, 0 failed, 0 skipped |
| `tests/core/test_runner.lua` | 2 passed, 0 failed, 0 skipped |
| `tests/core/test_update.lua` | 4 passed, 0 failed, 0 skipped |
| total | 63 passed, 0 failed, 0 skipped |

`tests/cpp/test_cpp.lua` was not modified: last commit touching it is `e7e43eb` (pre-P0).

## Current phase notes

### P0 — Baseline and guardrails

* Task 0.1: baseline recorded above.
* Task 0.2: `tests/helpers/harness.lua` + `tests/cpp_overkill/test_p0_harness.lua`.
  Fail-before: `cannot open tests/helpers/harness.lua: No such file or directory`, exit 1.
  Pass-after: `P0 harness self-test: 5 passed, 0 failed, 0 skipped`.
  Skip accounting: a unique sentinel is used, so `error({ skip = true })` from user code stays a failure.
* Task 0.3: `tests/helpers/syntax_check.lua`, `tests/run_all.sh`, `tests/cpp_overkill/test_p0_syntax_check.lua`.
  Fail-before: 3 failed (`checker must exist`, `cannot open .../syntax_check.lua`).
  Pass-after: `P0 syntax check tests: 3 passed, 0 failed, 0 skipped`; checker reports `52 files, 0 failed`.
* Task 0.4: `tests/helpers/fixtures.lua` + `tests/cpp_overkill/test_p0_fixtures.lua`.
  Fail-before: `cannot open .../tests/helpers/fixtures.lua: No such file or directory`, exit 1.
  Pass-after: `P0 fixtures tests: 6 passed, 0 failed, 0 skipped`.
  Generators: `single_cpp`, `cmake_basic`, `cmake_nested(dir, levels, generator_hint)`, `cmake_failing_link`.
  A real `cmake` configure of `cmake_basic` and of `cmake_failing_link` runs inside the suite (skipped via `skip()` when cmake is absent).
* Task 0.5: `docs/CPP_OVERKILL_SPEC.md` (identical copy, sha256 verified) and this ledger.

P0 gate evidence (all on `main`):

```
$ tests/run_all.sh
tests/cpp/test_cpp.lua                                53 passed   0 failed   0 skipped
tests/cpp_overkill/test_p0_fixtures.lua                6 passed   0 failed   0 skipped
tests/cpp_overkill/test_p0_harness.lua                 5 passed   0 failed   0 skipped
tests/cpp_overkill/test_p0_syntax_check.lua            3 passed   0 failed   0 skipped
tests/core/test_health.lua                             1 passed   0 failed   0 skipped
tests/core/test_newweb.lua                             3 passed   0 failed   0 skipped
tests/core/test_runner.lua                             2 passed   0 failed   0 skipped
tests/core/test_update.lua                             4 passed   0 failed   0 skipped
TOTAL                                                 77 passed   0 failed   0 skipped
run_all: OK

$ nvim --headless -u NONE -l tests/helpers/syntax_check.lua
syntax check: 52 files, 0 failed

$ git diff --check
(no output)
```

The P1 inactive-profile check from the common gate does not exist yet; it applies from P1 on.

### P1 — (not started)

## Blockers

- (none)

## UNVERIFIED claims

- (none)

## Decisions

- (2026-12-15) Work directly on `main` at `0127b31`. The spec assumes a `feat/cpp-overkill` branch, but the repository keeps `main` as the only branch; no branch was created or switched.
- (2026-12-15) The original `LeVIX_CPP_Overkill_Profile_Spec.md` stays untouched in the repository root. It is intentionally left untracked to avoid committing the same 680-line document twice; the tracked copy is `docs/CPP_OVERKILL_SPEC.md`.
- (2026-12-15) Fixture generators take the directory to fill and return its root instead of creating their own temp directory. Cleanup stays with the calling test, matching the existing `tests/cpp/test_cpp.lua` pattern.
- (2026-12-15) `tests/run_all.sh` aggregates the per-file summary lines in addition to exit codes: `tests/core/test_newweb.lua` does not call `os.exit`, so an exit-code-only runner would report its failures as success.
- (2026-12-15) Tests load helpers with `dofile` from an absolute path derived from `debug.getinfo`; helpers are not under `lua/`, so they are not require-able modules.
