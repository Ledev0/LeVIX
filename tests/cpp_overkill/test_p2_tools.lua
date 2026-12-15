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

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P2 tool registry tests")
os.exit(ok and 0 or 1)
