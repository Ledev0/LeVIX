-- C++ Overkill tool registry and async version probe.
--
-- Single source of truth for "which external tool do I need, how do I detect it,
-- what does it unlock, and how is it installed". Executable checks and version
-- commands live here only; other modules ask this module for results.
--
-- Runtime code never blocks: probes use vim.system asynchronously and cache per
-- session. Tests may use vim.wait (R4 exception).

local M = {}

-- ── registry ──────────────────────────────────────────────────────────────

local DEFAULT_PATTERN = "(%d+%.%d+%.%d+)"

local function def(id, bins, opts)
	opts = opts or {}
	return {
		id = id,
		label = opts.label or id,
		bins = bins,
		version_args = opts.version_args or { "--version" },
		version_pattern = opts.version_pattern or DEFAULT_PATTERN,
		min = opts.min,
		missing_level = opts.missing_level or "info",
		enables = opts.enables or {},
		install = opts.install or {},
		resolve = opts.resolve,
	}
end

local function codelldb_path()
	local ok, registry = pcall(require, "mason-registry")
	if not ok then
		return nil
	end
	local ok_pkg, pkg = pcall(registry.get_package, "codelldb")
	if not ok_pkg or not pkg:is_installed() then
		return nil
	end
	local bin = pkg:get_install_path() .. "/extension/adapter/codelldb"
	return vim.fn.executable(bin) == 1 and bin or nil
end

M.definitions = {
	def("gcc", { "gcc" }, {
		missing_level = "warn",
		enables = { "C and C++ compilation" },
		install = {
			apt = "sudo apt install build-essential",
			dnf = "sudo dnf install gcc",
			pacman = "sudo pacman -S gcc",
			brew = "brew install gcc",
		},
	}),
	def("g++", { "g++" }, {
		missing_level = "warn",
		enables = { "C++ compilation" },
		install = {
			apt = "sudo apt install build-essential",
			dnf = "sudo dnf install gcc-c++",
			pacman = "sudo pacman -S gcc",
			brew = "brew install gcc",
		},
	}),
	def("clang", { "clang" }, {
		enables = { "C/C++ compilation with clang" },
		install = { apt = "sudo apt install clang", dnf = "sudo dnf install clang", pacman = "sudo pacman -S clang", brew = "brew install llvm" },
	}),
	def("clang++", { "clang++" }, {
		enables = { "C++ compilation with clang++" },
		install = { apt = "sudo apt install clang", dnf = "sudo dnf install clang", pacman = "sudo pacman -S clang", brew = "brew install llvm" },
	}),
	def("cmake", { "cmake" }, {
		min = "3.21",
		missing_level = "warn",
		enables = { "CMake configure and build", "CMakePresets support (3.21+)" },
		install = { apt = "sudo apt install cmake", dnf = "sudo dnf install cmake", pacman = "sudo pacman -S cmake", brew = "brew install cmake" },
	}),
	def("ninja", { "ninja" }, {
		enables = { "fast CMake generator" },
		install = { apt = "sudo apt install ninja-build", dnf = "sudo dnf install ninja-build", pacman = "sudo pacman -S ninja", brew = "brew install ninja" },
	}),
	def("make", { "make" }, {
		enables = { "Makefile builds and generated Makefiles" },
		install = { apt = "sudo apt install build-essential", dnf = "sudo dnf install make", pacman = "sudo pacman -S make", brew = "brew install make" },
	}),
	def("ccache", { "ccache" }, {
		enables = { "compiler cache for fast rebuilds" },
		install = { apt = "sudo apt install ccache", dnf = "sudo dnf install ccache", pacman = "sudo pacman -S ccache", brew = "brew install ccache" },
		version_pattern = "ccache version (%d+%.%d+%.?%d*)",
	}),
	def("sccache", { "sccache" }, {
		enables = { "shared compiler cache" },
		install = { apt = "cargo install sccache", dnf = "cargo install sccache", pacman = "cargo install sccache", brew = "brew install sccache" },
	}),
	def("mold", { "mold" }, {
		enables = { "fast linking" },
		install = { apt = "sudo apt install mold", dnf = "sudo dnf install mold", pacman = "sudo pacman -S mold", brew = "brew install mold" },
	}),
	def("lld", { "ld.lld", "lld" }, {
		enables = { "fast LLVM linking" },
		install = { apt = "sudo apt install lld", dnf = "sudo dnf install lld", pacman = "sudo pacman -S lld", brew = "brew install llvm" },
	}),
	def("clangd", { "clangd" }, {
		missing_level = "warn",
		enables = { "LSP: completion, diagnostics, navigation" },
		install = { apt = "sudo apt install clangd", dnf = "sudo dnf install clang-tools-extra", pacman = "sudo pacman -S clang", brew = "brew install llvm" },
		version_pattern = "clangd version (%d+%.%d+%.%d+)",
	}),
	def("clang-tidy", { "clang-tidy" }, {
		enables = { "project-wide static analysis" },
		install = { apt = "sudo apt install clang-tidy", dnf = "sudo dnf install clang-tools-extra", pacman = "sudo pacman -S clang", brew = "brew install llvm" },
	}),
	def("clang-format", { "clang-format" }, {
		enables = { "formatting through conform.nvim" },
		install = { apt = "sudo apt install clang-format", dnf = "sudo dnf install clang-tools-extra", pacman = "sudo pacman -S clang", brew = "brew install clang-format" },
	}),
	def("cppcheck", { "cppcheck" }, {
		enables = { "alternative static analysis" },
		install = { apt = "sudo apt install cppcheck", dnf = "sudo dnf install cppcheck", pacman = "sudo pacman -S cppcheck", brew = "brew install cppcheck" },
	}),
	def("include-what-you-use", { "include-what-you-use", "iwyu" }, {
		enables = { "include cleanup" },
		install = { apt = "sudo apt install iwyu", dnf = "sudo dnf install include-what-you-use", pacman = "sudo pacman -S include-what-you-use", brew = "brew install include-what-you-use" },
		version_pattern = "include%-what%-you%-use (%d+%.%d+%.?%d*)",
	}),
	def("valgrind", { "valgrind" }, {
		enables = { "memcheck runs" },
		install = { apt = "sudo apt install valgrind", dnf = "sudo dnf install valgrind", pacman = "sudo pacman -S valgrind", brew = "brew install valgrind" },
	}),
	def("gdb", { "gdb" }, {
		min = "14",
		enables = { "gdb debugging", "native DAP (gdb >= 14)" },
		install = { apt = "sudo apt install gdb", dnf = "sudo dnf install gdb", pacman = "sudo pacman -S gdb", brew = "brew install gdb" },
		version_pattern = "(%d+%.%d+%.%d+%.?%d*)",
	}),
	def("lldb", { "lldb" }, {
		enables = { "lldb debugging" },
		install = { apt = "sudo apt install lldb", dnf = "sudo dnf install lldb", pacman = "sudo pacman -S lldb", brew = "brew install llvm" },
	}),
	def("codelldb", { "codelldb" }, {
		enables = { "debugging through codelldb" },
		install = { hint = ":MasonInstall codelldb" },
		resolve = codelldb_path,
	}),
	def("rr", { "rr" }, {
		enables = { "record/replay debugging" },
		install = { apt = "sudo apt install rr", dnf = "sudo dnf install rr", pacman = "sudo pacman -S rr", brew = "brew install rr" },
	}),
	def("perf", { "perf" }, {
		enables = { "profiling and flamegraphs" },
		install = { apt = "sudo apt install linux-tools-common", dnf = "sudo dnf install perf", pacman = "sudo pacman -S perf", brew = "brew install perf" },
	}),
	def("llvm-cov", { "llvm-cov" }, {
		enables = { "coverage reports (clang)" },
		install = { apt = "sudo apt install llvm", dnf = "sudo dnf install llvm", pacman = "sudo pacman -S llvm", brew = "brew install llvm" },
		version_pattern = "LLVM version (%d+%.%d+%.%d+)",
	}),
	def("llvm-profdata", { "llvm-profdata" }, {
		enables = { "coverage merging (clang)" },
		install = { apt = "sudo apt install llvm", dnf = "sudo dnf install llvm", pacman = "sudo pacman -S llvm", brew = "brew install llvm" },
		version_pattern = "LLVM version (%d+%.%d+%.%d+)",
	}),
	def("gcov", { "gcov" }, {
		enables = { "coverage data (gcc)" },
		install = { apt = "sudo apt install build-essential", dnf = "sudo dnf install gcc", pacman = "sudo pacman -S gcc", brew = "brew install gcc" },
	}),
	def("gcovr", { "gcovr" }, {
		enables = { "coverage reports" },
		install = { apt = "pip install gcovr", dnf = "pip install gcovr", pacman = "pip install gcovr", brew = "brew install gcovr" },
		version_pattern = "gcovr (%d+%.%d+%.?%d*)",
	}),
	def("lcov", { "lcov" }, {
		enables = { "coverage reports" },
		install = { apt = "sudo apt install lcov", dnf = "sudo dnf install lcov", pacman = "sudo pacman -S lcov", brew = "brew install lcov" },
		version_pattern = "LCOV version (%d+%.%d+%.?%d*)",
	}),
	def("vcpkg", { "vcpkg" }, {
		enables = { "dependency management with vcpkg" },
		install = { hint = "git clone https://github.com/microsoft/vcpkg && ./vcpkg/bootstrap-vcpkg.sh" },
		version_pattern = "(%d%d%d%d%-%d%d%-%d%d)",
	}),
	def("conan", { "conan" }, {
		enables = { "dependency management with Conan" },
		install = { apt = "pip install conan", dnf = "pip install conan", pacman = "pip install conan", brew = "brew install conan" },
	}),
	def("doxygen", { "doxygen" }, {
		enables = { "documentation generation" },
		install = { apt = "sudo apt install doxygen", dnf = "sudo dnf install doxygen", pacman = "sudo pacman -S doxygen", brew = "brew install doxygen" },
	}),
	def("cmake-format", { "cmake-format", "gersemi" }, {
		enables = { "CMake formatting" },
		install = { apt = "pip install cmakelang", dnf = "pip install cmakelang", pacman = "pip install cmakelang", brew = "brew install cmake-format" },
	}),
	def("bear", { "bear" }, {
		enables = { "compile_commands.json generation" },
		install = { apt = "sudo apt install bear", dnf = "sudo dnf install bear", pacman = "sudo pacman -S bear", brew = "brew install bear" },
	}),
	def("rg", { "rg" }, {
		enables = { "fast text search (Telescope)" },
		install = { apt = "sudo apt install ripgrep", dnf = "sudo dnf install ripgrep", pacman = "sudo pacman -S ripgrep", brew = "brew install ripgrep" },
	}),
	def("fd", { "fd", "fdfind" }, {
		enables = { "fast file finding (Telescope)" },
		install = { apt = "sudo apt install fd-find", dnf = "sudo dnf install fd-find", pacman = "sudo pacman -S fd", brew = "brew install fd" },
	}),
	def("tree-sitter", { "tree-sitter" }, {
		missing_level = "error",
		enables = { "Treesitter parser builds" },
		install = { hint = "npm install -g tree-sitter-cli" },
	}),
}

-- ── pure helpers ──────────────────────────────────────────────────────────

--- Extract a version from command output with a Lua pattern capture.
---@param output string|nil
---@param pattern string pattern with exactly one capture
---@return string|nil
function M.parse_version(output, pattern)
	if type(output) ~= "string" or output == "" then
		return nil
	end
	local version = output:match(pattern)
	if not version then
		return nil
	end
	version = vim.trim(version)
	return version ~= "" and version or nil
end

local function version_parts(version)
	local parts = {}
	for piece in tostring(version):gmatch("[^.]+") do
		parts[#parts + 1] = tonumber(piece:match("^%d+")) or 0
	end
	return parts
end

--- Compare dotted numeric versions. Returns -1, 0 or 1.
---@param a string
---@param b string
---@return integer
function M.compare(a, b)
	local pa, pb = version_parts(a), version_parts(b)
	for index = 1, math.max(#pa, #pb) do
		local left, right = pa[index] or 0, pb[index] or 0
		if left ~= right then
			return left < right and -1 or 1
		end
	end
	return 0
end

--- Preferred install command for this host.
---@param definition table
---@return string
function M.install_hint(definition)
	local install = definition.install or {}
	if install.hint then
		return install.hint
	end
	if vim.fn.has("mac") == 1 then
		return install.brew or install.apt or "see the tool's documentation"
	end
	return install.apt or install.dnf or install.pacman or install.brew or "see the tool's documentation"
end

--- Human-readable line for a report row.
---@param row table
---@return string
function M.describe(row)
	if not row.available then
		local disabled = #row.enables > 0 and table.concat(row.enables, ", ") or "nothing"
		return string.format("%s not found (disables: %s)", row.label, disabled)
	end
	if row.spawn_failed or row.probe_failed then
		local detail = row.error and (": " .. tostring(row.error)) or ""
		return string.format("%s found but version probe failed%s", row.label, detail)
	end
	if row.too_old then
		return string.format("%s %s is older than %s", row.label, row.version or "?", row.min)
	end
	if not row.version then
		return string.format("%s found (version unknown)", row.label)
	end
	return string.format("%s %s", row.label, row.version)
end

-- ── probing ───────────────────────────────────────────────────────────────

local function first_executable(definition)
	if definition.resolve then
		local resolved = definition.resolve()
		if resolved then
			return resolved
		end
	end
	for _, bin in ipairs(definition.bins) do
		if vim.fn.executable(bin) == 1 then
			return bin
		end
	end
	return nil
end

--- Availability without spawning processes (cheap; safe for health checks).
---@return table<string, table>
function M.availability()
	local available = {}
	for _, definition in ipairs(M.definitions) do
		local path = first_executable(definition)
		available[definition.id] = { available = path ~= nil, path = path }
	end
	return available
end

--- Coerce a user-supplied timeout to a value vim.system accepts. Invalid
--- values must be rejected before spawning: vim.system registers its process
--- callback before it validates the timeout, so a late throw can leave both a
--- live callback and a failed pcall behind.
---@param value any
---@return integer
local function normalize_timeout(value)
	if type(value) == "number" and value == value and value >= 0 and value < math.huge then
		return math.min(math.floor(value), 2147483647)
	end
	return 2000
end

--- Probe arbitrary definitions asynchronously. `cb(results)` runs once all
--- probes finished; results are keyed by id.
---@param definitions table[]
---@param cb fun(results: table<string, table>)
---@param opts? { timeout?: integer }
function M.probe(definitions, cb, opts)
	if type(opts) ~= "table" then
		opts = {}
	end
	local timeout = normalize_timeout(opts.timeout)
	local results = {}
	local entries = {}
	local pending = 0
	local finished = false

	local function finish()
		if pending == 0 and not finished then
			finished = true
			cb(results)
		end
	end

	-- Phase 1: resolve every executable and count the spawns before starting
	-- any of them. A synchronous spawn failure in phase 2 can then never
	-- complete the batch while later definitions are still unregistered.
	for _, definition in ipairs(definitions) do
		local path = first_executable(definition)
		if path then
			local argv = { path }
			vim.list_extend(argv, definition.version_args)
			pending = pending + 1
			entries[#entries + 1] = { definition = definition, path = path, argv = argv, settled = false }
		else
			results[definition.id] = { available = false }
		end
	end

	if pending == 0 then
		finish()
		return
	end

	local function settle(entry, result)
		if entry.settled then
			return
		end
		entry.settled = true
		results[entry.definition.id] = result
		pending = pending - 1
		finish()
	end

	-- Phase 2: start every spawn. Each entry settles exactly once, whether it
	-- completes through the process callback, a synchronous spawn error, or a
	-- post-spawn error whose callback still arrives later.
	for _, entry in ipairs(entries) do
		local definition, path, argv = entry.definition, entry.path, entry.argv
		local ok_spawn, spawn_err = pcall(vim.system, argv, { text = true, timeout = timeout }, function(out)
			vim.schedule(function()
				if entry.settled then
					return
				end
				local ok_process, processed = pcall(function()
					local output = (out.stdout or "") .. (out.stderr or "")
					local version = M.parse_version(output, definition.version_pattern)
					return {
						available = true,
						path = path,
						version = version,
						too_old = (version ~= nil and definition.min ~= nil and M.compare(version, definition.min) < 0) or false,
						exit_code = out.code,
					}
				end)
				if ok_process then
					settle(entry, processed)
				else
					settle(entry, {
						available = true,
						path = path,
						version = nil,
						probe_failed = true,
						error = tostring(processed),
					})
				end
			end)
		end)
		if not ok_spawn then
			settle(entry, {
				available = true,
				path = path,
				version = nil,
				spawn_failed = true,
				error = tostring(spawn_err),
			})
		end
	end
end

-- Session cache and in-flight coordination.
M.results = nil
M.probing = false
local waiters = {}

local function dispatch(cb, results, errors)
	local ok, err = pcall(cb, results)
	if not ok then
		errors[#errors + 1] = err
	end
end

--- Probe the whole registry once per session; repeat calls reuse the cache.
---@param cb fun(results: table<string, table>)
function M.probe_all(cb)
	if M.results then
		cb(M.results)
		return
	end
	if M.probing then
		waiters[#waiters + 1] = cb
		return
	end

	M.probing = true
	local done = false
	local function complete(results)
		if done then
			return
		end
		done = true
		M.results = results
		M.probing = false
		local queued = waiters
		waiters = {}
		local errors = {}
		dispatch(cb, results, errors)
		for _, waiter in ipairs(queued) do
			dispatch(waiter, results, errors)
		end
		if #errors > 0 then
			error(errors[1], 0)
		end
	end

	local ok, err = pcall(M.probe, M.definitions, complete)
	if ok then
		return
	end
	if done then
		-- The probe completed and one of its callbacks threw. State is already
		-- consistent; surface the original error without rerunning anything.
		error(err, 0)
	end

	-- The probe itself threw before completion. Never cache a partial result:
	-- report a probe failure for every definition and release all waiters. Mark
	-- the run done so any process callback that still lands cannot repopulate
	-- the cache or dispatch the callbacks a second time.
	done = true
	M.probing = false
	local ok_availability, failed = pcall(M.availability)
	if not ok_availability then
		failed = {}
	end
	for _, definition in ipairs(M.definitions) do
		failed[definition.id] = failed[definition.id] or { available = false }
		failed[definition.id].probe_failed = true
		failed[definition.id].error = tostring(err)
	end
	local queued = waiters
	waiters = {}
	local errors = {}
	dispatch(cb, failed, errors)
	for _, waiter in ipairs(queued) do
		dispatch(waiter, failed, errors)
	end
	error(err, 0)
end

--- Build report rows. Missing definitions default to "not available".
---@param results table<string, table>|nil
---@param definitions? table[]
---@return table[]
function M.rows(results, definitions)
	results = results or {}
	definitions = definitions or M.definitions
	local rows = {}
	for _, definition in ipairs(definitions) do
		local result = results[definition.id] or { available = false }
		local status
		if not result.available then
			status = definition.missing_level or "info"
		elseif result.too_old or result.spawn_failed or result.probe_failed then
			status = "warn"
		else
			status = "ok"
		end
		rows[#rows + 1] = {
			id = definition.id,
			label = definition.label or definition.id,
			status = status,
			available = result.available == true,
			version = result.version,
			path = result.path,
			min = definition.min,
			too_old = result.too_old == true,
			spawn_failed = result.spawn_failed == true,
			probe_failed = result.probe_failed == true,
			error = result.error,
			enables = definition.enables or {},
			install = definition.install or {},
		}
	end
	return rows
end

--- Report rows plus whether a background probe was started.
---@return table[] rows
---@return boolean probing
function M.health_rows()
	if M.results then
		return M.rows(M.results), false
	end
	local probing = true
	if not M.probing then
		local ok = pcall(M.probe_all, function() end)
		if M.results then
			return M.rows(M.results), false
		end
		probing = ok
	end
	return M.rows(M.availability()), probing
end

--- Health-check section body. Never blocks: versions appear once probed.
function M.health()
	local rows, probing = M.health_rows()
	for _, row in ipairs(rows) do
		local text = M.describe(row)
		local advice = nil
		if not row.available or row.too_old then
			advice = { M.install_hint(row) }
		end
		if row.status == "ok" then
			vim.health.ok(text)
		elseif row.status == "error" then
			vim.health.error(text, advice)
		elseif row.status == "warn" then
			vim.health.warn(text, advice)
		else
			vim.health.info(text)
		end
	end
	if probing and not M.results then
		vim.health.info("tool versions are being probed in the background — reopen :checkhealth in a moment for versions")
	end
end

return M
