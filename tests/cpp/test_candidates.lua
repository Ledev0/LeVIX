-- P2 test: C++ candidate discovery and explicit target matching.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_candidates.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local build = require("core.levix.cpp.build")
local contract = require("core.levix.cpp.build_result")

local temp_dirs = {}

local function tmpdir(name)
	local dir = vim.fs.normalize(vim.fn.tempname() .. "-" .. name)
	vim.fn.mkdir(dir, "p")
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

local function write_file(path, lines)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines or { "" }, path)
end

local function make_executable(path)
	write_file(path, { "" })
	vim.fn.setfperm(path, "rwxr-xr-x")
end

local function set_mtime(path, seconds)
	local ok = vim.uv.fs_utime(path, seconds, seconds)
	harness.truthy(ok, "failed to set mtime for " .. path)
end

local function write_ninja(dir, targets)
	local lines = {}
	for _, target in ipairs(targets) do
		lines[#lines + 1] = string.format(
			"build %s: CXX_EXECUTABLE_LINKER__%s_Debug CMakeFiles/%s.dir/main.cpp.o",
			target,
			target:gsub("[^%w_]", "_"),
			target:gsub("[^%w_]", "_")
		)
	end
	write_file(dir .. "/build.ninja", lines)
end

local function with_legacy_last(value, fn)
	local saved = build.last
	build.last = value
	local ok, err = pcall(fn)
	build.last = saved
	if not ok then
		error(err, 0)
	end
end

local function find_candidate(candidates, path)
	for _, candidate in ipairs(candidates) do
		if candidate.path == path then
			return candidate
		end
	end
	return nil
end

harness.test("raw paths with spaces and colons stay exact and non-executables are excluded", function()
	local dir = tmpdir("discover build:colon space")
	local raw_dir = dir .. "/./"
	local exe_name = "my app:one"
	make_executable(dir .. "/" .. exe_name)
	write_file(dir .. "/not-executable", { "" })
	make_executable(dir .. "/libignored.so")
	set_mtime(dir .. "/" .. exe_name, 1000)
	write_file(dir .. "/build.ninja", {
		"build my$ app$:one: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
	})

	local result = build.discover_candidates(raw_dir, { ok = true, started = 500 })
	harness.eq(#result.candidates, 1)
	harness.eq(result.candidates[1].path, raw_dir .. exe_name, "raw candidate path must not be normalized")
	harness.eq(result.candidates[1].name, exe_name)
	harness.eq(result.candidates[1].verified, true)
	harness.eq(result.candidates[1].declared, true)
	harness.eq(result.candidates[1].unchanged, false)

	local legacy = build.find_executables(raw_dir)
	harness.eq(#legacy, 1)
	harness.eq(legacy[1].path, dir .. "/" .. exe_name, "legacy find_executables must keep normalized paths")
	local legacy_targets = build.find_target_executables(raw_dir)
	harness.eq(#legacy_targets, 1)
	harness.eq(legacy_targets[1], dir .. "/" .. exe_name)

	local by_path = build.match_candidate(result.candidates, { path = raw_dir .. exe_name })
	harness.eq(by_path.status, "matched")
	harness.eq(by_path.candidate.path, raw_dir .. exe_name)
	local by_name = build.match_candidate(result.candidates, exe_name)
	harness.eq(by_name.status, "matched")
	harness.eq(by_name.candidate.path, raw_dir .. exe_name)
end)

harness.test("duplicate basenames stay distinct and explicit target matching never guesses", function()
	local dir = tmpdir("discover-duplicates")
	local bin_app = dir .. "/bin/app"
	local sub_app = dir .. "/sub/app"
	local tool = dir .. "/tool"
	make_executable(bin_app)
	make_executable(sub_app)
	make_executable(tool)
	set_mtime(bin_app, 1000)
	set_mtime(sub_app, 2000)
	set_mtime(tool, 3000)
	write_ninja(dir, { "bin/app", "sub/app", "tool" })

	local result = build.discover_candidates(dir, { ok = true, started = 1500 }, { target = "app" })
	harness.eq(#result.candidates, 3)
	local bin_candidate = find_candidate(result.candidates, bin_app)
	local sub_candidate = find_candidate(result.candidates, sub_app)
	harness.truthy(bin_candidate and sub_candidate, "both duplicate-basename candidates must be present")
	harness.eq(result.candidates[1].path, tool, "newest candidate sorts first")
	harness.eq(bin_candidate.name, "app")
	harness.eq(sub_candidate.name, "app")
	harness.eq(bin_candidate.declared, true)
	harness.eq(bin_candidate.unchanged, true)
	harness.eq(sub_candidate.unchanged, false)

	harness.eq(result.match.status, "ambiguous")
	harness.eq(result.match.candidate, nil, "ambiguous name matching must not pick the first candidate")
	harness.eq(#result.match.matches, 2)

	local exact_path = build.match_candidate(result.candidates, { path = sub_app })
	harness.eq(exact_path.status, "matched")
	harness.eq(exact_path.candidate.path, sub_app)
	local wrong_path = build.match_candidate(result.candidates, { path = dir .. "/missing/app" })
	harness.eq(wrong_path.status, "not_found", "path matching must not fall back to basename")
	harness.eq(wrong_path.candidate, nil)
	local unique_name = build.match_candidate(result.candidates, "tool")
	harness.eq(unique_name.status, "matched")
	harness.eq(unique_name.candidate.path, tool)
	local conflicting = build.match_candidate(result.candidates, { path = sub_app, name = "tool" })
	harness.eq(conflicting.status, "not_found")
	local invalid = build.match_candidate(result.candidates, {})
	harness.eq(invalid.status, "invalid")
	harness.eq(build.match_candidate(nil, "app").status, "invalid")

	-- Discovery candidates fit the accepted Build Result metadata contract.
	local finalized, err = contract.finalize({
		ok = true,
		project_kind = "cmake",
		root = dir,
		build_dir = dir,
		resolution = "ambiguous",
		candidates = result.candidates,
	}, { is_executable = function(path) return vim.fn.executable(path) == 1 end })
	harness.eq(err, nil)
	harness.truthy(finalized ~= nil)
	harness.eq(#finalized.candidates, 3)
end)

harness.test("missing or stale build state yields no candidates without reading build.last", function()
	local dir = tmpdir("discover-state")
	local bin = dir .. "/app"
	make_executable(bin)
	set_mtime(bin, 1000)
	local no_meta_dir = tmpdir("discover-state-nometa")
	make_executable(no_meta_dir .. "/old")
	set_mtime(no_meta_dir .. "/old", 1000)

	local sentinel = { ok = true, started = 0, binary = "/other/project/app" }
	with_legacy_last(sentinel, function()
		local missing = build.discover_candidates(dir, nil)
		harness.eq(#missing.candidates, 0)
		harness.eq(missing.verified, false)
		harness.truthy(missing.reason ~= nil)
		harness.eq(#build.discover_candidates(dir, { ok = false }).candidates, 0)
		harness.eq(#build.discover_candidates(dir, { ok = "yes" }).candidates, 0)
		harness.eq(#build.discover_candidates(dir, "bad").candidates, 0)

		-- A missing `started` and stale `started` cannot verify unmarked artifacts.
		harness.eq(#build.discover_candidates(no_meta_dir, { ok = true }).candidates, 0)
		local stale = build.discover_candidates(no_meta_dir, { ok = true, started = 2000 })
		harness.eq(#stale.candidates, 0)
		harness.eq(stale.verified, false)
		harness.eq(stale.skipped, 1)
		harness.eq(stale.reason:find("cannot verify", 1, true) ~= nil, true)

		-- Discovery must neither read nor mutate the unrelated global state.
		harness.eq(build.last, sentinel)
		harness.eq(build.last.binary, "/other/project/app")
		harness.eq(#build.discover_candidates(dir, { ok = false, started = 0 }).candidates, 0)
		harness.eq(build.last, sentinel)

		-- Declared targets can be verified with explicit state without M.last.
		set_mtime(bin, 1000)
		write_ninja(dir, { "app" })
		local declared = build.discover_candidates(dir, { ok = true, started = 2000 })
		harness.eq(#declared.candidates, 1)
		harness.eq(declared.candidates[1].unchanged, true)
		harness.eq(build.last, sentinel)
	end)
end)

harness.test("empty, missing and non-executable target cases return no candidates", function()
	local empty = tmpdir("discover-empty")
	local empty_result = build.discover_candidates(empty, { ok = true, started = 0 }, { target = "app" })
	harness.eq(#empty_result.candidates, 0)
	harness.eq(empty_result.verified, false)
	harness.eq(empty_result.target_aware, false)
	harness.eq(empty_result.reason:find("cannot verify", 1, true) ~= nil, true)
	harness.eq(empty_result.match.status, "not_found")

	local missing = build.discover_candidates(empty .. "/does-not-exist", { ok = true, started = 0 })
	harness.eq(#missing.candidates, 0)
	harness.eq(missing.verified, false)
	harness.truthy(missing.reason ~= nil)

	local dir = tmpdir("discover-non-executable")
	write_file(dir .. "/noexec", { "" })
	write_ninja(dir, { "noexec", "app" })
	make_executable(dir .. "/app")
	set_mtime(dir .. "/app", 2000)

	local only_app = build.discover_candidates(dir, { ok = true, started = 1000 })
	harness.eq(#only_app.candidates, 1)
	harness.eq(only_app.candidates[1].name, "app")
	harness.eq(find_candidate(only_app.candidates, dir .. "/noexec"), nil)

	vim.fn.delete(dir .. "/app")
	local none = build.discover_candidates(dir, { ok = true, started = 1000 })
	harness.eq(#none.candidates, 0)
	harness.eq(none.target_aware, true)
	harness.eq(none.verified, false)
	harness.truthy(none.reason:find("none of its declared", 1, true) ~= nil, none.reason)
end)

harness.test("explicit build directory isolation separates sibling build trees and state", function()
	local parent = tmpdir("discover-isolation")
	local dir_a = parent .. "/build debug A"
	local dir_b = parent .. "/build release B"
	local bin_a = dir_a .. "/app"
	local bin_b = dir_b .. "/app"
	vim.fn.mkdir(dir_a, "p")
	vim.fn.mkdir(dir_b, "p")
	make_executable(bin_a)
	make_executable(bin_b)
	set_mtime(bin_a, 1000)
	set_mtime(bin_b, 3000)
	write_ninja(dir_a, { "app" })
	write_ninja(dir_b, { "app" })

	local sentinel = { ok = true, started = 5000 }
	with_legacy_last(sentinel, function()
		local a = build.discover_candidates(dir_a, { ok = true, started = 500 }, {
			target = { path = bin_a },
		})
		harness.eq(#a.candidates, 1)
		harness.eq(a.candidates[1].path, bin_a)
		harness.eq(a.candidates[1].unchanged, false)
		harness.eq(a.match.status, "matched")

		local b = build.discover_candidates(dir_b, { ok = true, started = 5000 }, {
			target = { path = bin_a },
		})
		harness.eq(#b.candidates, 1)
		harness.eq(b.candidates[1].path, bin_b)
		harness.eq(b.candidates[1].unchanged, true)
		harness.eq(b.match.status, "not_found", "another tree's exact path must not match")
		harness.eq(#build.discover_candidates(dir_b, { ok = false, started = 5000 }).candidates, 0)
	end)
end)

harness.test("discovery scans each source once per call and repeated calls stay stable", function()
	local dir = tmpdir("discover-once")
	make_executable(dir .. "/app")
	set_mtime(dir .. "/app", 2000)
	write_ninja(dir, { "app" })

	local real_find_executables = build.find_executables
	local real_find_targets = build.find_target_executables
	local executable_scans, target_scans = 0, 0
	build.find_executables = function(...)
		executable_scans = executable_scans + 1
		return real_find_executables(...)
	end
	build.find_target_executables = function(...)
		target_scans = target_scans + 1
		return real_find_targets(...)
	end

	local ok, err = pcall(function()
		local first = build.discover_candidates(dir, { ok = true, started = 1000 })
		harness.eq(executable_scans, 1)
		harness.eq(target_scans, 1)
		harness.eq(#first.candidates, 1)

		local second = build.discover_candidates(dir, { ok = true, started = 1000 })
		harness.eq(executable_scans, 2)
		harness.eq(target_scans, 2)
		harness.eq(#second.candidates, 1)
		harness.eq(second.candidates[1].path, first.candidates[1].path)
		harness.truthy(second.candidates[1] ~= first.candidates[1], "each call returns fresh metadata tables")

		local legacy = build.resolve_executables(dir, { ok = true, started = 1000 })
		harness.eq(executable_scans, 3)
		harness.eq(target_scans, 3)
		harness.eq(#legacy.candidates, 1)
	end)
	build.find_executables = real_find_executables
	build.find_target_executables = real_find_targets
	if not ok then
		error(err, 0)
	end
end)

harness.test("legacy resolve_executables keeps normalized paths and M.last fallback", function()
	local dir = tmpdir("discover-legacy")
	make_executable(dir .. "/app")
	set_mtime(dir .. "/app", 2000)
	write_ninja(dir, { "app" })
	local raw_dir = dir .. "/./"

	local declared, reason = build.find_target_executables(raw_dir)
	harness.eq(reason, nil)
	harness.eq(declared[1], dir .. "/app")

	with_legacy_last({ ok = true, started = 1000 }, function()
		local selection = build.resolve_executables(raw_dir)
		harness.eq(#selection.candidates, 1)
		harness.eq(selection.candidates[1].path, dir .. "/app")
		harness.eq(selection.candidates[1].declared, true)
		harness.eq(selection.candidates[1].verified, true)
		harness.eq(selection.candidates[1].unchanged, false)
	end)
end)

harness.test("discovery candidates finalize as a resolved Build Result", function()
	local dir = tmpdir("discover-finalize")
	local bin = dir .. "/app"
	make_executable(bin)
	set_mtime(bin, 2000)
	write_ninja(dir, { "app" })

	local discovery = build.discover_candidates(dir, { ok = true, started = 1500 })
	harness.eq(#discovery.candidates, 1)
	local result, err = contract.finalize({
		ok = true,
		project_kind = "cmake",
		root = dir,
		build_dir = dir,
		resolution = "resolved",
		executable = discovery.candidates[1].path,
		target = discovery.candidates[1],
		candidates = discovery.candidates,
	}, { is_executable = function(path) return vim.fn.executable(path) == 1 end })
	harness.eq(err, nil)
	harness.truthy(result ~= nil)
	harness.eq(result.executable, bin)
	harness.eq(result.target.path, bin)
	harness.eq(result.candidates[1].declared, true)
	harness.eq(result.candidates[1].unchanged, false)
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("C++ candidate discovery tests")
os.exit(ok and 0 or 1)
