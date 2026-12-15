# LeVIX · C++ Overkill Profile — Build Spec for OpenCode

**Target agent:** OpenCode, model DeepSeek V4.1 Flash. Treat it as a fast model with limited reasoning depth: small steps, explicit files, hard gates, evidence for every claim.
**Spec version:** 1.0 (2026-12-15)
**Base repo state:** LeVIX, branch `fix/verified-findings` (8 fix commits) on top of `remediation-wip`.
**Verified on:** Neovim 0.13.0, CMake 4.5.1, Ninja, GNU Make, g++, clangd 18 (Linux x86_64).

---

## 0. How to use this document (for the human)

1. Merge or squash `fix/verified-findings` into `main` first (see "Before you start" below), then create `feat/cpp-overkill` from `main`.
2. Copy this file to `docs/CPP_OVERKILL_SPEC.md` in the repo. Create `docs/CPP_OVERKILL_PROGRESS.md` from the template in section 5.
3. **One phase per OpenCode session.** Paste the "Session prompt" (section 9) with the phase number. Use *plan* mode first, review the plan, then *build* mode.
4. After each phase, run the phase gate yourself. Do not trust the agent's report alone.
5. If the agent fails the same gate twice, stop the session and use the "Stuck prompt".
6. Merge phase by phase. Never let two phases overlap in one branch state.

**Before you start (one-time):**

```bash
git log --oneline main..fix/verified-findings          # you should see the 4 WIP commits + 8 fixes
git rebase -i main                                     # squash the 4 WIP commits into one clean commit
git switch main && git merge --ff-only fix/verified-findings
git switch -c feat/cpp-overkill
```

---

## 1. Agent rules (paste into `AGENTS.md` or the first message of every session)

```
R1  Read only the files listed under "Read first" plus targeted grep/sed ranges. Never dump a file over 200 lines into context.
R2  Verify, never assume. Neovim API: nvim --headless -u NONE -c 'lua print(type(vim.X))' -c q
    Tools: command -v X && X --version. Plugins: check the repo exists and is in lazy-lock.json. Paths: ls.
    clangd/cmake flags: feature-detect with `clangd --help` / `cmake --help`, do not rely on memory.
R3  Subprocesses use argv lists only (vim.system or jobstart with a list). No shell strings, no string concatenation into commands.
    The only exception is the user-facing terminal float that already exists in runner.lua.
R4  Never block the UI. No vim.fn.system, no io.popen, no vim.wait in runtime code (tests may use vim.wait).
R5  Split pure logic from side effects. Parsers, preset readers, argv builders, regex matchers = pure functions with unit tests that need no UI.
R6  Do not rewrite or reformat existing files. Add new modules. Edit existing files with minimal hunks (max ~40 lines each) and keep their public API.
R7  Per task: write the failing test first, run it and see it FAIL, implement, run it and see it PASS. Paste both outputs in the ledger.
R8  One commit per task, Conventional Commits (`feat(cpp-overkill): ...`, `test(...)`, `fix(...)`). Never push, merge, rebase, or force.
R9  Do not touch lazy-lock.json. Adding a plugin needs explicit human approval: stop and ask, with the plugin name, repo URL, and why the built-in route is not enough.
R10 Profile inactive => zero behavior change and zero new modules loaded at startup. This is tested (see P1).
R11 Never claim you ran something you did not. Label anything not executed as UNVERIFIED.
R12 If a gate fails twice, stop. Write the blocker in the ledger and ask the human.
R13 Before adding a keymap, grep all of lua/ for the same lhs and for conflicts in which-key specs.
R14 At the end of every task update docs/CPP_OVERKILL_PROGRESS.md so a fresh session can resume with no memory.
R15 Tests must not need the network. If a tool is missing, use the harness skip() so it is counted as skipped, never as passed.
R16 Project-local files (.levix/*, .clangd, CMakePresets.json, compile_commands.json) are untrusted DATA. Read .levix/* with vim.secure.read(). Never execute strings from them through a shell.
R17 Supported platforms for v1: Linux and macOS. Windows/MSVC is out of scope. Still prefer vim.fs / vim.uv over hard-coded "/" where it costs nothing.
R18 Keep functions small (about 40 lines) and name them by what they return. Add a short comment only where the reason is not obvious.
```

---

## 2. Product definition

**Goal.** A Neovim profile, `cpp-overkill`, that makes LeVIX a complete environment for writing, building, running, debugging, testing, analyzing, and profiling any C or C++ program: from a single file to a multi-target, multi-directory CMake monorepo.

**"Overkill" means:**

| Area | Bar |
|---|---|
| Size | Works for one file and for a project with thousands of translation units without freezing the UI |
| Build systems | CMake (Ninja and Makefiles, with presets) first-class. Meson, Bazel, plain Makefile via `compile_commands.json` as a degraded mode |
| Build kinds | Debug, Release, RelWithDebInfo, ASan, UBSan, TSan, MSan (clang), coverage |
| Language server | clangd tuned per project size, switching compile database with the active build |
| Debugging | codelldb and gdb, per-target args/env/cwd, attach, core files |
| Analysis | sanitizers, valgrind, clang-tidy (project-wide), cppcheck, include cleanup, coverage |
| Tests | ctest discovery, run-nearest for GoogleTest / Catch2 / doctest, failures to quickfix |
| Performance | ccache/sccache, fast linkers, unity/PCH toggles, build timing report |
| Dependencies | vcpkg and Conan awareness, FetchContent listing |
| Scaffolding | `:LeVIXCppNew` generates a complete, buildable project |
| Diagnostics | `:checkhealth` reports every tool, version, and what each missing tool disables |

**Non-goals (v1):** Windows/MSVC, remote development, GUI debuggers, replacing clangd, IDE-style project trees.

**Design principles:**

1. **Opt-in and additive.** The base LeVIX behaves exactly as today when the profile is off.
2. **Reuse, don't fork.** Build on `lua/core/levix/cpp/*`. Do not add `cmake-tools.nvim` or a second build engine.
3. **Argv-only, async-only, owner-token locks** (the patterns already in `build.lua`).
4. **Degrade gracefully.** Missing tool means one clear message and a disabled feature, never a stack trace.
5. **Everything testable without the UI.** Pure core, thin Neovim shell.

---

## 3. Verified facts about the base repo (re-verify before relying on them)

| # | Fact | How it was verified |
|---|---|---|
| F1 | Neovim >= 0.12 required; tested on 0.13.0 | `nvim --version` |
| F2 | C++ module: `lua/core/levix/cpp/{build,clangd,debug,init,project}.lua`; runner: `lua/core/levix/runner.lua`; commands: `lua/core/commands.lua` | file listing |
| F3 | Commands registered: `LeVIXCppConfigure/Build/Run/Debug/Clean` | `nvim_get_commands` |
| F4 | Buffer-local C++ keymaps exist: `<leader>bb`, `bc`, `bd`, `br`, `bx` | `nvim_buf_get_keymap` |
| F5 | Test runner: `nvim --headless -u tests/minimal_init.lua -l <file>`. After the fixes: 53 C++ tests pass, 0 skipped with cmake/ninja/clangd installed | ran suite |
| F6 | Build engine is argv-only, uses an operation owner token, resolves run targets from Ninja edges and Makefile `link.txt`, and refuses unverified executables | code read + tests |
| F7 | `clangd.lua` builds the clangd argv once when the LSP starts. It does not follow later changes (compile DB path, query drivers) | probe `build_cmd` before/after |
| F8 | The `tree-sitter` CLI is a hard prerequisite for nvim-treesitter (`main`). Without it all parsers fail silently; with it all 8 build | ran full config |
| F9 | Mason installs are async and partial. In a 65 s window only `stylua` and `google-java-format` finished. Installing `pyright`, `ruff`, `lua-language-server`, `codelldb` manually succeeded | ran full config |
| F10 | `dap.adapters.codelldb` is registered only if codelldb is already installed when the dap config runs. First debug on a fresh machine shows "codelldb not installed yet" | observed |
| F11 | After install, `:LeVIXCppDebug` starts a DAP session and stops at entry | ran end-to-end |
| F12 | `stylua` was observed attaching as an LSP client in a Lua buffer (likely `mason-lspconfig` automatic enable). Cause unconfirmed | observed |
| F13 | `:LeVIXCppRun` runs configure, build, then the binary in a toggleterm float, with an ENTER-to-close mapping | ran end-to-end |
| F14 | Linters/formatters not provisioned by Mason: clang-format, clang-tidy, prettier, eslint_d, checkstyle, htmlhint, stylelint | grep of ensure lists |
| F15 | Core CMake clean is restricted to `<root>/build` and requires `CMakeCache.txt` | code read + tests |

---

## 4. Architecture

### 4.1 Directory layout (new files only)

```
lua/core/levix/profiles/
  init.lua                    -- registry, activation, deactivation, :LeVIXProfile
  cpp_overkill/
    init.lua                  -- profile entry: setup(), teardown()
    config.lua                -- load/validate .levix/cpp.json (trusted read), defaults
    state.lua                 -- per-user state (preset/kind/target/args) in stdpath("state")
    tools.lua                 -- tool registry + version detection (pure + async probe)
    health.lua                -- :checkhealth section
    presets.lua               -- CMakePresets.json reader (pure)
    kinds.lua                 -- build kinds -> cache variables (pure)
    context.lua               -- active context (root, preset, kind, target) + events
    clangd_ext.lua            -- .clangd generator, DB switching, extra commands
    launch.lua                -- per-target run/debug configurations
    dap_ext.lua               -- adapter registration on demand, gdb/codelldb configs
    sanitize.lua              -- sanitizer runs + report parsers (pure parsers)
    analyze.lua               -- clang-tidy / cppcheck / IWYU jobs
    coverage.lua              -- gcov/llvm-cov
    tests.lua                 -- ctest discovery/run + gtest/catch2/doctest parsers
    perf.lua                  -- launcher/linker detection, .ninja_log report
    nav.lua                   -- header/source switch, symbols, include helpers
    snippets.lua              -- snippet set (only if an engine exists)
    deps.lua                  -- vcpkg/conan/FetchContent
    scaffold.lua              -- :LeVIXCppNew
    status.lua                -- statusline provider + :LeVIXCppInfo
tests/helpers/harness.lua     -- shared test(), skip(), eq(), summary()
tests/helpers/fixtures.lua    -- generates fixture projects in temp dirs
tests/helpers/syntax_check.lua
tests/cpp_overkill/test_p<N>_*.lua
tests/run_all.sh
docs/CPP_OVERKILL_SPEC.md
docs/CPP_OVERKILL_PROGRESS.md
docs/cpp-overkill.md          -- user manual (written in the last phase)
```

### 4.2 Profile activation

Priority (first match wins): `LEVIX_PROFILE=cpp-overkill` env var, then `vim.g.levix_profile`, then user command `:LeVIXProfile cpp-overkill`. Project-local activation via `.levix/profile` is **not** allowed in v1 (security).

When inactive: nothing from `profiles/cpp_overkill/*` may be in `package.loaded` after startup (tested).
When active: modules load lazily, triggered by `FileType c,cpp,cmake`, by commands, or by keymaps.

### 4.3 Events (decoupling)

All coordination goes through `User` autocmds with `data = { root = ..., ... }`:

| Event | Fired when | Typical listeners |
|---|---|---|
| `LeVIXCppContextChanged` | preset, kind, or target changed | clangd_ext, status |
| `LeVIXCppConfigured` | configure finished OK | clangd_ext (new DB), presets cache |
| `LeVIXCppBuilt` | build finished (ok or not) | perf (ninja log), status |
| `LeVIXCppTestsFinished` | a test run finished | quickfix, status |

### 4.4 Project config: `.levix/cpp.json` (committed, shared)

```json
{
  "version": 1,
  "preset": "debug",
  "kind": "debug",
  "targets": {
    "app": { "args": ["--verbose"], "env": { "FOO": "1" }, "cwd": "${root}/data" }
  },
  "sanitizers": { "asan": { "options": "detect_leaks=1" } },
  "clangd": { "extraArgs": [], "queryDrivers": [] },
  "build": { "jobs": 8, "launcher": "ccache", "linker": "mold" }
}
```

Rules: read with `vim.secure.read` (asks the user to trust the file once). Placeholders: `${root}`, `${build}`. Unknown keys are ignored with one warning. Invalid JSON gives one notification and defaults. **Nothing in this file is ever passed to a shell.**

### 4.5 Per-user state: `stdpath("state")/levix/cpp_state.json`

Keyed by project root: `{ preset, kind, target, args_override }`. Never written inside the project.

### 4.6 Test conventions

* Shared harness `tests/helpers/harness.lua` with `test(name, fn)`, `skip(reason)`, `eq(a, b, msg)`, `summary()`.
  **`skip()` must throw a sentinel that `test()` catches and counts as skipped only** (the old harness counted skips as passes).
* Run one file: `nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p2_tools.lua`
* Run everything: `tests/run_all.sh` (aggregates exit codes; prints per-file totals).
* Fixture projects are generated into temp dirs by `tests/helpers/fixtures.lua`, never checked in as large trees.

---

## 5. Ledger template: `docs/CPP_OVERKILL_PROGRESS.md`

```markdown
# C++ Overkill progress ledger

| Phase | Status | Branch/commit | Gate result | Date |
|---|---|---|---|---|
| P0 | todo | | | |
| P1 | todo | | | |
...

## Current phase notes
- Task N.M: <what was done>. Fail-before: <1 line of output>. Pass-after: <1 line of output>.

## Blockers
- (none)

## UNVERIFIED claims
- (none)

## Decisions
- (date) <decision and reason>
```

---

## 6. Phases

Common gate for **every** phase (in addition to the phase-specific one):

```bash
tests/run_all.sh                       # exit 0, 0 failed
nvim --headless -u NONE -l tests/helpers/syntax_check.lua   # every .lua file loads
git diff --check
LEVIX_PROFILE= nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p1_inactive.lua  # from P1 on
```

---

### Phase 0 — Baseline and guardrails

**Goal:** a green, measurable starting point and the shared test infrastructure.
**Depends on:** nothing.
**Read first:** `AGENTS.md`, `tests/minimal_init.lua`, the first 60 lines of `tests/cpp/test_cpp.lua`, `lua/core/levix/cpp/init.lua`.

**Tasks**
* **0.1** Run the baseline: `nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_cpp.lua` and each `tests/core/test_*.lua`. Record totals in the ledger. Expected for C++: `53 passed, 0 failed, 0 skipped`.
* **0.2** Create `tests/helpers/harness.lua` with correct skip accounting. Test: a test that calls `skip()` must be reported as skipped and not passed (`passed + skipped + failed == total`).
* **0.3** Create `tests/helpers/syntax_check.lua` (loadfile every `.lua`, exit non-zero on error) and `tests/run_all.sh`.
* **0.4** Create `tests/helpers/fixtures.lua` with generators: `single_cpp(dir)`, `cmake_basic(dir)`, `cmake_nested(dir, levels, generator_hint)`, `cmake_failing_link(dir)`. Each returns the root path. Reuse the nested generator logic from the existing nested-target test instead of inventing a new one.
* **0.5** Create the ledger and copy this spec into `docs/`.

**Gate:** `tests/run_all.sh` passes and prints a total that equals the sum of the individual files. The harness self-test proves skip accounting.
**Pitfalls:** do not modify `tests/cpp/test_cpp.lua`. New tests use the new harness only.
**Commits:** `test: add shared harness with correct skip accounting`, `test: add fixtures and syntax check`, `docs: add overkill spec and ledger`.

---

### Phase 1 — Profile framework

**Goal:** an opt-in profile switch with zero cost when off.
**Depends on:** P0.
**Read first:** `init.lua`, `lua/config/lazy.lua`, `lua/core/commands.lua` (only the command-registration style), `lua/core/levix/health.lua`.

**Tasks**
* **1.1** `profiles/init.lua`: registry `register(name, spec)`, `activate(name)`, `deactivate()`, `active()`. Activation order: env, `vim.g.levix_profile`, command. `spec = { setup = fn, teardown = fn }`.
* **1.2** `:LeVIXProfile [name|off]` with completion. Notify on unknown names.
* **1.3** `profiles/cpp_overkill/init.lua`: `setup()` registers lazy hooks (FileType `c,cpp,cmake`, commands). `teardown()` removes autocmds, user commands, and buffer-local keymaps it created (track them in a table).
* **1.4** Hook the framework into startup with one line in the existing startup path (find where `core.commands` is required). Keep the hunk tiny.
* **1.5** Health: a "profiles" section in `:checkhealth core.levix` showing the active profile.

**Tests**
* `inactive: no module under core.levix.profiles.cpp_overkill is in package.loaded after startup`
* `activate/deactivate round-trip leaves commands, autocmds, and keymaps as before` (snapshot `nvim_get_commands`, `nvim_get_autocmds`, buffer keymaps)
* `unknown profile name notifies once and does not error`

**Gate:** common gate. Soft startup budget: `nvim --startuptime` median of 10 runs with the profile off must not exceed baseline by more than 5 ms.
**Pitfalls:** do not call `require` on profile modules at the top level of any file that loads at startup. Use functions that require on demand.
**Commits:** `feat(profiles): add profile registry and :LeVIXProfile`, `feat(cpp-overkill): add profile skeleton`.

---

### Phase 2 — Tool registry and doctor

**Goal:** know exactly which tools exist, which versions, and what each missing tool disables.
**Depends on:** P1.
**Read first:** `lua/core/levix/health.lua`, `lua/plugins/formatter.lua`, `lua/plugins/linter.lua` (executable maps only).

**Tasks**
* **2.1** `tools.lua`: a data table. Each entry: `id`, `bins` (candidate names), `version_args`, `version_pattern`, `min`, `enables` (list of features), `install` (`apt`, `dnf`, `pacman`, `brew` one-liners).
  Entries: gcc, g++, clang, clang++, cmake (recommend >= 3.21 for presets v3), ninja, make, ccache, sccache, mold, lld, clangd, clang-tidy, clang-format, cppcheck, include-what-you-use, valgrind, gdb (>= 14 for native DAP), lldb, codelldb (Mason), rr, perf, llvm-cov, llvm-profdata, gcov, gcovr, lcov, vcpkg, conan, doxygen, cmake-format or gersemi, bear, rg, fd, tree-sitter.
* **2.2** Pure `parse_version(output, pattern)` and `compare(a, b)` with tests on real captured outputs (store 10 short samples in the test file).
* **2.3** Async probe `probe_all(cb)` using `vim.system` with a timeout per tool (2 s) and caching per session.
* **2.4** Health integration: for each tool print OK/WARN/ERROR with version, and for missing/old tools list the disabled features and the install hint.
* **2.5** `:LeVIXCppDoctor` opens a float with the same report.

**Tests:** version parsing for gcc, clang, cmake, ninja, gdb, valgrind, cppcheck, clang-tidy, ccache, mold outputs; missing tool; too-old tool; probe timeout does not hang (use a fake bin script that sleeps).
**Gate:** common gate; `:checkhealth core.levix` output lists `tree-sitter` and every entry above.
**Pitfalls:** never run version commands synchronously on the main thread. Tools like `valgrind --version` print to stdout, some print to stderr. Handle both.
**Commits:** `feat(cpp-overkill): tool registry and version parsing`, `feat(cpp-overkill): doctor and health integration`.

---

### Phase 3 — Presets, build kinds, multiple build directories

**Goal:** the profile understands `CMakePresets.json` and can keep several build trees per project.
**Depends on:** P2.
**Read first:** `lua/core/levix/cpp/build.lua` (the functions that compute `build_dir`, `configure`, `find_target_executables`, `validate_clean_*`), `lua/core/levix/cpp/project.lua`.

**Tasks**
* **3.0** Harden `validate_clean_dir` (it is currently tautological): resolve realpaths, require the build dir to be inside the project root, not a symlink escaping it, and require `CMakeCache.txt`. Test with a symlink pointing outside the root and with `..` segments.
* **3.1** `presets.lua` (pure): `read(root)` merges `CMakePresets.json` and `CMakeUserPresets.json`, follows `include`, applies `inherits`, hides `hidden` presets, evaluates only simple `condition` (host OS), expands `${sourceDir}` and `${presetName}`. Returns `{ configure = {...}, build = {...}, test = {...}, errors = {...} }` with each configure preset's resolved `binaryDir`. Do not reimplement CMake's full macro language: unknown macros leave the preset flagged `unresolved`.
* **3.2** `kinds.lua` (pure): map kind to cache variables and a build-dir name.

| Kind | Cache variables | Notes |
|---|---|---|
| debug | `CMAKE_BUILD_TYPE=Debug` | default dev |
| release | `CMAKE_BUILD_TYPE=Release` | |
| relwithdebinfo | `CMAKE_BUILD_TYPE=RelWithDebInfo` | profiling |
| asan | Debug + `-fsanitize=address,undefined -fno-omit-frame-pointer` | gcc or clang |
| tsan | Debug + `-fsanitize=thread` | not combinable with asan |
| msan | Debug + `-fsanitize=memory -fsanitize-memory-track-origins` | clang only |
| coverage | Debug + `--coverage` (gcc) or `-fprofile-instr-generate -fcoverage-mapping` (clang) | |

  Flags go into `CMAKE_CXX_FLAGS`, `CMAKE_C_FLAGS`, and `CMAKE_EXE_LINKER_FLAGS` for that kind's dedicated build dir.
* **3.3** `context.lua`: active `{ root, preset?, kind, target?, build_dir }`. Persist in `state.lua`. Fire `LeVIXCppContextChanged`.
* **3.4** Extend configure/build/clean so that, when the profile is active, they use the context: `cmake --preset X` / `cmake --build --preset Y` when a preset is active, otherwise `-S root -B <kind build dir>`. Preserve the legacy `<root>/build` for the default kind so existing behavior and tests keep working.
* **3.5** Pickers `:LeVIXCppPreset`, `:LeVIXCppKind`, `:LeVIXCppTarget` (vim.ui.select). Target list comes from the existing resolver (Ninja edges / link.txt), not from guessing. Keymaps: `<leader>bp`, `<leader>bk`, `<leader>bt` (after R13 check).
* **3.6** Generalized clean: only `build` or `build-<kind>` directories under the root, or a preset `binaryDir` that passes the hardened check.

**Tests:** presets with `include`, `inherits`, `hidden`, user presets overriding; unresolved macro flagged; each kind produces expected cache variables; real cmake: configure+build in `debug` and `asan` dirs side by side, both with correct targets; clean removes only the selected dir; the existing 53 C++ tests still pass.
**Gate:** common gate plus the full original suite unchanged.
**Pitfalls:** presets `version` varies. Read `cmakeMinimumRequired` and the `version` field; if the installed cmake is older, show one clear message and fall back to kinds. Never shell out to parse JSON; use `vim.json.decode`.
**Commits:** `fix(cpp): harden clean-dir validation`, `feat(cpp-overkill): presets reader`, `feat(cpp-overkill): build kinds`, `feat(cpp-overkill): context and pickers`.

---

### Phase 4 — clangd, tuned and switchable

**Goal:** clangd follows the active build and scales with project size.
**Depends on:** P3.
**Read first:** `lua/core/levix/cpp/clangd.lua`, the clangd block in `lua/plugins/lsp.lua`.

**Tasks**
* **4.1** Feature detection: run `clangd --help` once and record which flags exist (`--background-index-priority`, `--pch-storage`, `--malloc-trim`, `-j`, `--limit-results`, `--header-insertion`, `--completion-style`, `--clang-tidy`). Only pass flags that exist.
* **4.2** Pure `build_cmd(opts)`: takes `{ db_dir, query_drivers, extra_args, tu_count, ncpu, features }` and returns an argv list. Size heuristic from `compile_commands.json` entry count: over 2000 TUs means `--pch-storage=disk` and low background priority; `-j = max(2, ncpu // 2)`; otherwise defaults with `--background-index`.
* **4.3** DB switching: on `LeVIXCppContextChanged` and `LeVIXCppConfigured`, point clangd at the active build dir. First try `workspace/didChangeConfiguration` with the compile-database path setting (verify this against clangd's actual behavior by reading `clangd --help` and testing with a fixture); if that fails, restart the clangd client with the new argv. Fixes finding F7.
* **4.4** `:LeVIXCppClangdInit`: write `.clangd` **only if absent**, from a template with `CompileFlags`, `Diagnostics` (`UnusedIncludes: Strict`, `MissingIncludes: Strict` if supported), `Index`, `InlayHints`, and `ClangTidy` Add/Remove lists. Never overwrite.
* **4.5** Extras via built-in APIs (verify each exists with R2): inlay hints toggle, switch source/header using the clangd request `textDocument/switchSourceHeader`, symbol info, call hierarchy, type hierarchy. Keymap `<leader>bh` for header/source.
* **4.6** `:LeVIXCppClangdStatus`: client name, root, argv, DB path, index progress if available.

**Tests:** pure `build_cmd` for small/large/missing-feature inputs; DB switching (start clangd on fixture, switch to second build dir, assert the client's DB path changed); `.clangd` generator never overwrites an existing file; switch-header returns the paired file on a fixture.
**Gate:** common gate. Skip clangd-live tests with `skip()` if clangd is not installed.
**Pitfalls:** query-driver globs must be absolute paths. The previous implementation computed argv once. Do not cache it across context changes.
**Commits:** `feat(cpp-overkill): clangd argv builder and feature detection`, `feat(cpp-overkill): switch compile database with context`, `feat(cpp-overkill): clangd init and extras`.

---

### Phase 5 — Debugging

**Goal:** debug any target with its own args/env/cwd, with codelldb or gdb, without first-run surprises.
**Depends on:** P3, P4.
**Read first:** `lua/core/levix/cpp/debug.lua`, `lua/plugins/debugger.lua` (the codelldb adapter and C++ configurations only).

**Tasks**
* **5.1** `launch.lua`: resolve launch settings for a target from `.levix/cpp.json` (trusted read) and per-user overrides. Pure `expand(value, ctx)` for `${root}` and `${build}`.
* **5.2** `dap_ext.lua`: `ensure_adapter(name, cb)`. If the Mason package is missing, offer to install, then register the adapter when the install handle fires `closed` successfully. Fixes finding F10 (no restart required).
* **5.3** Configurations for the active target: *Launch (stop at entry)*, *Launch (run to breakpoint)*, *Launch with args prompt*, *Attach to PID* (process picker), *Core file*, *gdb native DAP* (only when gdb >= 14: `gdb --interpreter=dap`).
* **5.4** Breakpoints UX: persistent breakpoints per project (saved under state, restored on open), conditional and log points mappings, "run to cursor", "restart".
* **5.5** Toggle `stopOnEntry` per session; remember per target.
* **5.6** Make `:LeVIXCppDebug` pick the adapter by availability: codelldb, else gdb DAP, else a clear message.

**Tests:** `expand` placeholders; `ensure_adapter` with a fake registry (installed, missing, install success, install failure); target launch config merge; live DAP test with codelldb on the nested fixture, skipped when codelldb is absent (assert a session starts and stops at entry); gdb DAP live test skipped if gdb < 14.
**Gate:** common gate. Manual check, recorded in the ledger as MANUAL: debug a `std::vector<std::string>` and note whether the variables pane is readable.
**Pitfalls:** `dap.run` is async. Tests must wait on the session, not sleep. Do not leave debuggee processes behind (terminate in test teardown).
**Commits:** `feat(cpp-overkill): launch configs`, `feat(cpp-overkill): adapter on demand`, `feat(cpp-overkill): persistent breakpoints`.

---

### Phase 6 — Sanitizers, valgrind, coverage

**Goal:** one command to build with a sanitizer, run, and jump to the findings.
**Depends on:** P3, P5.
**Read first:** `lua/core/levix/cpp/build.lua` (`set_quickfix`, `parse_diagnostics`), `kinds.lua`.

**Tasks**
* **6.1** `sanitize.lua`: `:LeVIXCppSanitize [asan|ubsan|tsan|msan|valgrind]`: switch to the kind's build dir, build, run the target with the right env (`ASAN_OPTIONS`, `UBSAN_OPTIONS=print_stacktrace=1`, `TSAN_OPTIONS`), capture stderr.
* **6.2** Pure parsers (one function each, each returns quickfix items):
  * ASan/LSan: header `==PID==ERROR: AddressSanitizer: <kind>`, frames `#N 0x... in <fn> <file>:<line>[:<col>]`, leak summaries `Direct leak of N byte(s)`.
  * UBSan: `<file>:<line>:<col>: runtime error: <message>`.
  * TSan: `WARNING: ThreadSanitizer: <kind>`, frames `#N <fn> <file>:<line>[:<col>] (<bin>+0x...)`.
  * Valgrind: `==PID== <kind>`, frames `at|by 0x...: <fn> (<file>:<line>)`.
  Test each against **real output** generated in the test from a tiny buggy fixture program (heap-use-after-free, signed overflow, data race, leak). Skip a test when the compiler lacks that sanitizer.
* **6.3** `coverage.lua`: gcc path (`--coverage`, `gcovr --lcov`) and clang path (`llvm-profdata merge`, `llvm-cov export -format=lcov`). Parse lcov `DA:line,count` lines into signs on open buffers; `:LeVIXCppCoverage` toggles. Report overall percentage in `:LeVIXCppInfo`.
* **6.4** Guard rails: refuse `asan+tsan` combos; refuse `msan` unless the compiler is clang; show why.

**Tests:** parsers on captured real output; combos refused; coverage lcov parser on a small `.info` sample; end-to-end on the buggy fixture for asan and ubsan (skipped if unsupported).
**Gate:** common gate.
**Pitfalls:** file paths in reports can be relative to the build dir. Resolve against the build dir. Strip ANSI sequences before parsing.
**Commits:** `feat(cpp-overkill): sanitizer runs and parsers`, `feat(cpp-overkill): valgrind`, `feat(cpp-overkill): coverage signs`.

---

### Phase 7 — Static analysis

**Goal:** project-wide analysis that never blocks the editor.
**Depends on:** P3, P4.
**Read first:** `lua/plugins/linter.lua`, `parse_diagnostics` in `build.lua`.

**Tasks**
* **7.1** `analyze.lua` job runner: async, cancellable (`:LeVIXCppAnalyzeCancel`), progress via notification at most once per second, owner-token lock shared with build operations.
* **7.2** clang-tidy: `run-clang-tidy -p <build_dir> -quiet` when available, else iterate files from `compile_commands.json` with `clang-tidy -p`. Output `file:line:col: severity: message [check]` goes into quickfix (reuse the existing diagnostics parser, extend only if needed).
* **7.3** cppcheck: `cppcheck --project=<build>/compile_commands.json --enable=warning,style,performance,portability --inline-suppr -j N --template='{file}:{line}:{column}: {severity}: {message} [{id}]'`. Parse stderr into quickfix.
* **7.4** Include cleanup: first-class path is clangd's own include-cleaner diagnostics (enabled in `.clangd`, P4). Optional `include-what-you-use` via `iwyu_tool.py -p <build>`: show output in a report buffer (do not force it into quickfix).
* **7.5** Filters: analyze current file, changed files (`git diff --name-only`, argv only), or whole project.

**Tests:** parsers on captured clang-tidy and cppcheck output; job cancel leaves no child processes (check with `vim.uv.kill(pid, 0)`); lock conflicts with a running build; skipped when tools are absent.
**Gate:** common gate. Soft perf: a 200-file synthetic project must keep event-loop stalls under 100 ms during analysis (heartbeat timer test).
**Pitfalls:** huge outputs. Cap quickfix at a configurable limit (default 5000) and say so.
**Commits:** `feat(cpp-overkill): analysis job runner`, `feat(cpp-overkill): clang-tidy and cppcheck`, `feat(cpp-overkill): include cleanup helpers`.

---

### Phase 8 — Tests (ctest, GoogleTest, Catch2, doctest)

**Goal:** discover, run, and re-run tests with failures in quickfix.
**Depends on:** P3.
**Read first:** `lua/core/levix/cpp/build.lua` (the run path), the harness only for style.

**Tasks**
* **8.1** Discovery: `ctest --test-dir <build> --show-only=json-v1` parsed into `{ name, command[], properties }`. Pure parser, tested on a captured sample.
* **8.2** `:LeVIXCppTest [all|failed|nearest|<regex>]`:
  * all: `ctest --test-dir B --output-on-failure -j N`
  * failed: `--rerun-failed`
  * regex: `-R <regex>`
  * repeat until fail: `--repeat until-fail:N`
* **8.3** Nearest test: Treesitter query finds the enclosing `TEST/TEST_F/TEST_P(Suite, Name)`, Catch2 `TEST_CASE("name")`/`SCENARIO`, doctest `TEST_CASE("name")`. Build the filter: gtest `--gtest_filter=Suite.Name`, Catch2 `"name"`, doctest `-tc=name`. Run the matching executable (from the ctest `command` field) directly, argv only.
* **8.4** Failure parsers to quickfix: gtest `file:line: Failure`, Catch2 `file:line: FAILED:`, doctest `file:line: ERROR:`. Pure, tested on real output from fixtures.
* **8.5** Fixture without network: a tiny hand-written test main (no external framework) registered with `add_test`, plus a gtest-style output sample file for parser tests. A live gtest test runs only if `find_package(GTest)` works, otherwise skip.
* **8.6** Keymap `<leader>bT` opens the test menu.

**Tests:** json parser, three failure parsers, nearest-test detection for the three frameworks (use sample buffers with Treesitter), ctest live run on the fixture (pass, fail, rerun-failed).
**Gate:** common gate.
**Pitfalls:** ctest may be absent from builds that never called `enable_testing()`. Detect and say so.
**Commits:** `feat(cpp-overkill): ctest discovery and runner`, `feat(cpp-overkill): nearest test`, `feat(cpp-overkill): test failure parsers`.

---

### Phase 9 — Build performance

**Goal:** fast rebuilds and visibility into slow ones.
**Depends on:** P3.
**Read first:** configure code in `build.lua`, `tools.lua`.

**Tasks**
* **9.1** `perf.lua`: detect ccache or sccache and add `-DCMAKE_CXX_COMPILER_LAUNCHER`/`-DCMAKE_C_COMPILER_LAUNCHER` on **fresh** configures only (never silently change an existing cache; offer `:LeVIXCppPerf apply`).
* **9.2** Linker: detect mold, lld. Use `CMAKE_LINKER_TYPE` when the installed cmake supports it (3.29+; verify with `cmake --help-variable CMAKE_LINKER_TYPE`), otherwise `-fuse-ld=<name>` in the exe/shared linker flags.
* **9.3** Generator: when profile active, fresh configure prefers `-G Ninja` if ninja exists. Existing caches keep their generator.
* **9.4** Toggles: `-DCMAKE_UNITY_BUILD=ON`, `-ftime-trace` (clang only). Show current toggles in `:LeVIXCppInfo`.
* **9.5** Build timing report: parse `<build>/.ninja_log` (tab-separated `start end mtime output hash`; header `# ninja log v5`), show the 15 slowest outputs and total. Verify the header version on your ninja; refuse unknown versions with a message.
* **9.6** Parallelism: `--parallel N` from `.levix/cpp.json` or `ncpu`; never exceed `2 * ncpu`.

**Tests:** `.ninja_log` parser on a captured file and on a log produced by a real tiny build; launcher added only on fresh configure; linker choice logic with a fake tool table; unknown log version refused.
**Gate:** common gate.
**Pitfalls:** do not force a launcher when the tool is missing. Report, don't fail.
**Commits:** `feat(cpp-overkill): launcher and linker detection`, `feat(cpp-overkill): ninja build timing report`.

---

### Phase 10 — Navigation and editing

**Goal:** moving around and editing big C++ code feels fast.
**Depends on:** P4.
**Read first:** `lua/plugins/telescope.lua`, `lua/plugins/formatter.lua`, `lua/plugins/treesitter.lua`, snippet/completion spec files (find which engine exists).

**Tasks**
* **10.1** Navigation: workspace symbols picker (check the telescope builtin name before using it), document symbols, include jump (`gf`-style resolving through the compile database's `-I` flags for the current file), references with a quickfix fallback.
* **10.2** Formatting: conform `clang-format` for c/cpp using the nearest `.clang-format`. `:LeVIXCppFormatInit [LLVM|Google|Chromium|Mozilla|WebKit|Microsoft|GNU]` writes `.clang-format` via `clang-format -style=<X> -dump-config` only if absent. Also `cmake-format` or `gersemi` for CMake files if installed. Use `lsp_format = "fallback"` rather than the deprecated `lsp_fallback`.
* **10.3** Treesitter: confirm the `cpp` and `cmake` parsers (cmake only if present in the ensure list, else report); enable `vim.treesitter.foldexpr()` for c/cpp as an opt-in toggle.
* **10.4** Snippets (only if an engine exists; otherwise skip and record why): class rule-of-zero/five, pimpl, CRTP, RAII guard, `main`, gtest fixture, template function, `#pragma once`, include guard, doxygen block.
* **10.5** `:LeVIXCppDoc`: generate a Doxygen comment from the function signature under the cursor using Treesitter (`@brief`, `@param`, `@return`, `@tparam` for templates).

**Tests:** include resolver (pure) on a sample compile command; format-init never overwrites; doc generator on 5 signatures (free fn, method, template, constructor, operator); snippet file valid for the detected engine.
**Gate:** common gate.
**Pitfalls:** do not auto-format on save if no `.clang-format` exists unless the user opted in (setting in `.levix/cpp.json` or `vim.g`).
**Commits:** `feat(cpp-overkill): navigation helpers`, `feat(cpp-overkill): format init`, `feat(cpp-overkill): doxygen and snippets`.

---

### Phase 11 — Dependencies and scaffolding

**Goal:** know where dependencies come from and create new projects correctly.
**Depends on:** P3, P8.
**Read first:** `lua/core/levix/newweb.lua` (for the template/preflight pattern after the fix), `templates/`.

**Tasks**
* **11.1** `deps.lua`: detect `vcpkg.json`, `conanfile.txt|py`, `FetchContent_Declare`, `find_package(...)` (cheap text scan, bounded size). `:LeVIXCppDeps` shows a summary (read-only).
* **11.2** vcpkg: if `VCPKG_ROOT` is set, a manifest exists, and the active configure has no toolchain, offer `-DCMAKE_TOOLCHAIN_FILE=$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake`.
* **11.3** Conan (v2): if a conanfile exists and `conan_toolchain.cmake` is missing, offer `conan install . --output-folder=<build> --build=missing` as an argv job, then configure with the generated toolchain.
* **11.4** `scaffold.lua`: `:LeVIXCppNew <name> [exe|lib|header|workspace]`. Preflight templates before creating the directory (same pattern as the fixed `newweb`). Generates `CMakeLists.txt` (cmake_minimum_required 3.21, `project(<name> LANGUAGES CXX)`, `CMAKE_CXX_STANDARD 20`, required, `CMAKE_EXPORT_COMPILE_COMMANDS ON`, an interface warnings target), `CMakePresets.json` (debug, release, asan, tsan, coverage), `.clang-format`, `.clang-tidy`, `.clangd`, `.gitignore`, `src/`, `include/`, `tests/` with a dependency-free test, `README.md`, `.levix/cpp.json`.
* **11.5** `--no-tests` and `--std=17|20|23` flags.

**Tests:** deps scanners on fixtures; scaffold preflight failure leaves no directory; **end-to-end**: scaffold exe, configure+build+ctest in a temp dir, all succeed; scaffold lib and header-only likewise.
**Gate:** common gate.
**Pitfalls:** project names: accept `[A-Za-z][A-Za-z0-9_-]*` only. Refuse path separators.
**Commits:** `feat(cpp-overkill): dependency detection`, `feat(cpp-overkill): scaffolding`.

---

### Phase 12 — UX, docs, final audit

**Goal:** discoverable, documented, measured.
**Depends on:** all previous.
**Read first:** statusline plugin spec (find it), `lua/plugins/which-key.lua`, `README.md`.

**Tasks**
* **12.1** `status.lua`: `get()` returns a short string such as `cpp:debug|ninja|app`. Integrate with the statusline plugin if present (add a component), otherwise expose `vim.g.levix_cpp_status`.
* **12.2** `:LeVIXCppInfo`: float with preset, kind, target, build dir, generator, DB path, clangd state, launcher/linker, tools summary, coverage.
* **12.3** Which-key: group labels for all new `<leader>b*` keys. Final keymap table (verify conflicts, R13):

| Key | Action |
|---|---|
| `<leader>bp` | pick preset |
| `<leader>bk` | pick kind |
| `<leader>bt` | pick target |
| `<leader>ba` | set run args |
| `<leader>bs` | sanitizer run |
| `<leader>bT` | test menu |
| `<leader>bl` | project-wide analysis |
| `<leader>bm` | build timing report |
| `<leader>bi` | info |
| `<leader>bh` | switch header/source |

* **12.4** Docs: `docs/cpp-overkill.md` user manual (workflow per task: new project, add preset, debug, sanitize, test, analyze), README section, `AGENTS.md` update if it is tracked.
* **12.5** Final audit script `tests/audit_cpp_overkill.sh`: runs all tests, `:checkhealth core.levix`, startup measurement with the profile on/off, the stress harness (section 8).

**Gate:** section 8 acceptance matrix all green.
**Commits:** `feat(cpp-overkill): status and info`, `docs(cpp-overkill): manual and readme`, `test(cpp-overkill): final audit`.

---

### Phase 13 — Optional (only after P12 is merged and the human asks)

* Cross-compile toolchain files per preset, `qemu-user` runner.
* devcontainer file generator.
* `rr` record/replay via gdb (experimental; document the limits).
* `perf record` + flamegraph viewer.
* neotest adapters (needs approval under R9).

---

## 7. Fixtures catalog (generated, not committed as trees)

| Fixture | Purpose |
|---|---|
| `single_cpp` | one file, no CMake |
| `cmake_basic` | one target |
| `cmake_nested(levels)` | `add_subdirectory` chain; tests Makefile/Ninja discovery at 2, 4, 6 levels |
| `cmake_presets` | presets with include, inherits, hidden, user presets |
| `cmake_failing_link` | undefined reference for linker diagnostics |
| `buggy_sanitizers` | heap-use-after-free, signed overflow, data race, leak |
| `cmake_tests` | `enable_testing()` + `add_test` with a dependency-free test binary |
| `cmake_multi_target` | several executables, one unchanged between builds |
| `synthetic_large(n)` | N small TUs across many dirs for scale tests |

---

## 8. Final acceptance matrix and stress checks

**Functional (all must pass on a Linux box with cmake, ninja, make, g++, clangd):**

| # | Check | Evidence required |
|---|---|---|
| A1 | `tests/run_all.sh` | 0 failed; skipped count reported and justified |
| A2 | Profile off | no profile modules in `package.loaded`; startup delta <= 5 ms median of 10 |
| A3 | Profile on, open `main.cpp` in `cmake_basic` | clangd attached with the right DB; `<leader>bb/br/bd` work |
| A4 | Presets fixture | picker lists configure presets; build uses `cmake --preset` |
| A5 | Nested fixture, Makefiles and Ninja, levels 2/4/6 | target found on first build and on no-op rebuild |
| A6 | asan on `buggy_sanitizers` | quickfix has file:line items |
| A7 | tests fixture | ctest all, failed-only, nearest |
| A8 | Scaffold exe | configure+build+ctest pass |
| A9 | Debug | session starts, stops at entry, args/env applied (check via a program printing them) |
| A10 | `:checkhealth core.levix` | every tool listed with version or install hint |

**Scale (soft budgets, calibrate on your machine and write real numbers in the ledger):**

| Check | Budget |
|---|---|
| Target discovery on `synthetic_large(500)` across 50 directories, nested 8 deep | under 500 ms |
| Max event-loop stall during build, analysis, and test runs (heartbeat timer at 20 ms) | under 100 ms |
| `compile_commands.json` with 20k entries: size heuristic decision | under 200 ms |
| Quickfix with 5000 items | no freeze, truncation message shown |

---

## 9. Prompt templates

**Session prompt (paste at the start of each phase)**

```
You are implementing PHASE <N> of docs/CPP_OVERKILL_SPEC.md in the LeVIX Neovim config (branch feat/cpp-overkill).
1. Read sections 1 (rules), 3 (facts), 4 (architecture) and ONLY Phase <N> of section 6.
2. Read docs/CPP_OVERKILL_PROGRESS.md to see what is already done.
3. First reply with a plan: list tasks, files you will create/modify, tests you will write, and any fact from section 3 you will re-verify. Do not write code yet.
After I approve: work task by task: failing test first, implement, passing test, update the ledger, commit.
Stop and ask if a gate fails twice, if you need a new plugin, or if a rule would be broken.
At the end give: per task commit hash, fail-before and pass-after output, the gate command results, and a list of anything UNVERIFIED.
```

**Resume prompt**

```
Resume PHASE <N>. Read docs/CPP_OVERKILL_PROGRESS.md and `git log --oneline -15`. Run the phase tests, tell me which tasks are done and which remain, then continue with the next task following the same rules.
```

**Stuck prompt**

```
You failed the same gate twice. Stop coding. Write in the ledger: the exact command, the full relevant output (max 40 lines), what you tried, and your two best hypotheses. Then propose the smallest experiment that would separate the hypotheses. Do not change code until I answer.
```

**Review prompt (use in a separate session, plan mode)**

```
Review the diff of PHASE <N> (`git diff <phase-start>..HEAD`) against the rules in section 1 and the Phase <N> spec. List violations by severity: (1) behavior change when profile is off, (2) blocking calls or shell strings, (3) missing tests or tests that cannot fail, (4) style. Quote file:line. Do not edit files.
```

---

## 10. Appendices

### A. Verification one-liners (for R2)

```bash
nvim --headless -u NONE -c 'lua print(type(vim.secure), type(vim.system), type(vim.lsp.buf.typehierarchy))' -c q
clangd --help | grep -E 'background-index-priority|pch-storage|malloc-trim|header-insertion|completion-style'
cmake --help-variable CMAKE_LINKER_TYPE | head -3
ctest --help | grep -E 'show-only|test-dir|repeat'
gdb --version | head -1
head -1 build/.ninja_log
```

### B. Sanitizer compatibility

| Combination | Allowed |
|---|---|
| ASan + UBSan | yes |
| ASan + LSan | yes (LSan is on by default on Linux with ASan) |
| TSan + ASan | no |
| TSan + UBSan | yes |
| MSan + anything else | no (clang only, needs instrumented libc++) |

### C. Typical environment for runs

```
ASAN_OPTIONS=detect_leaks=1:abort_on_error=0:strict_string_checks=1
UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=0
TSAN_OPTIONS=second_deadlock_stack=1
```

Values come from `.levix/cpp.json` `sanitizers.<kind>.options` when present.

### D. Risk register

| Risk | Mitigation |
|---|---|
| Agent invents Neovim APIs or plugin names | R2 verification one-liners, R9 plugin approval |
| Agent rewrites `build.lua` (large, fragile) | R6, new modules only, run the original 53 tests every phase |
| Profile slows normal startup | P1 test and A2 budget |
| Malicious project files | R16, `vim.secure.read`, no shell strings |
| Mason installs not finished when features need them | P5 adapter on demand, doctor shows what is missing |
| Tests pass vacuously | R7 fail-first evidence, skip accounting fixed in P0 |
| Context loss between sessions | R14 ledger, resume prompt |
| Tool version differences (gcc/clang/cmake/gdb) | P2 registry, feature detection, graceful degradation |

### E. Definition of done for the whole profile

* All phases P0 to P12 merged, ledger complete, no UNVERIFIED items left without a note.
* Section 8 matrix green, with measured scale numbers recorded.
* `docs/cpp-overkill.md` lets a new user go from zero to debugging, testing, and sanitizing a project without reading source code.
