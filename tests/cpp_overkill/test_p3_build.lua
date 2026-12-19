-- P3 end-to-end: preset and kind builds through the real CMake driver
-- (tasks 3.4, 3.6). Requires cmake, ninja and a C++ compiler.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p3_build.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")
local fx = dofile(helpers .. "/fixtures.lua")

local build = require("core.levix.cpp.build")
local context = require("core.levix.profiles.cpp_overkill.context")
local profiles = require("core.levix.profiles")
local state = require("core.levix.profiles.cpp_overkill.state")

local temp_dirs = {}
local function tmpdir(name)
	local dir = vim.fs.normalize(vim.fn.tempname() .. "-" .. name)
	vim.fn.mkdir(dir, "p")
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

local function wait_done(state_table, label)
	local ok = vim.wait(30000, function()
		return state_table.done
	end, 20)
	harness.truthy(ok, "timeout: " .. label)
	return state_table.value
end

--- Run configure or build with context options; returns ok.
local function run(fn, root, opts, label)
	local state_table = { done = false, value = nil }
	fn(root, function(ok)
		state_table.done = true
		state_table.value = ok
	end, opts)
	return wait_done(state_table, label)
end

local function cache_line(build_dir, needle)
	for _, line in ipairs(vim.fn.readfile(build_dir .. "/CMakeCache.txt")) do
		if line:find(needle, 1, true) then
			return true
		end
	end
	return false
end

local function opts_for(root)
	return context.resolve({ kind = "cmake", root = root, build_dir = root .. "/build" })
end

local function build_ctx(root, label)
	local opts = opts_for(root)
	opts.silent_success = true
	return opts, run(build.cmake_build, root, opts, label)
end

local function have_tools()
	return vim.fn.executable("cmake") == 1
		and vim.fn.executable("ninja") == 1
		and (vim.fn.executable("g++") == 1 or vim.fn.executable("clang++") == 1)
end

if not have_tools() then
	harness.test("preset and kind builds need cmake, ninja and a compiler", function()
		harness.skip("cmake/ninja/compiler unavailable")
	end)
	local ok = harness.summary("P3 preset/kind build tests")
	os.exit(ok and 0 or 1)
end

local state_dir = tmpdir("p3-build-state")
state.path = state_dir .. "/cpp_state.json"
state.reset()
context.reset_cache()

local function set_preset_async(project_root, preset_name)
	local state_table = { done = false, value = nil }
	context.set(project_root, { preset = preset_name }, function(ctx)
		state_table.done = true
		state_table.value = ctx
	end)
	return wait_done(state_table, "async preset set " .. preset_name)
end

local function write_file(path, lines)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
end

local raw_run = vim.notify
local notifications = {}
vim.notify = function(msg, level)
	notifications[#notifications + 1] = { msg = msg, level = level }
end

local root = fx.cmake_presets(tmpdir("p3-presets"))
local preset_opts, debug_ok = nil, nil
local release_opts, release_ok = nil, nil

harness.test("a configure preset builds in its own binaryDir", function()
	local ctx = set_preset_async(root, "debug")
	harness.truthy(ctx ~= nil, "preset debug set must succeed after async cmake verification")
	harness.eq(context.get(root).preset, "debug")

	preset_opts, debug_ok = build_ctx(root, "preset debug build")
	harness.eq(debug_ok, true, "preset debug build failed: " .. table.concat(
		vim.tbl_map(function(n)
			return n.msg
		end, notifications),
		" | "
	))
	harness.eq(preset_opts.build_dir, root .. "/preset-debug")
	harness.eq(preset_opts.configure_preset, "debug")
	harness.eq(preset_opts.build_preset, "debug")
	harness.eq(vim.fn.executable(root .. "/preset-debug/app"), 1, "preset binary missing")
	harness.truthy(cache_line(root .. "/preset-debug", "CMAKE_BUILD_TYPE:STRING=Debug"), "Debug cache")
	harness.truthy(cache_line(root .. "/preset-debug", "CMAKE_CXX_STANDARD:UNINITIALIZED=17"), "inherited cache")
end)

harness.test("a second preset builds side by side without touching the first", function()
	local ctx = set_preset_async(root, "release")
	harness.truthy(ctx ~= nil, "preset release set must succeed")
	release_opts, release_ok = build_ctx(root, "preset release build")
	harness.eq(release_ok, true, "preset release build failed")
	harness.eq(release_opts.build_dir, root .. "/preset-release")
	harness.eq(vim.fn.executable(root .. "/preset-release/app"), 1)
	harness.truthy(cache_line(root .. "/preset-release", "CMAKE_BUILD_TYPE:STRING=Release"), "Release cache")
	harness.eq(vim.fn.executable(root .. "/preset-debug/app"), 1, "debug build must survive")
	harness.truthy(cache_line(root .. "/preset-debug", "CMAKE_BUILD_TYPE:STRING=Debug"), "debug cache unchanged")
end)

harness.test("a sanitizer kind gets its own dir and cache flags", function()
	context.set(root, { kind = "asan" })
	local opts, ok = build_ctx(root, "kind asan build")
	harness.eq(ok, true, "kind asan build failed")
	harness.eq(opts.build_dir, root .. "/build-asan")
	harness.eq(opts.configure_preset, nil)
	harness.eq(vim.fn.executable(root .. "/build-asan/app"), 1)
	harness.truthy(cache_line(root .. "/build-asan", "-fsanitize=address,undefined"), "asan flags in cache")
	harness.eq(vim.fn.executable(root .. "/preset-release/app"), 1, "preset build must survive")
end)

harness.test("clean removes only the active context build dir", function()
	local ctx = set_preset_async(root, "debug")
	harness.truthy(ctx ~= nil, "preset debug set must succeed")
	local opts = opts_for(root)
	local state_table = { done = false, value = nil }
	build.cmake_clean(root, function(ok)
		state_table.done = true
		state_table.value = ok
	end, { force = true, build_dir = opts.build_dir, preset_dir = opts.preset_dir })

	harness.eq(wait_done(state_table, "preset clean"), true)
	harness.eq(vim.fn.isdirectory(root .. "/preset-debug"), 0, "active preset dir removed")
	harness.eq(vim.fn.isdirectory(root .. "/preset-release"), 1, "other preset dir preserved")
	harness.eq(vim.fn.isdirectory(root .. "/build-asan"), 1, "kind dir preserved")
end)

harness.test("invalid presets fail without crashing and keep the legacy dir", function()
	local bare = fx.cmake_basic(tmpdir("p3-invalid-preset"))
	local notes_before = #notifications
	harness.eq(context.set(bare, { preset = "missing-preset" }), nil)
	local added = {}
	for index = notes_before + 1, #notifications do
		added[#added + 1] = notifications[index].msg
	end
	harness.truthy(#added >= 1, "unknown preset must notify")
	harness.truthy(
		table.concat(added, " "):find("missing-preset", 1, true) ~= nil,
		"notification should name the preset: " .. table.concat(added, " | ")
	)
	harness.eq(context.get(bare).kind, "debug")
	harness.eq(context.get(bare).build_dir, bare .. "/build")
end)

harness.test("a configure failure releases the lock and reports failure", function()
	local broken = tmpdir("p3-broken")
	vim.fn.writefile({ "cmake_minimum_required(VERSION 3.21)", "this is not cmake syntax" }, broken .. "/CMakeLists.txt")
	local state_table = { done = false, value = nil }
	build.cmake_configure(broken, function(ok)
		state_table.done = true
		state_table.value = ok
	end, { build_dir = broken .. "/build", silent_success = true })

	harness.eq(wait_done(state_table, "broken configure"), false)
	harness.eq(build.building, false, "failed configure must release the operation slot")
	harness.eq(
		vim.fn.filereadable(broken .. "/build/compile_commands.json"),
		0,
		"failed configure must not produce a compile DB"
	)
end)

harness.test("the profile resolver drives the core commands, teardown restores legacy", function()
	state.reset()
	local project_root = fx.cmake_basic(tmpdir("p3-resolver"))
	profiles.setup()
	harness.eq(profiles.activate("cpp-overkill"), true)
	context.set(project_root, { kind = "release" })

	local project = require("core.levix.cpp").resolve_project({
		kind = "cmake",
		root = project_root,
		build_dir = project_root .. "/build",
	})
	harness.eq(project.build_dir, project_root .. "/build-release")
	harness.truthy(project.cache_variables ~= nil, "kind options forwarded")

	profiles.deactivate()
	local legacy = require("core.levix.cpp").resolve_project({
		kind = "cmake",
		root = project_root,
		build_dir = project_root .. "/build",
	})
	harness.eq(legacy.build_dir, project_root .. "/build")
	harness.eq(legacy.cache_variables, nil)
	harness.eq(legacy.configure_preset, nil)
	harness.eq(legacy.build_preset, nil)
end)

harness.test("clean rejects nested build-kind dirs unless validated as preset dirs", function()
	local clean_root = fx.cmake_basic(tmpdir("p3-clean-nested-kind"))
	local nested_kind = clean_root .. "/nested/build-asan"
	write_file(nested_kind .. "/CMakeCache.txt", { "# cache" })

	local state_table = { done = false, value = nil }
	build.cmake_clean(clean_root, function(ok)
		state_table.done = true
		state_table.value = ok
	end, { force = true, build_dir = nested_kind })

	harness.eq(wait_done(state_table, "nested kind clean"), false, "nested build-asan without preset_dir must be refused")
	harness.eq(vim.fn.isdirectory(nested_kind), 1, "nested build-kind directory must not be deleted")

	-- Explicit preset binaryDir with CMakeCache.txt passes hardened validation.
	local preset_nested = clean_root .. "/out/debug"
	write_file(preset_nested .. "/CMakeCache.txt", { "# cache" })
	local no_cache_preset = clean_root .. "/out/no-cache"
	vim.fn.mkdir(no_cache_preset, "p")

	state_table = { done = false, value = nil }
	build.cmake_clean(clean_root, function(ok)
		state_table.done = true
		state_table.value = ok
	end, { force = true, build_dir = no_cache_preset, preset_dir = true })
	harness.eq(wait_done(state_table, "preset without cache"), false, "preset dir without CMakeCache.txt must be refused")
	harness.eq(vim.fn.isdirectory(no_cache_preset), 1)

	state_table = { done = false, value = nil }
	build.cmake_clean(clean_root, function(ok)
		state_table.done = true
		state_table.value = ok
	end, { force = true, build_dir = preset_nested, preset_dir = true })
	harness.eq(wait_done(state_table, "valid preset clean"), true)
	harness.eq(vim.fn.isdirectory(preset_nested), 0, "validated nested preset dir removed")
end)

harness.test("clean rejects path traversal and symlinks escaping project root", function()
	local clean_root = fx.cmake_basic(tmpdir("p3-clean-escape"))
	local outside = tmpdir("p3-clean-outside")
	write_file(outside .. "/CMakeCache.txt", { "# cache" })

	local traversal = clean_root .. "/../" .. vim.fs.basename(outside)
	local state_table = { done = false, value = nil }
	build.cmake_clean(clean_root, function(ok)
		state_table.done = true
		state_table.value = ok
	end, { force = true, build_dir = traversal, preset_dir = true })
	harness.eq(wait_done(state_table, "traversal clean"), false, ".. traversal must be refused")
	harness.eq(vim.fn.isdirectory(outside), 1, "outside dir preserved after traversal attempt")

	local symlink_dir = clean_root .. "/build-asan"
	harness.truthy(vim.uv.fs_symlink(outside, symlink_dir), "symlink creation")
	state_table = { done = false, value = nil }
	build.cmake_clean(clean_root, function(ok)
		state_table.done = true
		state_table.value = ok
	end, { force = true, build_dir = symlink_dir })
	harness.eq(wait_done(state_table, "symlink escape clean"), false, "symlink escaping root must be refused")
	harness.eq(vim.fn.isdirectory(outside), 1, "symlink target outside root must survive")
end)

vim.notify = raw_run
context.reset_cache()
state.reset()

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P3 preset/kind build tests")
os.exit(ok and 0 or 1)
