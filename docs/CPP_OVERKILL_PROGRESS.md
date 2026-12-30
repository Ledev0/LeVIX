# C++ Overkill progress ledger

Spec: `docs/CPP_OVERKILL_SPEC.md` (copy of `LeVIX_CPP_Overkill_Profile_Spec.md`, kept in the repo root untouched).
Each entry records what was done and the evidence. A phase is `done` only when its gate passed on `main`.

| Phase | Status | Branch/commit | Gate result | Date |
|---|---|---|---|---|
| P0 | done | `main` d18f684, ed78aa1 | `tests/run_all.sh` 77 passed, 0 failed, 0 skipped; syntax check 52 files, 0 failed; `git diff --check` clean | 2026-12-15 |
| P1 | done | `main` 2994f01..e9ee5a8 | `tests/run_all.sh` 90 passed, 0 failed, 0 skipped; inactive gate: `nvim -u init.lua` child loads no profile module and installs no hooks; startup median 61.54 ms with the profile off | 2026-12-15 |
| P2 | done | `main` fcb345e..f99c9bd | `tests/run_all.sh` 104 passed, 0 failed, 0 skipped; syntax check 59 files, 0 failed; `:checkhealth core.levix` lists 35 tools incl. `tree-sitter`; startup median 59.04 ms with the profile off | 2026-12-15 |
| P3 | formally CLOSED | `main` 9cffd73..4ca0034 | initial P3 gate: `tests/run_all.sh` 152 passed, 0 failed, 0 skipped; syntax check 68 files, 0 failed; `git diff --check` clean; inactive gate `test_p1_profile.lua` 13 passed (`modules=0`); Final P3 Closure Audit accepted with documented Low findings; latest recorded runtime gate P3-R3 206 passed, 0 failed, 0 skipped; syntax check 73 files, 0 failed; closure audit did not rerun tests | 2026-12-27 |
| P3-R1 | accepted | `main` (single isolation hardening commit) | `tests/run_all.sh` 172 passed, 0 failed, 0 skipped; syntax check 69 files, 0 failed; `test_cpp.lua` 53 passed; inactive gate `test_p1_profile.lua` 13 passed (`modules=0`); `git diff --check` clean | 2026-12-20 |
| P3-R2 | accepted with four documented Low findings | `main` (single probe-settlement hardening commit) | `tests/run_all.sh` 184 passed, 0 failed, 0 skipped; syntax check 69 files, 0 failed; `test_cpp.lua` 53 passed; inactive gate `test_p1_profile.lua` 13 passed (`modules=0`); `git diff --check` clean; `lazy-lock.json` unchanged | 2026-12-20 |
| P3-R3 | accepted with two documented Low findings | `main` (single event-lifecycle commit) | `tests/run_all.sh` 206 passed, 0 failed, 0 skipped; syntax check 73 files, 0 failed; `test_cpp.lua` 53 passed; inactive gate `test_p1_profile.lua` 13 passed (`modules=0`); `git diff --check` clean; `lazy-lock.json` unchanged | 2026-12-23 |
| P3-R4 | independently accepted as-is | `main` (uncommitted docs worktree) | Documentation-only remediation; independent post-implementation review accepted as-is; no tests rerun | 2026-12-26 |
| P3 closure | closed | `main` | Final P3 Closure Audit: accepted with documented Low findings; human approval granted; P3 formally CLOSED | 2026-12-27 |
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

### P2 — Tool registry and doctor

* Task 2.1: `lua/core/levix/profiles/cpp_overkill/tools.lua` holds the only tool table. Each entry has `id`, `bins` (alternate names, e.g. `fd`/`fdfind`, `cmake-format`/`gersemi`), `version_args`, `version_pattern`, optional `min`, `enables`, `install` (apt/dnf/pacman/brew and Mason/upstream hints), plus `label`, `missing_level` and an optional `resolve` function.
  All 35 spec entries are present; numeric minimums: cmake 3.21 (presets v3), gdb 14 (native DAP). `codelldb` resolves through `mason-registry` because it is not on `PATH`.
  Detection is centralized: `availability()` is the cheap executable-only path, `probe()` the async version path. No other module calls `vim.fn.executable`.
* Task 2.2: pure `parse_version(output, pattern)` (nil-safe, trims capture) and `compare(a, b)` (numeric component-wise, missing components are zero, suffixes ignored). Tested against ten captured real outputs.
* Task 2.3: `probe(defs, cb, { timeout = 2000 })` uses `vim.system` asynchronously, parses stdout **and** stderr, tolerates spawn errors, nonzero exits and timeouts. `probe_all(cb)` probes the registry once, caches in `M.results` for the session and queues concurrent callers until the in-flight probe finishes.
* Task 2.4: `tools.health()` prints one OK/WARN/ERROR/info row per tool; missing and too-old tools carry their disabled features and the host install hint. Versions appear from the cache; before the first probe finishes the section prints availability plus "tool versions are being probed in the background — reopen :checkhealth in a moment for versions". The health section is required only when the active profile is `cpp-overkill`, so the inactive gate still loads nothing.
* Task 2.5: `:LeVIXCppDoctor` (registered in `setup()`, removed in `teardown()`) opens a float. With cached results it renders immediately; otherwise it shows `Probing tools…` and rewrites the buffer when the async probe lands. `q`/`<Esc>` close it.
* Tests: `tests/cpp_overkill/test_p2_tools.lua` (11) and `tests/cpp_overkill/test_p2_doctor.lua` (4):
  * every required id exactly once; every definition self-describing (bins, version args/pattern, features, install hint, severity)
  * ten captured version outputs; garbage/nil inputs; dotted comparison edge cases
  * real fake-binary probe (version, missing binary, 300 ms timeout with a sleeping script, nonzero exit with garbage)
  * session cache reuse; status mapping to ok/warn/error/info; descriptions and install hints
  * `:LeVIXCppDoctor` exists only while active and is removed by teardown
  * float rendering from cache, async refresh from `Probing tools…`, and health records with version/advice
  * P1 inactive gate extended: child startup with the profile off asserts `tools=false` and `doctor=0`; activation keeps `tools=false` until first use.

P2 gate evidence (on `main` at `f99c9bd`):

```
$ tests/run_all.sh
TOTAL                                                104 passed   0 failed   0 skipped
run_all: OK

$ nvim --headless -u NONE -l tests/helpers/syntax_check.lua
syntax check: 59 files, 0 failed

$ git diff --check
(no output)

$ LEVIX_PROFILE=cpp-overkill nvim --headless -u init.lua -c "checkhealth core.levix" ...
LeVIX — C++ Overkill Tools ~
- 35 rows including ✅ OK tree-sitter found (version unknown)
- tool versions are being probed in the background — reopen :checkhealth in a moment for versions
```

Startup budget (profile off, median of 10 `--startuptime` runs): 59.04 ms (min 54.44, max 126.93), versus 61.54 ms after P1 and 92.95 ms baseline. No new startup work: `tools.lua` is only loaded on demand.

### P3 — Presets, build kinds, multiple build directories

Status: P3-R1 accepted; P3-R2 accepted with four documented Low findings; P3-R3 accepted with two documented Low findings; P3-R4 independently accepted as-is; Final P3 Closure Audit accepted with documented Low findings; P3 formally CLOSED.

The Final P3 Closure Audit was read-only and did not rerun tests; latest recorded P3 runtime gate remains P3-R3 (`tests/run_all.sh` 206 passed, 0 failed, 0 skipped; syntax check 73 files, 0 failed). No current-worktree runtime verification is claimed.

* Task 3.0 (`9cffd73` — `fix(cpp): harden clean-dir validation`): hardened `validate_clean_dir` in `lua/core/levix/cpp/build.lua` using `vim.uv.fs_realpath`, root containment, missing-parent canonicalization for pre-configure `<root>/build`, and explicit `opts.allow_nested` / `opts.require_cache`. `tests/cpp_overkill/test_p3_clean.lua`: 7 passed, 0 failed, 0 skipped.
* Task 3.1 (`25aa8fb` — `feat(cpp-overkill): presets reader`): pure `lua/core/levix/profiles/cpp_overkill/presets.lua` reading `CMakePresets.json` + `CMakeUserPresets.json` (`include`, `inherits`, `hidden`, host-OS conditions, path/env macros, unknown macros marked `unresolved`, schema/explicit `cmake_minimum`). `tests/cpp_overkill/test_p3_presets.lua`: 9 passed, 0 failed, 0 skipped.
* Task 3.2 (`fc06c66` — `feat(cpp-overkill): build kinds`): pure `lua/core/levix/profiles/cpp_overkill/kinds.lua` mapping 7 kinds (`debug`, `release`, `relwithdebinfo`, `asan`, `tsan`, `msan`, `coverage`) to dedicated build dirs (`build` for `debug`, `build-<kind>` for others) and cache variables, enforcing `asan`+`tsan` conflict, Clang-only `msan`, and compiler-specific `coverage` flags. `tests/cpp_overkill/test_p3_kinds.lua`: 8 passed, 0 failed, 0 skipped.
* Tasks 3.3 & 3.5 (`00cb17e` — `feat(cpp-overkill): context and pickers`):
  * `lua/core/levix/profiles/cpp_overkill/state.lua`: persisted per-root context in `stdpath("state")/levix/cpp_state.json` with safe one-time migration from legacy `cpp-overkill.json` (never overwriting existing `cpp_state.json` entries).
  * `lua/core/levix/profiles/cpp_overkill/context.lua`: per-root `{ root, preset?, kind, target?, build_dir }` context, `User LeVIXCppContextChanged` event, fail-closed on-demand async CMake minimum-version verification (with `probe_epoch`/`pick_seq`/entry-snapshot stale-callback guards), compiler-aware `msan`/`coverage` enforcement (respecting `CMakeCache.txt` and explicitly configuring Clang compilers on fresh `msan` builds), restart-safe target discovery from `CMakeCache.txt` + generator metadata with `build_dir` realpath containment, and `:LeVIXCppPreset`, `:LeVIXCppKind`, `:LeVIXCppTarget` pickers.
  * `lua/core/levix/profiles/cpp_overkill/init.lua`: registers context commands, `<leader>bp`/`<leader>bk`/`<leader>bt` buffer-local keymaps (R13 conflict-checked), and resolver install/uninstall.
  * Fail-before (`tests/cpp_overkill/test_p3_context.lua`): `6 passed, 9 failed, 0 skipped` (legacy `cpp-overkill.json` path, missing migration, unverified preset bypass, missing `msan` GCC refusal, 0 targets when `build.last == nil`).
  * Pass-after (`tests/cpp_overkill/test_p3_context.lua`): `15 passed, 0 failed, 0 skipped`.
* Tasks 3.4 & 3.6 (`8f025ec` — `feat(cpp-overkill): context-aware build and clean`):
  * `lua/core/levix/cpp/build.lua` & `lua/core/levix/cpp/init.lua`: optional `context_resolver` hook (`set_context_resolver`), `cmake_configure` (`--preset` or `-S`/`-B` + deterministic sorted `-D` flags on fresh caches), `cmake_build` (`--build --preset` or `build_dir`), target preference in `resolve_exe`, and hardened `is_direct_kind_dir` requiring direct `build`/`build-<kind>` children under `root` unless `opts.preset_dir = true` (still checked by `validate_clean_dir`).
  * `tests/helpers/fixtures.lua` (`cmake_presets`), `tests/cpp_overkill/test_p1_profile.lua` (`modules=0` inactive-profile check), `tests/cpp_overkill/test_p3_build.lua`.
  * Fail-before (`tests/cpp_overkill/test_p3_build.lua`): `8 passed, 1 failed, 0 skipped` (`clean rejects nested build-kind dirs unless validated as preset dirs`).
  * Pass-after (`tests/cpp_overkill/test_p3_build.lua`): `9 passed, 0 failed, 0 skipped`; `tests/cpp/test_cpp.lua`: `53 passed, 0 failed, 0 skipped`.
* Task 3.7 (docs & P3 gate): updated `README.md` and this ledger; ran full gate below.

P3 gate evidence (on `main`):

```
$ tests/run_all.sh
tests/core/test_health.lua                             1 passed   0 failed   0 skipped
tests/core/test_newweb.lua                             2 passed   0 failed   0 skipped
tests/core/test_runner.lua                             2 passed   0 failed   0 skipped
tests/core/test_update.lua                             4 passed   0 failed   0 skipped
tests/cpp_overkill/test_p0_fixtures.lua                6 passed   0 failed   0 skipped
tests/cpp_overkill/test_p0_harness.lua                 5 passed   0 failed   0 skipped
tests/cpp_overkill/test_p0_syntax_check.lua            3 passed   0 failed   0 skipped
tests/cpp_overkill/test_p1_profile.lua                13 passed   0 failed   0 skipped
tests/cpp_overkill/test_p2_doctor.lua                  4 passed   0 failed   0 skipped
tests/cpp_overkill/test_p2_tools.lua                  11 passed   0 failed   0 skipped
tests/cpp_overkill/test_p3_build.lua                   9 passed   0 failed   0 skipped
tests/cpp_overkill/test_p3_clean.lua                   7 passed   0 failed   0 skipped
tests/cpp_overkill/test_p3_context.lua                15 passed   0 failed   0 skipped
tests/cpp_overkill/test_p3_kinds.lua                   8 passed   0 failed   0 skipped
tests/cpp_overkill/test_p3_presets.lua                 9 passed   0 failed   0 skipped
TOTAL                                                152 passed   0 failed   0 skipped
run_all: OK

$ nvim --headless -u NONE -l tests/helpers/syntax_check.lua
syntax check: 68 files, 0 failed

$ git diff --check
(no output)

$ LEVIX_PROFILE= nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p1_profile.lua
P1 profile tests: 13 passed, 0 failed, 0 skipped
```

### P3-R1 — Build-tree isolation hardening (2026-12-20)

Single focused commit: `fix(cpp-overkill): reject colliding build directories`.

What changed:

* `lua/core/levix/profiles/cpp_overkill/context.lua`: canonical path helpers (lexical normalize, longest existing ancestor realpath, component-aware comparisons), preset/kind collision validation across preset-vs-preset, preset-vs-kind and kind-vs-kind (equal paths and ancestor/descendant overlaps rejected; component siblings allowed; unresolved/unresolvable peers skipped; all seven kind dirs fail closed on canonicalization errors), kind validation recomputing all seven `kinds.order` dirs on every check, collision checks before CMake minimum-version verification, `M.set` refusal notifications without mutating persisted state, invalid preset/kind fallback to validated kind context / validated `debug` with invalid-context marking when fallback also collides, and `resolve()` preflight closures (`validate_build_dir`) with invalid-context refusal.
* `lua/core/levix/cpp/build.lua`: optional profile-agnostic `validate_build_dir(build_dir, phase)` hook; configure preflight (`phase="configure"`) immediately before standalone or internal configure spawn; internal configure must succeed before build preflight (`phase="build"`) runs immediately before `cmake --build` (there is no separate parent-level build preflight before internal configure); clean preflight (`phase="clean"`) before confirmation and final revalidation of both the profile hook and all independent clean checks (root, realpath containment, `CMakeCache.txt`, direct-kind rule) immediately before `vim.fn.delete`; failures notify, fail closed, release the operation lock and leave the tree untouched.
* `lua/core/levix/cpp/init.lua`: forwards `validate_build_dir` through CMake configure/build/clean options.
* `tests/helpers/fixtures.lua`: preset fixture dirs moved to `<root>/preset-<preset>` so fixture presets stay disjoint from build-kind dirs; updated `tests/cpp_overkill/test_p3_context.lua` and `test_p3_build.lua` expectations.
* `tests/cpp_overkill/test_p3_isolation.lua`: 20 tests covering preset/preset, preset/kind and kind/kind equality/nesting/siblings; symlink/escape/dangling/file-component/root canonicalization failures; symlinked roots; validation ordering before CMake probe; persistence preservation on refused set; unknown/invalid kind and invalid preset fallback; invalid-context configure/build/clean/pick behavior; preflight hook phases, throws, stale dirs, preset/build-preset/kind changes and retargeting; final clean preflight and independent-check failure paths and successful clean.
* `README.md`: documents P3-R1 isolation, preflight/revalidation behavior, profile-hook boundary and TOCTOU limitations.

P3-R1 gate evidence (on `main`, 2026-12-20):

```
$ GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false tests/run_all.sh
tests/cpp_overkill/test_p3_isolation.lua              20 passed   0 failed   0 skipped
TOTAL                                                172 passed   0 failed   0 skipped
run_all: OK

$ nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_cpp.lua
LeVIX C++ tests: 53 passed, 0 failed, 0 skipped

$ nvim --headless -u NONE -l tests/helpers/syntax_check.lua
syntax check: 69 files, 0 failed

$ LEVIX_PROFILE= nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p1_profile.lua
P1 profile tests: 13 passed, 0 failed, 0 skipped

$ git diff --check
(no output)
$ git diff --quiet -- lazy-lock.json; echo $?
0
```

(Headless environment has `commit.gpgsign=true` globally and no usable pinentry, so the run_all invocation above disables commit signing for test-created commits only.)

### P3-R2 — Async tool probe settlement hardening (2026-12-20)

Single focused commit: `fix(cpp-overkill): settle async tool probes exactly once`.

What changed:

* `lua/core/levix/profiles/cpp_overkill/tools.lua`: `probe()` now resolves every executable and counts spawns in a first phase, then starts them in a second phase, so a synchronous spawn failure can never complete a batch before later definitions are registered. Each entry carries a `settled` guard: the process callback, a synchronous spawn failure, a completion-processing error and a late callback all funnel through one `settle()` that writes the result, decrements `pending` and calls the completion callback exactly once. A late callback after a post-spawn `pcall` failure is ignored instead of overwriting the result or double-decrementing `pending`. Completion processing (output concatenation, version parsing, result construction) runs inside `pcall` and settles as `probe_failed` with the error text when it throws. `timeout`/`opts` are validated before spawning (non-numeric, negative, NaN and infinite values fall back to 2000 ms; huge values are clamped) because `vim.system` registers its process callback before it can throw on invalid options. Spawn failures keep `spawn_failed = true` and now also store `error = tostring(err)`.
* `lua/core/levix/profiles/cpp_overkill/tools.lua`: `probe_all()` dispatches the primary callback and every queued waiter through `pcall`, so one throwing callback cannot starve the rest, then re-raises the first error after all have run. A synchronous probe exception resets `M.probing`, reports a `probe_failed` result for every registry entry without caching it, releases all waiters and re-raises the original error. `health_rows()` re-checks the cache after a synchronous probe and reports an in-flight probe correctly in both the "just started" and "already running" states.
* `lua/core/levix/profiles/cpp_overkill/tools.lua`: `rows()`/`describe()` treat `spawn_failed` and `probe_failed` as warnings with the error detail instead of a healthy "found (version unknown)" row.
* `lua/core/levix/profiles/cpp_overkill/doctor.lua`: probe-failure rows no longer print an install command for a tool that is already present.
* `tests/cpp_overkill/test_p2_tools.lua`: 12 new tests covering real spawn failure with error detail, invalid timeout validation, a mixed missing/success/spawn-failure batch, post-spawn exception with a late callback, duplicate callbacks, completion-processing errors, an empty definition list, concurrent `probe_all` waiters, a throwing waiter, synchronous probe exceptions, probe-failure rows and `health_rows` probing/cache timing.
* `tests/cpp_overkill/test_p2_doctor.lua`: doctor/health coverage for probe-failure warnings and error details.
* `README.md`: documents probe-failure reporting in the doctor.

P3-R2 post-implementation review accepted with four Low findings:

* **L1 — Malformed definition IDs:** a malformed `definition.id` (such as nil or NaN) can cause settlement to throw after the `settled` flag is set but before `pending` is decremented. This could leave `pending`/`probing` state stuck. Production registry definitions use valid IDs; this is an accepted Low finding, not a demonstrated production failure.
* **L2 — Version-unknown presentation:** timeout, nonzero exit, or unparseable version output may still be represented as a healthy-looking `version unknown` result. This preserves existing P2 presentation behavior. Probe failure markers (`spawn_failed`/`probe_failed`) remain distinct warnings with error detail; an unavailable version string is not itself a probe-failure classification.
* **L3 — Secondary waiter errors:** during synchronous probe-exception handling, secondary waiter callback errors are not fully surfaced in diagnostics. This is an accepted Low diagnostic limitation.
* **L4 — Late no-op callback scheduling:** a late callback may schedule a no-op closure before its `settled` check. This is transient and does not create a persistent lifecycle/resource leak.

P3-R2 gate evidence (on `main`, 2026-12-20):

```
$ GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false tests/run_all.sh
tests/cpp_overkill/test_p2_tools.lua                  23 passed   0 failed   0 skipped
tests/cpp_overkill/test_p2_doctor.lua                  4 passed   0 failed   0 skipped
TOTAL                                                184 passed   0 failed   0 skipped
run_all: OK

$ nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_cpp.lua
LeVIX C++ tests: 53 passed, 0 failed, 0 skipped

$ nvim --headless -u NONE -l tests/helpers/syntax_check.lua
syntax check: 69 files, 0 failed

$ LEVIX_PROFILE= nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p1_profile.lua
P1 profile tests: 13 passed, 0 failed, 0 skipped

$ git diff --check
(no output)
$ git diff --quiet -- lazy-lock.json; echo $?
0
```

### P3-R3 — Event lifecycle (2026-12-23)

Single focused commit: `feat(cpp-overkill): emit build lifecycle events`.

What changed:

* `lua/core/levix/cpp/events.lua`: profile-agnostic `LeVIXCppConfigured`, `LeVIXCppBuilt` and `LeVIXCppTestsFinished` User event emitters. Payloads copy the approved fields verbatim without path normalization; payload construction and `nvim_exec_autocmds` dispatch share one `pcall`, and fallback `vim.notify` reporting has its own `pcall`. Emitter errors never alter build results, retain the operation lock, suppress `on_done`, or affect later operations. `LeVIXCppTestsFinished` is a forward contract for P8 only; no runner or synthetic event emission exists yet.
* `lua/core/levix/cpp/build.lua`:
  * `cmake_configure` emits `LeVIXCppConfigured` only on successful configure, after releasing the standalone lock and before `on_done`. Implicit configure sets `internal = true` and emits while the parent build owns the lock. Failed configure, preflight refusal, missing CMake and spawn failure emit nothing.
  * `cmake_build` and `build_single` emit `LeVIXCppBuilt` exactly once for every accepted build attempt under the current process callback contract (a token returned by `begin_operation("build")`), after lock release and before `on_done`/binary callback. Preflight, missing compiler/CMake, implicit-configure failure and spawn failure all terminate through the same event path. Lock-rejected attempts emit nothing. Completed processes carry `exit_code` (including spawn failure `-1`); early and implicit-configure failures omit it.
  * Single-file builds use pure `cache_dir_path` with the existing hash/path formula, preserve `M.cache_dir`, only create the cache dir after compiler resolution, and reuse the same path for compilation, output checks and event payload. Missing-compiler events do not create cache dirs.
  * Clean operations emit no lifecycle events; run/debug share the build path and emit one `LeVIXCppBuilt`; existing `LeVIXCppContextChanged` behavior is unchanged.
* `tests/cpp_overkill/test_p3_events.lua`: 22 tests covering configure ordering and failure paths, exactly-once Built for CMake/single-file/early/spawn/implicit failures, lock rejection and reentrant listeners under the parent lock, repeated and deferred async operations, throwing listeners/dispatch/fallback notify/payload construction isolation, exact single-file cache path and no-mkdir missing compiler, clean no-events, run/debug single events, target-picker cancellation, TestsFinished contract shape and unchanged ContextChanged behavior.

P3-R3 post-implementation review accepted with two Low findings:

* **L1 — Duplicate or late callbacks:** the completion closures (`finish` in `cmake_configure`, `cmake_build` and `build_single`) have no settled guard. `end_operation(token)` checks token ownership only for releasing the operation slot; it does not make event emission or `on_done`/binary callback dispatch idempotent. A duplicate or late callback could re-emit `LeVIXCppConfigured`/`LeVIXCppBuilt` and call the completion callback more than once. Production `run_cmd` invokes each process callback once, so this is a defensive-hardening gap; lock-rejected attempts still emit nothing.
* **L2 — Pre-existing reporting paths outside emitter isolation:** `M.show_output` and `vim.notify` calls on the normal configure/build/single-file paths before `finish` are not `pcall`-protected. A failure there can skip lifecycle emission and the completion callback and leave the operation lock held, as before R3. Only the new emitter's payload construction, User autocmd dispatch and fallback notification are isolated; this pre-existing behavior is out of R3 scope and not a regression.

P3-R3 gate evidence (on `main`, 2026-12-23):

```
$ GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false tests/run_all.sh
tests/cpp_overkill/test_p3_events.lua                 22 passed   0 failed   0 skipped
TOTAL                                                206 passed   0 failed   0 skipped
run_all: OK

$ nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_cpp.lua
LeVIX C++ tests: 53 passed, 0 failed, 0 skipped

$ nvim --headless -u NONE -l tests/helpers/syntax_check.lua
syntax check: 73 files, 0 failed

$ LEVIX_PROFILE= nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p1_profile.lua
P1 profile tests: 13 passed, 0 failed, 0 skipped

$ git diff --check
(no output)
$ git diff --quiet -- lazy-lock.json; echo $?
0
```

Pre-existing dirty files (`README.md`, `init.lua`, `lua/core/keymaps.lua`, `colors/dynamic.lua`, `lua/core/levix/dynamic.lua`) and `lazy-lock.json` were byte-identical to the pre-implementation baseline hashes.

### Builder → Debugger Integration — Phase 2: Candidate Discovery (2026-12-28)

Status: **CLOSED — ACCEPT WITH FINDINGS**. Independent post-implementation review completed: no Critical, High, or Medium findings; four documented Low findings; no remediation required before acceptance. Phase 1 records remain unchanged; Phase 3 not started.

Review scope: `lua/core/levix/cpp/build.lua`, `lua/core/levix/profiles/cpp_overkill/context.lua`, `tests/cpp/test_candidates.lua`, plus existing callers/tests for compatibility.

Independent review test evidence (as reported):

```
tests/cpp/test_candidates.lua                         8 passed, 0 failed, 0 skipped
tests/cpp/test_cpp.lua                               53 passed, 0 failed, 0 skipped
tests/cpp/test_build_result.lua                      11 passed, 0 failed, 0 skipped
tests/cpp_overkill/test_p3_context.lua               15 passed, 0 failed, 0 skipped
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false tests/run_all.sh
TOTAL                                               225 passed, 0 failed, 0 skipped
run_all: OK
syntax check: 76 files, 0 failed
git diff --check / git diff --cached --check: clean
```

Accepted Low findings:

* **L1 — Raw Makefile `link.txt` path derivation can normalize paths.** `scan_link_txt` derives the bindir with `vim.fs.dirname` (`lua/core/levix/cpp/build.lua:955-966`, especially `958`), which collapses repeated slashes. With a raw `build_dir` ending in `//`, target metadata yields a normalized path while the executable scan retains the raw double slash; discovery returns the declared path and counts the scanned executable as skipped (`build.lua:1114-1127`, `1148-1149`). A generator emitting `-o ./app` can similarly produce a declared path distinct from the scanned path. Affects raw-path preservation and diagnostic `skipped` count only; it does not select the wrong executable.
* **L2 — Timestamp retrieval failure is reported as `mtime = 0` and `unchanged = true`.** `file_mtime(path) or 0` (`build.lua:66-71`, `791`, `1125`) conflates failed/unknown `stat` with epoch 0. With `started > 0`, the candidate is marked `unchanged = true` (`1136`, `1146`); with no metadata and `started = 0`, the synthetic mtime satisfies `mtime >= started` and can be accepted. Misleads provenance metadata under transient stat failure; unknown timestamp is not distinguishable from real timestamp.
* **L3 — No tolerance for filesystem timestamp granularity or clock skew in timestamp fallback.** `walltime()` uses microsecond wall clock (`build.lua:115-123`) while filesystem `mtime` may be coarse/truncated or clock-skewed (`66-71`). A freshly produced artifact whose recorded mtime falls below `started` is rejected as unverifiable without metadata, or marked `unchanged = true` when declared (`1136`, `1146`). Limited to metadata-unavailable fallback and coarse-resolution filesystems; no fractional/truncation-boundary tests exist.
* **L4 — Early discovery failures omit `result.match` when `opts.target` is supplied.** `discovery_result` and early validation returns (`build.lua:1080-1097`) run before the optional match block (`1192-1194`), so invalid state/build-dir with `opts.target` returns `match = nil`; valid empty-dir discovery returns `match.status = "not_found"`. Inconsistent result shape for callers that always inspect `result.match` when supplying `opts.target`.

### Builder → Debugger Integration — Phase 3: Operation-local Build Results (2026-12-29)

Status: **CLOSED — ACCEPT WITH FINDINGS**. Implementation complete; independent post-implementation review complete; final verdict: ACCEPT WITH FINDINGS; no mandatory remediation required before closure; Phase 3 is formally closed.

Implementation:

* Operation-local build results: each accepted build owns a private operation record and returns a finalized Build Result, independent of mutable caller/project/profile state.
* Immutable operation snapshots captured after lock acquisition, including recursive `cache_variables` copies, single-read `build_dir`, and a captured `validate_build_dir` callback.
* Exactly-once finalization and settlement: one `build_result.finalize()` call per accepted build; success order is finalized result → `M.last` → owned lock release → protected event → callback; finalization failure releases the owned lock, reports protected, and invokes the legacy one-argument callback without a result, mirror event, or `M.last` write.
* Internal versus standalone configure ownership: internal configure runs under the parent build lock and ignores late/duplicate completion; standalone configure preserves its own operation lock, event ordering, and callback contract.
* Event failure isolation through protected caller-side emission/reporting and the existing event emitter protection.
* Explicit finalized-result consumption by Run/Debug through `build.discover_candidates()`; production Run/Debug no longer read the legacy `M.last` mirror.
* `M.last` preserved as the legacy compatibility mirror, updated only on successful settlement.

Independent verification (independently rerun during review, not merely implementation-reported):

```
$ tests/run_all.sh
TOTAL                                                247 passed   0 failed   0 skipped
run_all: OK

$ nvim --headless -u NONE -l tests/helpers/syntax_check.lua .
syntax check: 78 files, 0 failed

$ git diff --check
(no output; clean)

$ git diff --cached --check
(no output; clean)
```

Accepted Low findings:

* **L1 — Snapshot exception can strand the operation lock.** Location: `lua/core/levix/cpp/build.lua`. Post-lock option snapshot failures can escape before asynchronous completion and leave the operation lock held. Classified Low because normal built-in commands use plain validated option tables. Accepted without remediation.
* **L2 — Duplicate-basename target preference can select the first candidate.** Location: `lua/core/levix/cpp/init.lua`. Duplicate candidate basenames may cause Run/Debug to select the first match instead of reporting ambiguity. This is a correctness risk and should remain explicitly tracked for a separate future task. Existing behavior is retained for now; no Phase 3 remediation.
* **L3 — Single-file `silent_success` snapshot test is vacuous.** Location: `tests/cpp/test_build_operation.lua`. The synchronous test stub completes before caller options are mutated. The implementation currently snapshots the option correctly, but the test does not prove asynchronous snapshot isolation. Accepted without remediation.

Closure boundary:

* These findings are accepted and remain documented.
* No code remediation was performed.
* Phase 1 and Phase 2 remain unchanged.
* Phase 4 has not started.
* Any future L2 correction must be a separately scoped task.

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
- (2026-12-15) P2 health is availability-first: `:checkhealth` runs before any probe cache exists, so it lists every tool immediately (missing/old tools already have their advice) and starts the async probe. Versions replace "version unknown" only once `M.results` is populated; the section says so instead of blocking. The doctor float refreshes in place because a float buffer is safe to rewrite, while health output belongs to `:checkhealth`.
- (2026-12-15) Probe results are cached for the session and never invalidated automatically. Tool installations do not change while Neovim runs; restarting Neovim (or clearing `tools.results` in tests) re-probes.
- (2026-12-15) Registry entries carry extra fields beyond the spec (`label`, `missing_level`, `resolve`) so health severity and Mason-installed tools are data-driven rather than special-cased in health/doctor. `lld` accepts `ld.lld` (Ubuntu installs no plain `lld` binary), `fd` accepts `fdfind`, `cmake-format` accepts `gersemi`.
- (2026-12-15) P2 tests are split into `test_p2_tools.lua` (pure registry/parsing/probing) and `test_p2_doctor.lua` (command/float/health) so each commit is self-contained and testable: the registry commit has no dependency on the doctor module, and the doctor commit carries its own tests.
- (2026-12-15) The async doctor test replaces `tools.probe_all` with a scheduled stub instead of probing the host toolchain, keeping the test deterministic and independent of which tools are installed.
- (2026-12-16) `state.lua` uses `stdpath("state")/levix/cpp_state.json` per spec section 4.5 and migrates any legacy `cpp-overkill.json` entries on load without overwriting existing `cpp_state.json` keys.
- (2026-12-16) CMake minimum-version checks in `context.lua` are fail-closed and verified on demand via an async single-tool `tools.probe({ cmake_def }, ...)` cached locally (leaving `tools.results` untouched for `:LeVIXCppDoctor`), with epoch/sequence guards dropping stale callbacks.
- (2026-12-16) `context.targets(ctx)` discovers declared targets from `CMakeCache.txt` + generator metadata even when `build.last` is nil (after restarts), while validating `CMAKE_HOME_DIRECTORY`/`CMAKE_CACHEFILE_DIR` (when present) and realpath containment in `ctx.build_dir`.
- (2026-12-16) `cmake_clean` requires direct-child `build`/`build-<kind>` directories under `root` via `is_direct_kind_dir` unless `opts.preset_dir = true` is explicitly set (still gated by `validate_clean_dir` with `require_cache = true`).
- (2026-12-16) Note for sandboxed runs: `tests/run_all.sh` needs writable `~/.local/share/nvim/lazy` (for `test_p1_profile.lua` `nvim -u init.lua` child probes), `~/.gnupg` (for `test_update.lua` GPG-signed commits), and `~/.cache/ccache` (unless `CCACHE_DISABLE=1` is set). Running `tests/run_all.sh` outside the sandbox passes 152/152.
- (2026-12-20) P3-R1 keeps `build.lua` free of profile requires; optional `validate_build_dir` hooks only protect profile-mediated configure/build/clean operations, while direct low-level build API callers retain the independent clean-path safety only. Selection/preflight checks inspect current filesystem state and cannot eliminate residual TOCTOU races (symlink swaps/concurrent changes after validation).
- (2026-12-20) `tests/helpers/fixtures.lua` moved `cmake_presets` binary dirs from `<root>/build-<preset>` to `<root>/preset-<preset>` because `release` would now legitimately collide with the reserved `build-release` kind directory.
- (2026-12-20) P3-R2 keeps the P2 session-cache semantics: no automatic invalidation and no generation counter. Exactly-once per-entry settlement plus the `probe_all` completion guard make late callbacks harmless, so a completed cache can no longer be mutated by an old process callback. Spawn/probe failures remain cached until Neovim restarts, and rows now report them as warnings instead of healthy "version unknown" entries. Missing-only batches still complete synchronously, preserving the P2 timing contract; batches with at least one spawn remain asynchronous.
- (2026-12-23) P3-R3 emits `LeVIXCppBuilt` once for every accepted build attempt under the current process callback contract and `LeVIXCppConfigured` only for successful configures. Internal configure events fire while the parent build holds the operation lock; standalone events fire after lock release and before completion callbacks. `LeVIXCppTestsFinished` remains contract-only until P8 adds the test runner; it has no active emitter path yet.
- (2026-12-27) P3 formally CLOSED following the Final P3 Closure Audit (accepted with documented Low findings) and explicit human approval. P3-R1 accepted; P3-R2 accepted with four documented Low findings; P3-R3 accepted with two documented Low findings; P3-R4 independently accepted as-is. The closure audit did not rerun tests; latest recorded P3 runtime gate remains P3-R3 (`tests/run_all.sh` 206 passed, 0 failed, 0 skipped; syntax check 73 files, 0 failed). Accepted Low findings remain documented and are not claimed fixed; P3-R1 TOCTOU/profile-hook limitations remain documented. Next planned work is the separate Builder → Debugger integration task, not P4 implementation.
- (2026-12-28) Builder → Debugger Integration Phase 2 (Candidate Discovery) formally CLOSED with verdict ACCEPT WITH FINDINGS: no Critical, High, or Medium findings; four accepted Low findings (L1-L4); no remediation required before acceptance. Phase 1 records unchanged; Phase 3 not started.
