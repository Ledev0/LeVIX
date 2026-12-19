-- P3 test: persisted context, presets/kinds/targets pickers and the core
-- configure/build/clean integration hook (tasks 3.3, 3.5).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p3_context.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")
local fx = dofile(helpers .. "/fixtures.lua")

local state = require("core.levix.profiles.cpp_overkill.state")
local context = require("core.levix.profiles.cpp_overkill.context")
local profiles = require("core.levix.profiles")

local temp_dirs = {}
local function tmpdir(name)
	local dir = vim.fs.normalize(vim.fn.tempname() .. "-" .. name)
	vim.fn.mkdir(dir, "p")
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

local function write(path, lines)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
end

local function capture_notifications(fn)
	local real_notify = vim.notify
	local captured = {}
	vim.notify = function(msg, level)
		captured[#captured + 1] = { msg = msg, level = level }
	end
	local ok, err = pcall(fn)
	vim.notify = real_notify
	if not ok then
		error(err, 0)
	end
	return captured
end

local function stub_select(choice_index)
	local real_select = vim.ui.select
	local seen = {}
	vim.ui.select = function(items, opts, cb)
		seen.items = items
		seen.opts = opts
		cb(items[choice_index or 1])
	end
	return seen, function()
		vim.ui.select = real_select
	end
end

-- Isolated state file for this suite.
local state_dir = tmpdir("state")
local default_state_path = state.path
state.path = state_dir .. "/cpp_state.json"

local function set_preset_sync(root, preset_name)
	local done, res = false, nil
	context.set(root, { preset = preset_name }, function(ctx)
		done = true
		res = ctx
	end)
	local waited = vim.wait(5000, function()
		return done
	end, 10)
	harness.truthy(waited, "timeout waiting for async preset set")
	return res
end

local function pick_preset_sync(root, pick_fn)
	local real_select = vim.ui.select
	local seen = {}
	local done = false
	vim.ui.select = function(items, opts, cb)
		seen.items = items
		seen.opts = opts
		local choice = pick_fn and pick_fn(items) or items[1]
		cb(choice)
		done = true
	end
	local ok, err = pcall(context.pick_preset, root)
	if ok then
		vim.wait(5000, function()
			return done
		end, 10)
	end
	vim.ui.select = real_select
	harness.truthy(ok, tostring(err))
	return seen, done
end

harness.test("default state path uses cpp_state.json per spec 4.5", function()
	harness.truthy(
		default_state_path:match("/levix/cpp_state%.json$") ~= nil,
		"expected .../levix/cpp_state.json, got " .. tostring(default_state_path)
	)
end)

harness.test("state migrates legacy cpp-overkill.json without overwriting cpp_state.json", function()
	state.reset()
	local legacy_path = state_dir .. "/cpp-overkill.json"
	vim.fn.delete(legacy_path)

	-- Case 1: only legacy file exists -> migrate to cpp_state.json.
	write(legacy_path, {
		vim.json.encode({
			version = 1,
			projects = {
				["/project/legacy"] = { preset = "debug", kind = "debug", target = "old_app" },
			},
		}),
	})
	local migrated = state.load()
	harness.eq(migrated.projects["/project/legacy"].target, "old_app")
	harness.eq(vim.fn.filereadable(state.path), 1, "cpp_state.json must be written")
	harness.eq(vim.fn.filereadable(legacy_path), 0, "legacy file removed after migration")

	-- Case 2: both exist -> merge missing roots only, never overwrite cpp_state.json.
	state.set("/project/existing", { kind = "asan", target = "new_app" })
	write(legacy_path, {
		vim.json.encode({
			version = 1,
			projects = {
				["/project/existing"] = { kind = "release", target = "stale_app" },
				["/project/extra"] = { kind = "relwithdebinfo" },
			},
		}),
	})
	local merged = state.load()
	harness.eq(merged.projects["/project/existing"].kind, "asan", "existing state must not be overwritten")
	harness.eq(merged.projects["/project/existing"].target, "new_app")
	harness.eq(merged.projects["/project/extra"].kind, "relwithdebinfo", "missing legacy root merged")
	harness.eq(vim.fn.filereadable(legacy_path), 0, "legacy file removed after merge")

	-- Case 3: corrupt legacy file degrades safely without crashing.
	state.reset()
	write(legacy_path, { "{corrupt" })
	local safe = state.load()
	harness.eq(next(safe.projects), nil)
	vim.fn.delete(legacy_path)
	state.reset()
end)

harness.test("state persists per-root context and survives corrupt JSON", function()
	state.reset()
	state.set("/project/a", { preset = "debug", kind = "asan", target = "app" })
	state.set("/project/b", { kind = "release" })

	local reloaded = state.load()
	harness.eq(reloaded.projects["/project/a"].preset, "debug")
	harness.eq(reloaded.projects["/project/a"].kind, "asan")
	harness.eq(reloaded.projects["/project/a"].target, "app")
	harness.eq(reloaded.projects["/project/b"].kind, "release")

	write(state.path, { "{not json" })
	local recovered = state.load()
	harness.eq(type(recovered.projects), "table")
	harness.eq(next(recovered.projects), nil, "corrupt state degrades to empty")
	state.reset()
end)

harness.test("context defaults to the legacy debug build dir", function()
	state.reset()
	local root = tmpdir("ctx-default")
	local ctx = context.get(root)
	harness.eq(ctx.kind, "debug")
	harness.eq(ctx.preset, nil)
	harness.eq(ctx.build_dir, root .. "/build")
	harness.eq(ctx.cache_variables.CMAKE_BUILD_TYPE, "Debug")
	harness.eq(ctx.preset_dir, false)
end)

local function reset_tools_cache(cmake_result)
	local tools = require("core.levix.profiles.cpp_overkill.tools")
	tools.results = cmake_result ~= nil and { cmake = cmake_result } or nil
	if context.reset_cache then
		context.reset_cache()
	end
end

harness.test("preset context resolves binaryDir and matching build preset", function()
	state.reset()
	reset_tools_cache({ available = true, version = "3.28.0" })
	local root = fx.cmake_presets(tmpdir("ctx-preset"))
	set_preset_sync(root, "debug")

	local ctx = context.get(root)
	harness.eq(ctx.preset, "debug")
	harness.eq(ctx.build_dir, root .. "/preset-debug")
	harness.eq(ctx.build_preset, "debug")
	harness.eq(ctx.cache_variables, nil, "presets own the cache variables")
	harness.eq(ctx.preset_dir, true)

	local opts = context.resolve({ kind = "cmake", root = root, build_dir = root .. "/build" })
	harness.eq(opts.build_dir, root .. "/preset-debug")
	harness.eq(opts.configure_preset, "debug")
	harness.eq(opts.build_preset, "debug")
	harness.eq(opts.preset_dir, true)
	reset_tools_cache(nil)
end)

harness.test("kind context isolates build dirs and clears an active preset", function()
	state.reset()
	reset_tools_cache({ available = true, version = "3.28.0" })
	local root = fx.cmake_presets(tmpdir("ctx-kind"))
	set_preset_sync(root, "release")
	context.set(root, { kind = "asan" })

	local ctx = context.get(root)
	harness.eq(ctx.preset, nil, "picking a kind leaves preset mode")
	harness.eq(ctx.kind, "asan")
	harness.eq(ctx.build_dir, root .. "/build-asan")
	harness.truthy(ctx.cache_variables.CMAKE_CXX_FLAGS:find("-fsanitize=address", 1, true) ~= nil)
	reset_tools_cache(nil)
end)

harness.test("invalid presets and kinds are refused without changing state", function()
	state.reset()
	reset_tools_cache({ available = true, version = "3.28.0" })
	local root = fx.cmake_presets(tmpdir("ctx-invalid"))
	local notes = capture_notifications(function()
		harness.eq(context.set(root, { preset = "does-not-exist" }), nil)
		harness.eq(context.set(root, { kind = "nope" }), nil)
	end)
	harness.truthy(#notes >= 2, "each refusal must notify")
	harness.eq(context.get(root).preset, nil)
	harness.eq(context.get(root).kind, "debug")
	reset_tools_cache(nil)
end)

harness.test("cmake minimum refuses unknown, missing, or older versions without bypassing", function()
	state.reset()
	local root = fx.cmake_presets(tmpdir("ctx-cmake-min"))

	-- Unknown version (available=true, version=nil): must refuse set, get, and pick_preset.
	reset_tools_cache({ available = true, version = nil })
	local notes = capture_notifications(function()
		harness.eq(context.set(root, { preset = "debug" }), nil, "unknown cmake version must refuse set")
	end)
	harness.truthy(#notes >= 1, "unknown version refusal must notify")
	harness.eq(state.get(root).preset, nil, "unverified preset must not be persisted")

	-- Simulate a persisted preset when CMake is missing or too old: get must fall back.
	state.set(root, { preset = "debug", kind = "debug" })
	reset_tools_cache({ available = false })
	local missing_ctx
	capture_notifications(function()
		missing_ctx = context.get(root)
	end)
	harness.eq(missing_ctx.preset, nil, "missing cmake must fall back to kind dir")
	harness.eq(missing_ctx.build_dir, root .. "/build")
	harness.truthy(missing_ctx.preset_error ~= nil, "preset_error recorded when cmake missing")

	reset_tools_cache({ available = true, version = "3.20.0" })
	local old_ctx
	capture_notifications(function()
		old_ctx = context.get(root)
	end)
	harness.eq(old_ctx.preset, nil, "older cmake must fall back to kind dir")
	harness.eq(old_ctx.build_dir, root .. "/build")
	harness.truthy(old_ctx.preset_error:find("3.20.0", 1, true) ~= nil, tostring(old_ctx.preset_error))

	local opened = false
	capture_notifications(function()
		local _, did_select = pick_preset_sync(root)
		opened = did_select
	end)
	harness.eq(opened, false, "pick_preset must not open picker when cmake is too old")
	reset_tools_cache(nil)
	state.reset()
end)

harness.test("unprobed cmake triggers async verification and handles stale callbacks safely", function()
	state.reset()
	reset_tools_cache(nil)
	local root = fx.cmake_presets(tmpdir("ctx-async-verify"))
	local tools = require("core.levix.profiles.cpp_overkill.tools")

	-- 1. Persisted preset while tools.results == nil must not bypass synchronously.
	state.set(root, { preset = "debug", kind = "debug" })
	local real_probe = tools.probe
	local pending_cb = nil
	tools.probe = function(_, cb)
		pending_cb = cb
	end

	local events = {}
	local group = vim.api.nvim_create_augroup("LeVIXTestAsyncVerify", { clear = true })
	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = "LeVIXCppContextChanged",
		callback = function(args)
			events[#events + 1] = args.data
		end,
	})

	local initial_ctx = context.get(root)
	harness.eq(initial_ctx.preset, nil, "unverified preset must not activate synchronously")
	harness.eq(initial_ctx.build_dir, root .. "/build", "must fall back while verifying")
	harness.truthy(initial_ctx.verifying == true, "pending verification must be flagged")
	harness.truthy(pending_cb ~= nil, "async probe must be scheduled on demand")

	-- Probe completes with valid CMake -> fires LeVIXCppContextChanged with resolved preset.
	pending_cb({ cmake = { available = true, version = "3.28.0" } })
	vim.api.nvim_del_augroup_by_id(group)
	harness.eq(#events, 1, "verified probe must fire LeVIXCppContextChanged")
	harness.eq(events[1].preset, "debug")
	harness.eq(events[1].build_dir, root .. "/preset-debug")

	-- 2. Stale callback after project/context change must not overwrite newer user state.
	reset_tools_cache(nil)
	state.reset()
	pending_cb = nil
	local set_done, set_res = false, "unset"
	local sync_ret = context.set(root, { preset = "debug" }, function(ctx)
		set_done = true
		set_res = ctx
	end)
	harness.eq(sync_ret, nil, "unverified set must not return active preset synchronously")
	harness.eq(state.get(root).preset, nil, "unverified preset must not be persisted")
	harness.truthy(pending_cb ~= nil, "async probe started for set")

	-- User switches to release kind before the async probe lands.
	context.set(root, { kind = "release" })
	pending_cb({ cmake = { available = true, version = "3.28.0" } })
	harness.eq(set_done, true)
	harness.eq(set_res, nil, "stale set callback must abort without overwriting")
	harness.eq(context.get(root).kind, "release")
	harness.eq(context.get(root).preset, nil)

	-- 3. Stale callback after reset_cache() must not pollute cache.
	reset_tools_cache(nil)
	state.set(root, { preset = "debug", kind = "debug" })
	pending_cb = nil
	context.get(root)
	harness.truthy(pending_cb ~= nil)
	context.reset_cache()
	pending_cb({ cmake = { available = true, version = "3.28.0" } })
	local after_stale = context.get(root)
	harness.eq(after_stale.preset, nil, "stale callback after reset must not populate cache")

	tools.probe = real_probe
	reset_tools_cache(nil)
	state.reset()
end)

harness.test("changing the context fires LeVIXCppContextChanged with data", function()
	state.reset()
	reset_tools_cache({ available = true, version = "3.28.0" })
	local root = fx.cmake_presets(tmpdir("ctx-event"))
	local events = {}
	local group = vim.api.nvim_create_augroup("LeVIXTestContext", { clear = true })
	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = "LeVIXCppContextChanged",
		callback = function(args)
			events[#events + 1] = args.data
		end,
	})

	set_preset_sync(root, "debug")
	context.set(root, { target = "app" })
	vim.api.nvim_del_augroup_by_id(group)

	harness.eq(#events, 2)
	harness.eq(events[1].root, root)
	harness.eq(events[1].preset, "debug")
	harness.eq(events[2].target, "app")
	harness.eq(events[2].build_dir, root .. "/preset-debug")
	reset_tools_cache(nil)
end)

harness.test("preset picker verifies cmake asynchronously and stores the choice", function()
	state.reset()
	reset_tools_cache(nil)
	local root = fx.cmake_presets(tmpdir("ctx-pick-preset"))
	local seen, did_select = pick_preset_sync(root, function(items)
		for _, item in ipairs(items) do
			if item.name == "debug-user" then
				return item
			end
		end
		return nil
	end)
	harness.eq(did_select, true, "picker must open after async cmake verification")

	local labels = {}
	for _, item in ipairs(seen.items or {}) do
		labels[#labels + 1] = item.name
	end
	harness.eq(table.concat(labels, ","), "debug,release,debug-user")
	harness.eq(context.get(root).preset, "debug-user")
	reset_tools_cache(nil)
end)

harness.test("kind picker switches to a kind build dir", function()
	state.reset()
	local root = fx.cmake_presets(tmpdir("ctx-pick-kind"))
	local real_select = vim.ui.select
	vim.ui.select = function(items, _, cb)
		for _, item in ipairs(items) do
			if item.name == "asan" then
				cb(item)
				return
			end
		end
		cb(nil)
	end
	local ok, err = pcall(context.pick_kind, root)
	vim.ui.select = real_select
	harness.truthy(ok, tostring(err))
	harness.eq(context.get(root).kind, "asan")
	harness.eq(context.get(root).build_dir, root .. "/build-asan")
end)

harness.test("msan and coverage enforce compiler-aware flags and cache respect", function()
	state.reset()
	local root = fx.cmake_basic(tmpdir("ctx-compiler"))

	-- Cached GCC compiler in build-msan -> msan must be refused.
	write(root .. "/build-msan/CMakeCache.txt", { "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" })
	local notes = capture_notifications(function()
		harness.eq(context.set(root, { kind = "msan" }), nil, "msan must refuse cached gcc")
	end)
	harness.truthy(#notes >= 1, "msan gcc refusal must notify")
	harness.eq(context.get(root).kind, "debug")

	-- Cached Clang compiler in build-coverage -> clang coverage flags.
	write(root .. "/build-coverage/CMakeCache.txt", { "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/clang++" })
	context.set(root, { kind = "coverage" })
	local cov_clang = context.get(root)
	harness.truthy(
		cov_clang.cache_variables.CMAKE_CXX_FLAGS:find("-fprofile-instr-generate", 1, true) ~= nil,
		"clang coverage flags expected: " .. tostring(cov_clang.cache_variables.CMAKE_CXX_FLAGS)
	)

	-- Cached GCC compiler in build-coverage -> gcc coverage flags.
	write(root .. "/build-coverage/CMakeCache.txt", { "CMAKE_CXX_COMPILER:FILEPATH=/usr/bin/g++" })
	local cov_gcc = context.get(root)
	harness.truthy(
		cov_gcc.cache_variables.CMAKE_CXX_FLAGS:find("--coverage", 1, true) ~= nil,
		"gcc coverage flags expected: " .. tostring(cov_gcc.cache_variables.CMAKE_CXX_FLAGS)
	)

	-- Fresh MSan build: removes gcc cache, sets clang compiler explicitly when clang is available.
	vim.fn.delete(root .. "/build-msan", "rf")
	if vim.fn.executable("clang++") == 1 and vim.fn.executable("clang") == 1 then
		local msan_ctx = context.set(root, { kind = "msan" })
		harness.truthy(msan_ctx ~= nil, "fresh msan should succeed when clang is installed")
		harness.truthy(
			msan_ctx.cache_variables.CMAKE_CXX_FLAGS:find("-fsanitize=memory", 1, true) ~= nil,
			"msan flags missing"
		)
		harness.truthy(
			msan_ctx.cache_variables.CMAKE_CXX_COMPILER
				and msan_ctx.cache_variables.CMAKE_CXX_COMPILER:find("clang", 1, true) ~= nil,
			"fresh msan must configure clang++ explicitly: " .. tostring(msan_ctx.cache_variables.CMAKE_CXX_COMPILER)
		)
		harness.truthy(
			msan_ctx.cache_variables.CMAKE_C_COMPILER
				and msan_ctx.cache_variables.CMAKE_C_COMPILER:find("clang", 1, true) ~= nil,
			"fresh msan must configure clang explicitly: " .. tostring(msan_ctx.cache_variables.CMAKE_C_COMPILER)
		)
	end
	state.reset()
end)

harness.test("target picker uses existing build metadata after restart and validates build dir", function()
	state.reset()
	local root = tmpdir("ctx-target")
	local build_dir = root .. "/build"
	write(build_dir .. "/CMakeCache.txt", {
		"CMAKE_HOME_DIRECTORY:INTERNAL=" .. root,
		"CMAKE_CACHEFILE_DIR:INTERNAL=" .. build_dir,
	})
	write(build_dir .. "/app", { "" })
	vim.fn.setfperm(build_dir .. "/app", "rwxr-xr-x")
	write(build_dir .. "/build.ninja", {
		"build app: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
	})

	-- build.last is nil (simulating a fresh Neovim restart).
	local build = require("core.levix.cpp.build")
	build.last = nil
	local seen, restore = stub_select(1)
	local ok, err = pcall(context.pick_target, root)
	restore()
	harness.truthy(ok, tostring(err))
	harness.eq(#seen.items, 1, "existing metadata should yield target without prior build in session")
	harness.eq(seen.items[1].name, "app")
	harness.eq(context.get(root).target, "app")

	-- Mismatched CMakeCache.txt (copied from another build dir) must be rejected.
	write(build_dir .. "/CMakeCache.txt", {
		"CMAKE_HOME_DIRECTORY:INTERNAL=" .. root,
		"CMAKE_CACHEFILE_DIR:INTERNAL=" .. root .. "/other-build",
	})
	harness.eq(#context.targets(context.get(root)), 0, "mismatched cache dir must reject targets")

	-- Symlinked target pointing outside build_dir must be excluded.
	write(build_dir .. "/CMakeCache.txt", {
		"CMAKE_HOME_DIRECTORY:INTERNAL=" .. root,
		"CMAKE_CACHEFILE_DIR:INTERNAL=" .. build_dir,
	})
	local outside_bin = root .. "/outside-bin"
	write(outside_bin, { "" })
	vim.fn.setfperm(outside_bin, "rwxr-xr-x")
	vim.uv.fs_symlink(outside_bin, build_dir .. "/escape-link")
	write(build_dir .. "/build.ninja", {
		"build app: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
		"build ../outside-bin: CXX_EXECUTABLE_LINKER__outside_Debug CMakeFiles/out.dir/main.cpp.o",
		"build escape-link: CXX_EXECUTABLE_LINKER__escape_Debug CMakeFiles/esc.dir/main.cpp.o",
	})
	local targets = context.targets(context.get(root))
	harness.eq(#targets, 1, "targets outside build_dir (path or symlink) must be excluded")
	harness.eq(targets[1].name, "app")
end)

harness.test("profile registers ctx commands/keymaps and removes them on teardown", function()
	state.reset()
	local root = fx.cmake_basic(tmpdir("ctx-profile"))
	profiles.setup()
	harness.eq(vim.fn.exists(":LeVIXCppPreset"), 0)
	harness.eq(profiles.activate("cpp-overkill"), true)

	for _, name in ipairs({ "LeVIXCppPreset", "LeVIXCppKind", "LeVIXCppTarget" }) do
		harness.eq(vim.fn.exists(":" .. name), 2, name .. " missing while active")
	end

	local buf = vim.api.nvim_create_buf(true, false)
	vim.api.nvim_buf_set_name(buf, root .. "/main.cpp")
	vim.api.nvim_set_current_buf(buf)
	vim.bo[buf].filetype = "cpp"
	local maps = vim.api.nvim_buf_get_keymap(buf, "n")
	local found = {}
	for _, map in ipairs(maps) do
		if map.desc and map.desc:find("C++ Overkill", 1, true) then
			found[map.rhs] = true
		end
	end
	harness.truthy(found["<Cmd>LeVIXCppPreset<CR>"], "preset keymap missing: " .. vim.inspect(found))
	harness.truthy(found["<Cmd>LeVIXCppKind<CR>"], "kind keymap missing")
	harness.truthy(found["<Cmd>LeVIXCppTarget<CR>"], "target keymap missing")

	profiles.deactivate()
	for _, name in ipairs({ "LeVIXCppPreset", "LeVIXCppKind", "LeVIXCppTarget" }) do
		harness.eq(vim.fn.exists(":" .. name), 0, name .. " survived teardown")
	end
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P3 context and picker tests")
os.exit(ok and 0 or 1)
