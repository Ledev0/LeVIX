-- P2 test: tool registry, version parsing, async probing and report rows.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p2_tools.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local tools = require("core.levix.profiles.cpp_overkill.tools")

local temp_dirs = {}
local function tmpdir(name)
	local dir = vim.fs.normalize(vim.fn.tempname() .. "-" .. name)
	vim.fn.mkdir(dir, "p")
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

-- Executable fixture scripts: absolute path in `bins`, so PATH is untouched.
local function fake_tool(name, body)
	local dir = tmpdir("bin-" .. name)
	local path = dir .. "/" .. name
	vim.fn.writefile(vim.list_extend({ "#!/bin/sh" }, body), path)
	vim.fn.setfperm(path, "rwxr-xr-x")
	return path
end

local function find_def(id)
	for _, def in ipairs(tools.definitions) do
		if def.id == id then
			return def
		end
	end
	return nil
end

local function run_probe(defs, opts)
	local done, result = false, nil
	tools.probe(defs, function(results)
		done = true
		result = results
	end, opts)
	vim.wait(10000, function()
		return done
	end, 10)
	return done, result
end

local function run_probe_counted(defs, opts)
	local calls, result = 0, nil
	tools.probe(defs, function(results)
		calls = calls + 1
		result = results
	end, opts)
	vim.wait(10000, function()
		return calls > 0
	end, 10)
	return calls, result
end

local function with_vim_system(stub, fn)
	local real = vim.system
	vim.system = function(argv, opts, on_exit)
		return stub(real, argv, opts, on_exit)
	end
	local ok, err = pcall(fn)
	vim.system = real
	if not ok then
		error(err, 0)
	end
end

local function with_probe_all_stub(stub, fn)
	local real_probe = tools.probe
	local real_results = tools.results
	local real_probing = tools.probing
	tools.probe = stub
	tools.results = nil
	tools.probing = false
	local ok, err = pcall(fn)
	tools.probe = real_probe
	tools.results = real_results
	tools.probing = real_probing
	if not ok then
		error(err, 0)
	end
end

local REQUIRED_IDS = {
	"gcc",
	"g++",
	"clang",
	"clang++",
	"cmake",
	"ninja",
	"make",
	"ccache",
	"sccache",
	"mold",
	"lld",
	"clangd",
	"clang-tidy",
	"clang-format",
	"cppcheck",
	"include-what-you-use",
	"valgrind",
	"gdb",
	"lldb",
	"codelldb",
	"rr",
	"perf",
	"llvm-cov",
	"llvm-profdata",
	"gcov",
	"gcovr",
	"lcov",
	"vcpkg",
	"conan",
	"doxygen",
	"cmake-format",
	"bear",
	"rg",
	"fd",
	"tree-sitter",
}

-- ── registry ──────────────────────────────────────────────────────────────

harness.test("registry contains every spec tool exactly once", function()
	local seen = {}
	for _, def in ipairs(tools.definitions) do
		harness.eq(seen[def.id], nil, "duplicate tool id: " .. def.id)
		seen[def.id] = true
	end
	for _, id in ipairs(REQUIRED_IDS) do
		harness.truthy(seen[id], "missing tool in registry: " .. id)
	end
end)

harness.test("every definition is complete and self-describing", function()
	for _, def in ipairs(tools.definitions) do
		harness.truthy(type(def.bins) == "table" and #def.bins > 0, def.id .. ": bins")
		harness.truthy(type(def.version_args) == "table" and #def.version_args > 0, def.id .. ": version_args")
		harness.truthy(def.version_pattern:find("%(") ~= nil, def.id .. ": pattern needs a capture")
		harness.truthy(type(def.enables) == "table" and #def.enables > 0, def.id .. ": enables")
		harness.truthy(
			def.install.apt ~= nil or def.install.brew ~= nil or def.install.hint ~= nil,
			def.id .. ": install hint"
		)
		harness.truthy(
			def.missing_level == "info" or def.missing_level == "warn" or def.missing_level == "error",
			def.id .. ": missing_level"
		)
	end
end)

-- ── pure version parsing ──────────────────────────────────────────────────

harness.test("parse_version reads captured real tool output", function()
	local samples = {
		{ "gcc", "gcc (Ubuntu 13.2.0-23ubuntu4) 13.2.0\nCopyright (C) 2023 Free Software Foundation", "13.2.0" },
		{ "clang", "Ubuntu clang version 18.1.3 (1ubuntu1)\nTarget: x86_64-pc-linux-gnu", "18.1.3" },
		{ "cmake", "cmake version 3.28.3\n\nCMake suite maintained by Kitware", "3.28.3" },
		{ "ninja", "1.11.1\n", "1.11.1" },
		{ "gdb", "GNU gdb (Ubuntu 15.0.50.20240403-0ubuntu1) 15.0.50\nCopyright (C) 2024", "15.0.50.20240403" },
		{ "valgrind", "valgrind-3.22.0\nCopyright (C) 2000-2023", "3.22.0" },
		{ "cppcheck", "Cppcheck 2.13.0\n", "2.13.0" },
		{ "clang-tidy", "Ubuntu clang-tidy version 18.1.3\n", "18.1.3" },
		{ "ccache", "ccache version 4.9\nFeatures: file-storage", "4.9" },
		{ "mold", "mold 2.4.1\ncompatible with GNU ld", "2.4.1" },
	}
	for _, sample in ipairs(samples) do
		local def = find_def(sample[1])
		harness.truthy(def ~= nil, "no definition for " .. sample[1])
		harness.eq(tools.parse_version(sample[2], def.version_pattern), sample[3], sample[1])
	end
end)

harness.test("parse_version returns nil for garbage instead of raising", function()
	harness.eq(tools.parse_version("", "(%d+%.%d+)"), nil, "empty")
	harness.eq(tools.parse_version("no digits here", "(%d+%.%d+)"), nil, "no match")
	harness.eq(tools.parse_version(nil, "(%d+%.%d+)"), nil, "nil input")
end)

harness.test("compare orders dotted versions, treating missing parts as zero", function()
	harness.eq(tools.compare("1.2.3", "1.2.3"), 0, "equal")
	harness.eq(tools.compare("1.2.4", "1.2.3"), 1, "patch newer")
	harness.eq(tools.compare("1.3", "1.2.9"), 1, "minor newer")
	harness.eq(tools.compare("2.0.0", "10.0.0"), -1, "numeric, not lexical")
	harness.eq(tools.compare("3.21", "3.21.0"), 0, "missing component is zero")
	harness.eq(tools.compare("1.0.0-rc1", "1.0.0"), 0, "suffix ignored")
	harness.eq(tools.compare("0.21", "0.9"), 1, "decimal components")
end)

-- ── probing ───────────────────────────────────────────────────────────────

harness.test("probe reports the version printed by a real binary", function()
	local bin = fake_tool("levix-fake-ok", { 'echo "levix-fake 9.9.9"' })
	local done, results = run_probe({
		{
			id = "fake-ok",
			bins = { bin },
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
	})
	harness.truthy(done, "probe callback must run")
	harness.eq(results["fake-ok"].available, true, "available")
	harness.eq(results["fake-ok"].version, "9.9.9", "version")
	harness.eq(results["fake-ok"].path, bin, "path")
end)

harness.test("probe completes an empty definition list synchronously", function()
	local calls, results = 0, nil
	tools.probe({}, function(value)
		calls = calls + 1
		results = value
	end)
	harness.eq(calls, 1, "empty probe must complete exactly once")
	harness.truthy(type(results) == "table" and next(results) == nil, "empty result table")
end)

harness.test("probe marks a missing binary without spawning anything", function()
	local done, results = run_probe({
		{
			id = "fake-missing",
			bins = { "levix-definitely-not-installed-xyz" },
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+)",
		},
	})
	harness.truthy(done, "probe callback must run for missing tools")
	harness.eq(results["fake-missing"].available, false, "missing")
	harness.eq(results["fake-missing"].path, nil, "no path")
end)

harness.test("probe times out on a hanging tool without blocking the loop", function()
	local bin = fake_tool("levix-fake-slow", { "sleep 5", 'echo "slow 1.0.0"' })
	local started = vim.uv.hrtime()
	local done, results = run_probe({
		{
			id = "fake-slow",
			bins = { bin },
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
	}, { timeout = 300 })
	local elapsed_ms = (vim.uv.hrtime() - started) / 1e6

	harness.truthy(done, "timeout must still complete the probe")
	harness.eq(results["fake-slow"].available, true, "binary exists")
	harness.eq(results["fake-slow"].version, nil, "killed process yields no version")
	harness.truthy(elapsed_ms < 4000, string.format("probe took %.0f ms; timeout did not apply", elapsed_ms))
end)

harness.test("probe tolerates a tool that exits nonzero with garbage output", function()
	local bin = fake_tool("levix-fake-crash", { 'echo "fatal: no version here"', "exit 3" })
	local done, results = run_probe({
		{
			id = "fake-crash",
			bins = { bin },
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
	})
	harness.truthy(done, "crash must not hang the probe")
	harness.eq(results["fake-crash"].available, true, "binary exists")
	harness.eq(results["fake-crash"].version, nil, "unparseable output yields no version")
end)

harness.test("probe settles a spawn failure once and keeps the error", function()
	local defs = {
		{
			id = "fake-spawn-fail",
			bins = { "levix-unused-spawn-fail" },
			resolve = function()
				return "/levix/definitely-not-a-real-tool"
			end,
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
	}
	local calls, results = run_probe_counted(defs)
	harness.eq(calls, 1, "spawn failure must complete exactly once")
	local result = results["fake-spawn-fail"]
	harness.eq(result.available, true, "the executable path was found")
	harness.eq(result.spawn_failed, true, "spawn failure marker")
	harness.truthy(type(result.error) == "string" and result.error:match("ENOENT") ~= nil, "spawn error detail")
end)

harness.test("probe validates an invalid timeout before spawning", function()
	local bin = fake_tool("levix-fake-timeout-option", { 'echo "valid 9.9.9"' })
	local calls, results = run_probe_counted({
		{
			id = "fake-timeout-option",
			bins = { bin },
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
	}, { timeout = "not-a-number" })
	harness.eq(calls, 1, "probe must still complete once")
	harness.eq(results["fake-timeout-option"].version, "9.9.9", "invalid timeout must not reach vim.system")
	harness.eq(results["fake-timeout-option"].spawn_failed, nil, "no post-spawn failure")
end)

harness.test("probe settles a mixed batch exactly once", function()
	local bin = fake_tool("levix-fake-mixed", { 'echo "mixed 4.5.6"' })
	local defs = {
		{
			id = "fake-missing-mixed",
			bins = { "levix-definitely-not-installed-mixed" },
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
		{
			id = "fake-success-mixed",
			bins = { bin },
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
		{
			id = "fake-spawn-mixed",
			bins = { "levix-unused-mixed" },
			resolve = function()
				return "/levix/not-a-real-mixed-tool"
			end,
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
	}
	local calls, results = run_probe_counted(defs)
	harness.eq(calls, 1, "one callback for the whole batch")
	harness.eq(results["fake-missing-mixed"].available, false, "missing tool")
	harness.eq(results["fake-success-mixed"].version, "4.5.6", "successful tool")
	harness.eq(results["fake-spawn-mixed"].spawn_failed, true, "spawn failure")
	harness.truthy(type(results["fake-spawn-mixed"].error) == "string", "spawn failure detail")
end)

harness.test("probe ignores a late callback after a post-spawn exception", function()
	local fast_path = "/levix/fake-post-spawn"
	local defs = {
		{
			id = "fake-post-spawn",
			bins = { "levix-unused-post-spawn" },
			resolve = function()
				return fast_path
			end,
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
		{
			id = "fake-slow-post-spawn",
			bins = { "levix-unused-slow-post-spawn" },
			resolve = function()
				return "/bin/sleep"
			end,
			version_args = { "0.3" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
	}

	with_vim_system(function(real, argv, opts, on_exit)
		if argv[1] == fast_path then
			vim.schedule(function()
				on_exit({ code = 0, signal = 0, stdout = "fast 1.2.3\n", stderr = "" })
			end)
			error("simulated post-spawn failure")
		end
		return real(argv, opts, on_exit)
	end, function()
		local calls, at_callback, final = 0, nil, nil
		tools.probe(defs, function(results)
			calls = calls + 1
			at_callback = vim.deepcopy(results)
			final = results
		end, { timeout = 2000 })

		harness.truthy(
			vim.wait(5000, function()
				return calls > 0 and final ~= nil and final["fake-slow-post-spawn"] ~= nil
			end, 20),
			"probe never completed"
		)
		vim.wait(300, function()
			return false
		end, 20)

		harness.eq(calls, 1, "late callback must not invoke the user callback again")
		harness.truthy(at_callback["fake-slow-post-spawn"] ~= nil, "callback must wait for the slow probe")
		harness.eq(at_callback["fake-post-spawn"].spawn_failed, true, "post-spawn exception is recorded")
		harness.eq(final["fake-post-spawn"].spawn_failed, true, "late callback must not overwrite the failure")
	end)
end)

harness.test("probe ignores duplicate completion callbacks", function()
	local duplicate_path = "/levix/fake-duplicate"
	local defs = {
		{
			id = "fake-duplicate",
			bins = { "levix-unused-duplicate" },
			resolve = function()
				return duplicate_path
			end,
			version_args = { "--version" },
			version_pattern = "(%d+%.%d+%.%d+)",
		},
	}

	with_vim_system(function(real, argv, opts, on_exit)
		if argv[1] == duplicate_path then
			vim.schedule(function()
				on_exit({ code = 0, signal = 0, stdout = "duplicate 1.1.1\n", stderr = "" })
			end)
			vim.schedule(function()
				on_exit({ code = 0, signal = 0, stdout = "duplicate 2.2.2\n", stderr = "" })
			end)
			return {}
		end
		return real(argv, opts, on_exit)
	end, function()
		local calls, results = 0, nil
		tools.probe(defs, function(value)
			calls = calls + 1
			results = value
		end, { timeout = 1000 })
		harness.truthy(vim.wait(2000, function()
			return calls > 0
		end, 20), "duplicate probe never completed")
		vim.wait(100, function()
			return false
		end, 20)

		harness.eq(calls, 1, "duplicate callback must not invoke the user callback again")
		harness.eq(results["fake-duplicate"].version, "1.1.1", "first completion wins")
		harness.eq(results["fake-duplicate"].spawn_failed, nil, "first completion remains healthy")
	end)
end)

harness.test("probe contains completion processing errors", function()
	local bin = fake_tool("levix-fake-bad-pattern", { 'echo "bad 1.2.3"' })
	local calls, results = 0, nil
	tools.probe({
		{
			id = "fake-bad-pattern",
			bins = { bin },
			version_args = { "--version" },
			version_pattern = "(",
		},
	}, function(value)
		calls = calls + 1
		results = value
	end, { timeout = 1000 })
	harness.truthy(vim.wait(2000, function()
		return calls > 0
	end, 20), "completion error must still settle")

	harness.eq(calls, 1, "completion error must settle once")
	harness.eq(results["fake-bad-pattern"].probe_failed, true, "completion failure marker")
	harness.truthy(type(results["fake-bad-pattern"].error) == "string", "completion failure detail")
end)

harness.test("probe_all reuses the cached results within a session", function()
	local cached = { gcc = { available = true, path = "/usr/bin/gcc", version = "13.2.0" } }
	tools.results = cached
	local got
	tools.probe_all(function(results)
		got = results
	end)
	harness.eq(got, cached, "cached results must be returned without probing")
	tools.results = nil
end)

harness.test("probe_all dispatches concurrent waiters exactly once", function()
	local pending_cb
	local starts = 0
	local cached = { gcc = { available = true, path = "/usr/bin/gcc", version = "13.2.0" } }
	with_probe_all_stub(function(_, cb)
		starts = starts + 1
		pending_cb = cb
	end, function()
		local calls = {}
		local function waiter(name)
			return function(results)
				calls[#calls + 1] = { name = name, results = results }
			end
		end
		tools.probe_all(waiter("first"))
		tools.probe_all(waiter("second"))
		tools.probe_all(waiter("third"))
		harness.eq(starts, 1, "one underlying probe")
		harness.truthy(pending_cb ~= nil, "probe callback captured")
		pending_cb(cached)

		harness.eq(#calls, 3, "every waiter must run")
		for _, call in ipairs(calls) do
			harness.eq(call.results, cached, "waiters share the cached table")
		end
		harness.eq(tools.results, cached, "cache is populated")
		harness.eq(tools.probing, false, "probing state is cleared")
	end)
end)

harness.test("probe_all keeps dispatching waiters after one throws", function()
	local pending_cb
	local cached = { gcc = { available = true, path = "/usr/bin/gcc", version = "13.2.0" } }
	with_probe_all_stub(function(_, cb)
		pending_cb = cb
	end, function()
		local calls = {}
		tools.probe_all(function()
			calls[#calls + 1] = "throwing"
			error("waiter exploded")
		end)
		tools.probe_all(function()
			calls[#calls + 1] = "second"
		end)
		harness.truthy(pending_cb ~= nil, "probe callback captured")
		local ok, err = pcall(pending_cb, cached)
		harness.eq(ok, false, "waiter error must propagate after dispatch")
		harness.truthy(tostring(err):match("waiter exploded") ~= nil, "waiter error detail")
		harness.eq(table.concat(calls, ","), "throwing,second", "remaining waiters still run")
		harness.eq(tools.results, cached, "cache remains consistent")
		harness.eq(tools.probing, false, "probing state is cleared")
	end)
end)

harness.test("probe_all resets state after a synchronous probe exception", function()
	with_probe_all_stub(function()
		error("synchronous probe exploded")
	end, function()
		local calls, results = 0, nil
		local ok, err = pcall(tools.probe_all, function(value)
			calls = calls + 1
			results = value
		end)
		harness.eq(ok, false, "synchronous probe error must propagate")
		harness.truthy(tostring(err):match("synchronous probe exploded") ~= nil, "probe error detail")
		harness.eq(calls, 1, "the caller still receives failure results")
		harness.eq(tools.probing, false, "probing state must reset")
		harness.eq(tools.results, nil, "an incomplete probe must not be cached")
		harness.truthy(results.gcc ~= nil, "failure results cover the registry")
		harness.eq(results.gcc.probe_failed, true, "failure results are marked")
		harness.truthy(type(results.gcc.error) == "string", "failure results carry the error")
	end)
end)

-- ── report rows ───────────────────────────────────────────────────────────

local function test_def(id, opts)
	return vim.tbl_extend("force", {
		id = id,
		label = id,
		bins = { id },
		enables = { id .. " feature" },
		install = { apt = "apt install " .. id },
		missing_level = "info",
	}, opts or {})
end

harness.test("rows map availability to ok, warn, error and info", function()
	local defs = {
		test_def("present", { min = "1.0.0" }),
		test_def("old", { min = "9.0.0" }),
		test_def("bad", { missing_level = "error" }),
		test_def("opt", { missing_level = "info" }),
	}
	local rows = tools.rows({
		present = { available = true, path = "/bin/present", version = "2.5.0" },
		old = { available = true, path = "/bin/old", version = "1.0.0", too_old = true },
	}, defs)

	harness.eq(#rows, 4, "one row per definition")
	harness.eq(rows[1].status, "ok", "present")
	harness.eq(rows[2].status, "warn", "too old")
	harness.eq(rows[3].status, "error", "required and missing")
	harness.eq(rows[4].status, "info", "optional and missing")

	harness.truthy(tools.describe(rows[3]):match("not found") ~= nil, "missing description")
	harness.truthy(tools.describe(rows[3]):match("bad feature") ~= nil, "disabled features listed")
	harness.truthy(tools.describe(rows[2]):match("older than 9%.0%.0") ~= nil, "old description")
	harness.truthy(tools.install_hint(rows[3]):match("apt install bad") ~= nil, "install hint")
end)

harness.test("rows report failed probes as warnings with details", function()
	local defs = {
		test_def("spawn-failed"),
		test_def("probe-failed"),
	}
	local rows = tools.rows({
		["spawn-failed"] = { available = true, path = "/bin/spawn-failed", spawn_failed = true, error = "ENOEXEC" },
		["probe-failed"] = { available = true, path = "/bin/probe-failed", probe_failed = true, error = "bad pattern" },
	}, defs)

	harness.eq(rows[1].status, "warn", "spawn failure is not healthy")
	harness.eq(rows[2].status, "warn", "probe failure is not healthy")
	harness.truthy(tools.describe(rows[1]):match("probe failed") ~= nil, "spawn failure description")
	harness.truthy(tools.describe(rows[1]):match("ENOEXEC") ~= nil, "spawn failure detail")
	harness.truthy(tools.describe(rows[2]):match("bad pattern") ~= nil, "probe failure detail")
end)

harness.test("health_rows reports probing state and synchronous cache completion", function()
	local real_results, real_probing, real_probe_all = tools.results, tools.probing, tools.probe_all
	tools.results = nil
	tools.probing = false
	tools.probe_all = function(cb)
		tools.results = { gcc = { available = true, path = "/usr/bin/gcc", version = "13.2.0" } }
		cb(tools.results)
	end

	local rows, probing = tools.health_rows()
	local gcc
	for _, row in ipairs(rows) do
		if row.id == "gcc" then
			gcc = row
		end
	end
	harness.eq(probing, false, "synchronous completion must not claim a background probe")
	harness.truthy(gcc ~= nil and gcc.version == "13.2.0", "synchronous cache must be rendered")

	tools.results = nil
	tools.probing = true
	local _, in_flight = tools.health_rows()
	harness.eq(in_flight, true, "an in-flight probe must be reported")

	tools.results, tools.probing, tools.probe_all = real_results, real_probing, real_probe_all
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P2 tool registry tests")
os.exit(ok and 0 or 1)
