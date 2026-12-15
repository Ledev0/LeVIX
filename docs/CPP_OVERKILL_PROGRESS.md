# C++ Overkill progress ledger

Spec: `docs/CPP_OVERKILL_SPEC.md` (copy of `LeVIX_CPP_Overkill_Profile_Spec.md`, kept in the repo root untouched).
Each entry records what was done and the evidence. A phase is `done` only when its gate passed on `main`.

| Phase | Status | Branch/commit | Gate result | Date |
|---|---|---|---|---|
| P0 | done | `main` d18f684, ed78aa1 | `tests/run_all.sh` 77 passed, 0 failed, 0 skipped; syntax check 52 files, 0 failed; `git diff --check` clean | 2026-12-15 |
| P1 | done | `main` 2994f01..e9ee5a8 | `tests/run_all.sh` 90 passed, 0 failed, 0 skipped; inactive gate: `nvim -u init.lua` child loads no profile module and installs no hooks; startup median 61.54 ms with the profile off | 2026-12-15 |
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

### P1 — Profile framework

* Task 1.1: `lua/core/levix/profiles/init.lua`. Registry (`register`), `activate`, `deactivate`, `active`, `names`, `resolve`, `register_command`, `setup`.
  Lazy registration: the built-in table stores only the module path, so registering `cpp-overkill` does not load it.
  Activation order: `LEVIX_PROFILE` (when set, even to `off`, it wins) → `vim.g.levix_profile` → `:LeVIXProfile`. `off`/`none` normalize to "no profile".
  A failing `setup()` is reported once and rolled back with the profile's own `teardown()`; the framework never stays active after a failure.
  Successful transitions fire `User LeVIXProfileChanged` with `data.profile`.
* Task 1.2: `:LeVIXProfile [name|off]` with completion over `names()` + `off`. Bare command reports the active profile plus what is available.
  Unknown names use `vim.notify_once` (once per message) and return `false` without raising.
* Task 1.3: `lua/core/levix/profiles/cpp_overkill/init.lua` skeleton. `setup()` creates the `LeVIXCppOverkill` augroup with a `FileType c,cpp,cmake` hook and marks touched buffers (`vim.b.levix_cpp_profile`).
  `teardown()` deletes the augroup, every tracked buffer keymap (`track_buffer_keymap`) and the buffer markers. No commands or keymaps are created yet in P1.
* Task 1.4: one startup line in `init.lua` after `core.commands` (`require("core.levix.profiles").setup()`). The framework module is the only profile code loaded at startup.
* Task 1.5: health section "LeVIX — Profiles" in `lua/core/levix/health.lua`: active profile or "none", available profiles, and `LEVIX_PROFILE` when set.
* Tests: `tests/cpp_overkill/test_p1_profile.lua` (13 tests):
  * framework registration keeps the profile module unloaded; completion includes `cpp-overkill` and `off`
  * `resolve()` priority env → `vim.g`; `off` normalization
  * unknown profile notifies exactly once; failing setup is rolled back and reported
  * activation installs hooks; strict snapshot round-trip (`nvim_get_commands`, `nvim_get_autocmds`, buffer keymaps) on deactivate
  * tracked buffer keymaps are removed by teardown; `:LeVIXProfile` activates/reports/deactivates
  * **inactive gate on real startup**: child `nvim -u init.lua` with `LEVIX_PROFILE=` empty → `active=nil loaded=false hooks=0 cmd=2 gvar=nil`
  * env activation, `vim.g` activation, and `LEVIX_PROFILE=off` overriding `vim.g.levix_profile`

P1 gate evidence (on `main`):

```
$ tests/run_all.sh
TOTAL                                                 90 passed   0 failed   0 skipped
run_all: OK

$ nvim --headless -u NONE -l tests/helpers/syntax_check.lua
syntax check: 55 files, 0 failed

$ git diff --check
(no output)
```

Startup budget (profile off, median of 10 `--startuptime` runs): baseline before P1 92.95 ms, after P1 61.54 ms. Run-to-run variance is high (baseline max 216 ms, after max 90 ms), so the numbers are not directly comparable; both are inside the "+5 ms over baseline" budget and the framework adds one `require` at startup.

### P2 — (not started)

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
- (2026-12-15) Deactivating a profile keeps its Lua module in `package.loaded`. The inactive contract (R10, and the P1 gate) is about startup cost, not module eviction; teardown removes every side effect, so re-activation re-runs `setup()` from a clean slate.
- (2026-12-15) `resolve()` treats a non-empty `LEVIX_PROFILE` as authoritative: `LEVIX_PROFILE=off` disables profiles even when `vim.g.levix_profile` names one.
- (2026-12-15) The inactive-profile gate lives in `tests/cpp_overkill/test_p1_profile.lua` (real child `nvim -u init.lua`) instead of a separate `test_p1_inactive.lua` file. It asserts the same contract and keeps all startup probes beside the framework tests; `tests/run_all.sh` already discovers it.
- (2026-12-15) `track_buffer_keymap` is public on the cpp-overkill profile so the teardown contract (remove keymaps it created) is testable now, before later phases add real keymaps.
