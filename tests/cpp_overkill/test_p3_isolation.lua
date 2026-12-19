-- P3-R1 test: build-tree isolation, canonical collision rejection, fallback
-- safety, preflight hooks and final clean revalidation.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p3_isolation.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")
local fx = dofile(helpers .. "/fixtures.lua")

local build = require("core.levix.cpp.build")
local context = require("core.levix.profiles.cpp_overkill.context")
local state = require("core.levix.profiles.cpp_overkill.state")
local tools = require("core.levix.profiles.cpp_overkill.tools")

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

local function mkdir(path)
	vim.fn.mkdir(path, "p")
end

local function symlink(target, link)
	vim.fn.mkdir(vim.fs.dirname(link), "p")
	local ok = vim.uv.fs_symlink(target, link)
	assert(ok, "symlink fixture failed: " .. link .. " -> " .. target)
end

local function write_presets(root, presets, build_presets)
	local payload = { version = 6, configurePresets = presets }
	if build_presets then
		payload.buildPresets = build_presets
	end
	write(root .. "/CMakePresets.json", vim.split(vim.json.encode(payload), "\n", { plain = true }))
end

local function make_root(name, presets)
	local root = tmpdir(name)
	write(root .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.21)",
		"project(iso CXX)",
		"add_executable(app main.cpp)",
	})
	write(root .. "/main.cpp", { "int main() { return 0; }" })
	if presets then
		write_presets(root, presets)
	end
	return root
end

local state_dir = tmpdir("iso-state")
state.path = state_dir .. "/cpp_state.json"

local function reset_all()
	state.reset()
	tools.results = { cmake = { available = true, version = "3.28.0" } }
	context.reset_cache()
end

local function capture(fn)
	local real_notify = vim.notify
	local notes = {}
	vim.notify = function(msg, level)
		notes[#notes + 1] = { msg = msg, level = level }
	end
	local results = { pcall(fn) }
	vim.notify = real_notify
	if not results[1] then
		error(results[2], 0)
	end
	return notes, results[2], results[3]
end

local function notes_text(notes)
	local out = {}
	for _, note in ipairs(notes) do
		out[#out + 1] = tostring(note.msg)
	end
	return table.concat(out, " | ")
end

local function has_note(notes, needle)
	return notes_text(notes):find(needle, 1, true) ~= nil
end

local function do_clean(root, opts)
	local done, value = false, nil
	build.cmake_clean(root, function(ok)
		done = true
		value = ok
	end, opts)
	return done, value
end

harness.test("preset collisions reject equality and nested dirs, allow component siblings", function()
	reset_all()
	local dirs = {
		{ name = "same-a", binaryDir = "${sourceDir}/out/same" },
		{ name = "same-b", binaryDir = "${sourceDir}/out/same" },
		{ name = "parent", binaryDir = "${sourceDir}/out/parent" },
		{ name = "child", binaryDir = "${sourceDir}/out/parent/child" },
		{ name = "sibling", binaryDir = "${sourceDir}/out/sibling" },
		{ name = "prefix-a", binaryDir = "${sourceDir}/out/foo" },
		{ name = "prefix-b", binaryDir = "${sourceDir}/out/foobar" },
	}
	local root = make_root("iso-preset-collide", dirs)
	state.set(root, { kind = "debug", target = "keep" })

	for _, name in ipairs({ "same-a", "same-b", "parent", "child" }) do
		local notes, ret = capture(function()
			return context.set(root, { preset = name })
		end)
		harness.eq(ret, nil, name .. " must be refused")
		harness.truthy(has_note(notes, "overlaps preset"), name .. ": " .. notes_text(notes))
		harness.eq(state.get(root).preset, nil, name .. " must not persist")
		harness.eq(state.get(root).target, "keep", "state preserved after " .. name)
	end

	local expected = {
		sibling = "out/sibling",
		["prefix-a"] = "out/foo",
		["prefix-b"] = "out/foobar",
	}
	for _, name in ipairs({ "sibling", "prefix-a", "prefix-b" }) do
		local notes, ret = capture(function()
			return context.set(root, { preset = name })
		end)
		harness.truthy(ret ~= nil, name .. " must be accepted: " .. notes_text(notes))
		harness.eq(ret.preset, name)
		harness.eq(ret.build_dir, root .. "/" .. expected[name])
		harness.eq(ret.preset_dir, true)
	end
end)

harness.test("preset collisions reject kind equality and descendants, allow component siblings", function()
	reset_all()
	local root = make_root("iso-preset-kind", {
		{ name = "eq-debug", binaryDir = "${sourceDir}/build" },
		{ name = "eq-release", binaryDir = "${sourceDir}/build-release" },
		{ name = "child-asan", binaryDir = "${sourceDir}/build-asan/child" },
		{ name = "prefix-kind", binaryDir = "${sourceDir}/build-asanx" },
	})
	state.set(root, { kind = "debug", target = "keep" })

	for _, name in ipairs({ "eq-debug", "eq-release", "child-asan" }) do
		local notes, ret = capture(function()
			return context.set(root, { preset = name })
		end)
		harness.eq(ret, nil, name .. " must be refused")
		harness.truthy(has_note(notes, "overlaps build kind"), name .. ": " .. notes_text(notes))
		harness.eq(state.get(root).preset, nil, name .. " must not persist")
		harness.eq(state.get(root).target, "keep")
	end

	local notes, ret = capture(function()
		return context.set(root, { preset = "prefix-kind" })
	end)
	harness.truthy(ret ~= nil, "component sibling of build-asan must be accepted: " .. notes_text(notes))
	harness.eq(ret.preset, "prefix-kind")
	harness.eq(ret.build_dir, root .. "/build-asanx")
end)

harness.test("overlap validation runs before CMake minimum-version probed verification", function()
	reset_all()
	local root = make_root("iso-order", {
		{ name = "blocked", binaryDir = "${sourceDir}/build" },
	})
	tools.results = nil
	context.reset_cache()
	local real_probe = tools.probe
	local probe_calls = 0
	tools.probe = function()
		probe_calls = probe_calls + 1
	end
	local notes, ret = capture(function()
		return context.set(root, { preset = "blocked" })
	end)
	tools.probe = real_probe
	harness.eq(ret, nil, "overlap must refuse immediately, not defer")
	harness.eq(probe_calls, 0, "overlap check must precede async CMake version probe")
	harness.truthy(has_note(notes, "overlaps build kind"), notes_text(notes))
	harness.eq(state.get(root).preset, nil)
end)

harness.test("M.set refuses invalid preset and kind once, preserving persisted state", function()
	reset_all()
	local root = make_root("iso-set-preserve", {
		{ name = "valid", binaryDir = "${sourceDir}/out/valid" },
		{ name = "bad", binaryDir = "${sourceDir}/build" },
	})
	state.set(root, { preset = "valid", kind = "asan", target = "app" })
	mkdir(root .. "/build")
	symlink(root .. "/build", root .. "/build-coverage")

	local notes, ret = capture(function()
		return context.set(root, { preset = "bad" })
	end)
	harness.eq(ret, nil)
	harness.eq(#notes, 1, "invalid preset set must notify once: " .. notes_text(notes))
	harness.truthy(has_note(notes, "overlaps build kind"), notes_text(notes))
	local kept = state.get(root)
	harness.eq(kept.preset, "valid")
	harness.eq(kept.kind, "asan")
	harness.eq(kept.target, "app")

	notes, ret = capture(function()
		return context.set(root, { kind = "coverage" })
	end)
	harness.eq(ret, nil)
	harness.eq(#notes, 1, "invalid kind set must notify once: " .. notes_text(notes))
	harness.truthy(has_note(notes, "overlaps build kind"), notes_text(notes))
	kept = state.get(root)
	harness.eq(kept.preset, "valid")
	harness.eq(kept.kind, "asan")
	harness.eq(kept.target, "app")
end)

harness.test("preset canonicalization rejects escapes, aliases, dangling links and unsafe roots", function()
	reset_all()
	local outside = tmpdir("iso-outside")
	mkdir(outside .. "/existing")
	local root = make_root("iso-canon", {
		{ name = "escape-existing", binaryDir = "${sourceDir}/out-link" },
		{ name = "escape-missing", binaryDir = "${sourceDir}/escape-link/new/sub" },
		{ name = "alias-kind", binaryDir = "${sourceDir}/alias-asan" },
		{ name = "dangling", binaryDir = "${sourceDir}/dangling/build" },
		{ name = "file-parent", binaryDir = "${sourceDir}/notdir/sub" },
		{ name = "valid", binaryDir = "${sourceDir}/preset-valid" },
	})
	symlink(outside .. "/existing", root .. "/out-link")
	symlink(outside .. "/existing", root .. "/escape-link")
	mkdir(root .. "/build-asan")
	symlink(root .. "/build-asan", root .. "/alias-asan")
	symlink(root .. "/missing-target", root .. "/dangling")
	write(root .. "/notdir", { "not a directory" })

	for _, name in ipairs({ "escape-existing", "escape-missing", "alias-kind", "dangling", "file-parent" }) do
		local notes, ret = capture(function()
			return context.set(root, { preset = name })
		end)
		harness.eq(ret, nil, name .. " must be refused")
		harness.truthy(#notes >= 1, name .. " must notify a reason")
		harness.eq(state.get(root).preset, nil, name .. " must not persist")
	end

	local notes, ret = capture(function()
		return context.set(root, { preset = "valid" })
	end)
	harness.truthy(ret ~= nil, "valid preset next to broken peers must still resolve: " .. notes_text(notes))
	harness.eq(ret.build_dir, root .. "/preset-valid")

	local parent = tmpdir("iso-badroot")
	local bad_root = parent .. "/project"
	symlink(parent .. "/missing-target", bad_root)
	notes, ret = capture(function()
		return context.set(bad_root, { kind = "debug" })
	end)
	harness.eq(ret, nil, "dangling project root must be refused")
	harness.truthy(has_note(notes, "project root cannot be canonicalized"), notes_text(notes))
	harness.eq(state.load().projects[vim.fs.normalize(bad_root)], nil, "bad root must not persist state")
end)

harness.test("symlinked project root canonicalizes consistently for kind and preset", function()
	reset_all()
	local real_root = make_root("iso-real-root", {
		{ name = "ok", binaryDir = "${sourceDir}/out/ok" },
	})
	local link_parent = tmpdir("iso-root-link")
	local linked = link_parent .. "/project"
	symlink(real_root, linked)

	local notes, preset_ctx = capture(function()
		return context.set(linked, { preset = "ok" })
	end)
	harness.truthy(preset_ctx ~= nil, "symlinked root preset must resolve: " .. notes_text(notes))
	harness.eq(preset_ctx.preset, "ok")

	notes, kind_ctx = capture(function()
		return context.set(linked, { kind = "release" })
	end)
	harness.truthy(kind_ctx ~= nil, "symlinked root kind must resolve: " .. notes_text(notes))
	harness.eq(kind_ctx.kind, "release")
	harness.eq(kind_ctx.build_dir, vim.fs.normalize(linked .. "/build-release"))
end)

harness.test("kind validation rejects equality, nested overlaps and dangling links without stale cache", function()
	reset_all()
	local root = make_root("iso-kind-collide")
	mkdir(root .. "/build")

	local notes, ctx = capture(function()
		return context.set(root, { kind = "asan" })
	end)
	harness.truthy(ctx ~= nil, "initial asan kind must be accepted: " .. notes_text(notes))
	harness.eq(state.get(root).kind, "asan")

	-- Validation must recompute kind dirs, not reuse an earlier valid snapshot.
	symlink(root .. "/build", root .. "/build-asan")
	notes, ctx = capture(function()
		return context.set(root, { kind = "asan" })
	end)
	harness.eq(ctx, nil, "new kind collision must be refused")
	harness.truthy(has_note(notes, "overlaps build kind"), notes_text(notes))
	harness.eq(state.get(root).kind, "asan", "refusal preserves state")

	-- Equality between two non-candidate kind dirs still rejects candidates touching either.
	local root2 = make_root("iso-kind-equality")
	mkdir(root2 .. "/build")
	symlink(root2 .. "/build", root2 .. "/build-release")
	for _, name in ipairs({ "release", "debug" }) do
		local n, ret = capture(function()
			return context.set(root2, { kind = name })
		end)
		harness.eq(ret, nil, name .. " overlaps equal kind dirs")
		harness.truthy(has_note(n, "overlaps build kind"), notes_text(n))
	end

	-- Ancestor/descendant relation between kind dirs rejects both directions.
	local root3 = make_root("iso-kind-nested")
	mkdir(root3 .. "/build/sub")
	symlink(root3 .. "/build/sub", root3 .. "/build-asan")
	for _, name in ipairs({ "asan", "debug" }) do
		local n, ret = capture(function()
			return context.set(root3, { kind = name })
		end)
		harness.eq(ret, nil, name .. " overlaps nested kind dir")
		harness.truthy(has_note(n, "overlaps build kind"), notes_text(n))
	end

	-- Dangling kind symlink is an uncanonicalizable overlap check, fail closed.
	local root4 = make_root("iso-kind-dangling")
	symlink(root4 .. "/missing-kind-target", root4 .. "/build-coverage")
	local n, ret = capture(function()
		return context.set(root4, { kind = "coverage" })
	end)
	harness.eq(ret, nil, "dangling kind dir must be refused")
	harness.truthy(has_note(n, "cannot be canonicalized"), notes_text(n))
end)

harness.test("persisted unknown/invalid kind falls back to validated debug or turns invalid", function()
	reset_all()
	local root = make_root("iso-fallback-kind")
	state.set(root, { kind = "bogus", target = "app" })
	local notes, ctx = capture(function()
		return context.get(root)
	end)
	harness.eq(ctx.kind, "debug", "unknown persisted kind falls back to debug")
	harness.eq(ctx.build_dir, root .. "/build")
	harness.eq(ctx.target, "app")
	harness.eq(ctx.invalid, false)
	harness.truthy(tostring(ctx.kind_error):find("unknown build kind", 1, true) ~= nil, tostring(ctx.kind_error))
	harness.truthy(has_note(notes, "unknown build kind"), notes_text(notes))

	-- Requested invalid kind falls back to debug when debug itself is isolated.
	local root2 = make_root("iso-fallback-valid")
	mkdir(root2 .. "/build-release")
	symlink(root2 .. "/build-release", root2 .. "/build-tsan")
	state.set(root2, { kind = "tsan", target = "kept" })
	notes, ctx = capture(function()
		return context.get(root2)
	end)
	harness.eq(ctx.kind, "debug", "invalid persisted kind falls back to validated debug")
	harness.eq(ctx.build_dir, root2 .. "/build")
	harness.eq(ctx.invalid, false)
	harness.eq(ctx.invalid_reason, nil)
	harness.eq(ctx.target, "kept")
	harness.truthy(tostring(ctx.kind_error):find("overlaps build kind", 1, true) ~= nil, tostring(ctx.kind_error))
	harness.truthy(has_note(notes, "overlaps build kind"), notes_text(notes))

	-- If debug also overlaps another kind, the context is invalid; another kind is never substituted.
	local root3 = make_root("iso-fallback-invalid")
	mkdir(root3 .. "/build")
	symlink(root3 .. "/build", root3 .. "/build-release")
	state.set(root3, { kind = "release", target = "x" })
	notes, ctx = capture(function()
		return context.get(root3)
	end)
	harness.eq(ctx.invalid, true, "fallback debug collision must invalidate the context")
	harness.eq(ctx.kind, "debug", "must not substitute a third kind")
	harness.eq(ctx.build_dir, root3 .. "/build")
	harness.eq(ctx.cache_variables, nil)
	harness.truthy(tostring(ctx.invalid_reason):find("fallback build kind debug", 1, true) ~= nil, tostring(ctx.invalid_reason))
	harness.truthy(tostring(ctx.kind_error):find("is not isolated", 1, true) ~= nil, tostring(ctx.kind_error))

	local opts = context.resolve({ kind = "cmake", root = root3, build_dir = root3 .. "/build" })
	harness.truthy(type(opts.validate_build_dir) == "function")
	local ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "invalid context preflight must fail")
	harness.truthy(tostring(err):find("fallback build kind debug", 1, true) ~= nil, tostring(err))
	harness.eq(#context.targets(ctx), 0, "invalid context has no targets")
end)

harness.test("invalid persisted preset falls back to the validated kind context", function()
	reset_all()
	local root = make_root("iso-fallback-preset", {
		{ name = "bad", binaryDir = "${sourceDir}/build" },
	})
	state.set(root, { preset = "bad", kind = "release", target = "keep" })
	local notes, ctx = capture(function()
		return context.get(root)
	end)
	harness.eq(ctx.preset, nil, "invalid persisted preset must not activate")
	harness.eq(ctx.preset_dir, false)
	harness.eq(ctx.build_preset, nil)
	harness.eq(ctx.kind, "release")
	harness.eq(ctx.build_dir, root .. "/build-release")
	harness.eq(ctx.target, "keep")
	harness.eq(ctx.invalid, false)
	harness.truthy(tostring(ctx.preset_error):find("overlaps build kind", 1, true) ~= nil, tostring(ctx.preset_error))
	harness.truthy(has_note(notes, "overlaps build kind"), notes_text(notes))
	harness.eq(state.get(root).preset, "bad", "resolution never rewrites persisted state")
end)

harness.test("profile-mediated configure, build, clean refuse invalid context before spawn/delete", function()
	reset_all()
	local root = make_root("iso-invalid-ops")
	mkdir(root .. "/build")
	symlink(root .. "/build", root .. "/build-release")
	state.set(root, { kind = "release" })
	local ctx = context.get(root)
	harness.eq(ctx.invalid, true)
	local opts = context.resolve({ kind = "cmake", root = root, build_dir = root .. "/build" })
	opts.silent_success = true
	opts.force = true
	opts.preset_dir = opts.preset_dir
	opts.validate_build_dir = opts.validate_build_dir

	write(root .. "/build/CMakeCache.txt", { "# cache" })
	write(root .. "/build/compile_commands.json", { "[]" })
	write(root .. "/build/marker.txt", { "keep" })

	local notes, done, val = capture(function()
		local d, v = false, nil
		build.cmake_configure(root, function(ok)
			d = true
			v = ok
		end, opts)
		return d, v
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.truthy(has_note(notes, "refusing to configure"), notes_text(notes))
	harness.eq(vim.fn.filereadable(root .. "/build/marker.txt"), 1)
	harness.eq(build.building, false)

	notes, done, val = capture(function()
		local d, v = false, nil
		build.cmake_build(root, function(ok)
			d = true
			v = ok
		end, opts)
		return d, v
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.truthy(has_note(notes, "refusing to build"), notes_text(notes))
	harness.eq(vim.fn.filereadable(root .. "/build/marker.txt"), 1)
	harness.eq(build.building, false)

	notes, done, val = capture(function()
		return do_clean(root, {
			force = true,
			build_dir = root .. "/build",
			preset_dir = opts.preset_dir,
			validate_build_dir = opts.validate_build_dir,
		})
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.truthy(has_note(notes, "refusing to clean"), notes_text(notes))
	harness.eq(vim.fn.isdirectory(root .. "/build"), 1)
	harness.eq(vim.fn.filereadable(root .. "/build/marker.txt"), 1)
	harness.eq(build.building, false)

	-- Direct low-level clean without the profile hook remains outside the
	-- collision registry and keeps legacy independent safety behavior.
	notes, done, val = capture(function()
		return do_clean(root, { force = true, build_dir = root .. "/build" })
	end)
	harness.eq(done, true)
	harness.eq(val, true, "legacy direct clean must still work: " .. notes_text(notes))
	harness.eq(vim.fn.isdirectory(root .. "/build"), 0)
end)

harness.test("pick_target warns and offers nothing for an invalid context", function()
	reset_all()
	local root = make_root("iso-pick-invalid")
	mkdir(root .. "/build")
	symlink(root .. "/build", root .. "/build-release")
	state.set(root, { kind = "release" })

	local real_select = vim.ui.select
	local select_calls = 0
	vim.ui.select = function()
		select_calls = select_calls + 1
	end
	local notes = capture(function()
		context.pick_target(root)
	end)
	vim.ui.select = real_select
	harness.eq(select_calls, 0, "invalid context must not open target picker")
	harness.truthy(has_note(notes, "is not isolated"), notes_text(notes))
end)

harness.test("preflight callback fails configure and build without spawning or holding lock", function()
	reset_all()
	if vim.fn.executable("cmake") ~= 1 then
		harness.skip("cmake not installed")
		return
	end
	local root = fx.cmake_basic(tmpdir("iso-preflight-configure"))
	local calls = {}
	local blocked_dir = root .. "/build-blocked"
	local notes, done, val = capture(function()
		local d, v = false, nil
		build.cmake_configure(root, function(ok)
			d = true
			v = ok
		end, {
			build_dir = blocked_dir,
			silent_success = true,
			validate_build_dir = function(dir, phase)
				calls[#calls + 1] = { dir = dir, phase = phase }
				return false, "blocked configure preflight"
			end,
		})
		return d, v
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.eq(#calls, 1)
	harness.eq(calls[1].dir, vim.fs.normalize(blocked_dir))
	harness.eq(calls[1].phase, "configure")
	harness.eq(vim.fn.isdirectory(blocked_dir), 0, "failed preflight must not create build dir")
	harness.eq(build.building, false)
	harness.truthy(has_note(notes, "refusing to configure"), notes_text(notes))
	harness.truthy(has_note(notes, "blocked configure preflight"), notes_text(notes))

	-- A throwing hook fails closed too.
	local thrown_root = fx.cmake_basic(tmpdir("iso-preflight-throw"))
	local thrown_dir = thrown_root .. "/build-throw"
	notes, done, val = capture(function()
		local d, v = false, nil
		build.cmake_configure(thrown_root, function(ok)
			d = true
			v = ok
		end, {
			build_dir = thrown_dir,
			silent_success = true,
			validate_build_dir = function()
				error("hook exploded")
			end,
		})
		return d, v
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.truthy(has_note(notes, "hook exploded"), notes_text(notes))
	harness.eq(vim.fn.isdirectory(thrown_dir), 0)
	harness.eq(build.building, false)

	-- Build with a ready cache revalidates immediately before `cmake --build`.
	local build_root = fx.cmake_basic(tmpdir("iso-preflight-build"))
	mkdir(build_root .. "/build")
	write(build_root .. "/build/CMakeCache.txt", { "# cache" })
	write(build_root .. "/build/compile_commands.json", { "[]" })
	write(build_root .. "/build/marker.txt", { "keep" })
	local build_calls = {}
	notes, done, val = capture(function()
		local d, v = false, nil
		build.cmake_build(build_root, function(ok)
			d = true
			v = ok
		end, {
			build_dir = build_root .. "/build",
			silent_success = true,
			validate_build_dir = function(dir, phase)
				build_calls[#build_calls + 1] = { dir = dir, phase = phase }
				return false, "blocked build preflight"
			end,
		})
		return d, v
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.eq(#build_calls, 1)
	harness.eq(build_calls[1].dir, vim.fs.normalize(build_root .. "/build"))
	harness.eq(build_calls[1].phase, "build")
	harness.eq(vim.fn.filereadable(build_root .. "/build/marker.txt"), 1)
	harness.eq(build.building, false)
	harness.truthy(has_note(notes, "refusing to build"), notes_text(notes))
	harness.truthy(has_note(notes, "blocked build preflight"), notes_text(notes))
end)

harness.test("cmake_build forwards preflight to internal configure and rechecks before build", function()
	reset_all()
	if vim.fn.executable("cmake") ~= 1 then
		harness.skip("cmake not installed")
		return
	end
	local root = fx.cmake_basic(tmpdir("iso-preflight-two-phase"))
	local real_configure = build.cmake_configure
	local phases = {}
	local forwarded = false
	build.cmake_configure = function(r, cb, opts)
		forwarded = type(opts.validate_build_dir) == "function"
		if forwarded then
			local ok, err = opts.validate_build_dir(opts.build_dir, "configure")
			phases[#phases + 1] = "configure:" .. tostring(ok) .. ":" .. tostring(err)
			cb(ok)
		else
			cb(true)
		end
	end
	local notes, done, val = capture(function()
		local d, v = false, nil
		build.cmake_build(root, function(ok)
			d = true
			v = ok
		end, {
			silent_success = true,
			validate_build_dir = function(_, phase)
				phases[#phases + 1] = phase
				if phase == "configure" then
					return true, nil
				end
				return false, "blocked after configure"
			end,
		})
		return d, v
	end)
	build.cmake_configure = real_configure
	harness.truthy(forwarded, "validate_build_dir must be forwarded to internal configure")
	harness.eq(done, true)
	harness.eq(val, false)
	harness.eq(table.concat(phases, ","), "configure,configure:true:nil,build")
	harness.eq(build.building, false)
	harness.truthy(has_note(notes, "blocked after configure"), notes_text(notes))
	harness.eq(vim.fn.isdirectory(root .. "/build"), 0, "blocked build preflight must not leave build dir")
end)

harness.test("preset preflight re-reads presets and rejects changes or stale build_dir", function()
	reset_all()
	local root = fx.cmake_presets(tmpdir("iso-preset-preflight"))
	local notes, set_ctx = capture(function()
		return context.set(root, { preset = "debug" })
	end)
	harness.truthy(set_ctx ~= nil, notes_text(notes))
	local opts = context.resolve({ kind = "cmake", root = root, build_dir = root .. "/build" })
	harness.eq(opts.build_dir, root .. "/preset-debug")

	local ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, true, tostring(err))
	ok, err = opts.validate_build_dir(root .. "/build", "configure")
	harness.eq(ok, false, "stale build_dir argument must fail")
	harness.truthy(tostring(err):find("no longer matches", 1, true) ~= nil, tostring(err))

	write_presets(root, {
		{ name = "debug", binaryDir = "${sourceDir}/moved-${presetName}" },
	})
	ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "changed binaryDir must fail")
	harness.truthy(tostring(err):find("changed from", 1, true) ~= nil, tostring(err))

	write_presets(root, {
		{ name = "release", binaryDir = "${sourceDir}/preset-release" },
	})
	ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "removed preset must fail")
	harness.truthy(tostring(err):find("no longer exists", 1, true) ~= nil, tostring(err))

	write_presets(root, {
		{ name = "debug", binaryDir = "${sourceDir}/preset-debug/${unknownMacro}" },
	})
	ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "unresolved preset must fail")
	harness.truthy(tostring(err):find("unresolved macros", 1, true) ~= nil, tostring(err))

	write_presets(root, {
		{ name = "debug", binaryDir = "${sourceDir}/build" },
	})
	ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "newly colliding preset must fail")
	harness.truthy(tostring(err):find("overlaps build kind", 1, true) ~= nil, tostring(err))

	-- Profile-mediated configure with the stale options refuses before spawn.
	local stale_root = fx.cmake_presets(tmpdir("iso-preset-stale-op"))
	context.set(stale_root, { preset = "debug" })
	local stale_opts = context.resolve({ kind = "cmake", root = stale_root, build_dir = stale_root .. "/build" })
	stale_opts.silent_success = true
	write_presets(stale_root, {
		{ name = "debug", binaryDir = "${sourceDir}/moved-${presetName}" },
	})
	local run_notes, done, val = capture(function()
		local d, v = false, nil
		build.cmake_configure(stale_root, function(ok)
			d = true
			v = ok
		end, stale_opts)
		return d, v
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.truthy(has_note(run_notes, "refusing to configure"), notes_text(run_notes))
	harness.truthy(has_note(run_notes, "changed from"), notes_text(run_notes))
	harness.eq(vim.fn.isdirectory(stale_root .. "/moved-debug"), 0)
	harness.eq(vim.fn.isdirectory(stale_root .. "/preset-debug"), 0)
	harness.eq(build.building, false)
end)

harness.test("preset preflight rejects changed or removed build presets", function()
	reset_all()
	local root = make_root("iso-build-preset-preflight", {
		{ name = "debug", binaryDir = "${sourceDir}/preset-debug" },
		{ name = "other", binaryDir = "${sourceDir}/preset-other" },
	})
	write_presets(
		root,
		{
			{ name = "debug", binaryDir = "${sourceDir}/preset-debug" },
			{ name = "other", binaryDir = "${sourceDir}/preset-other" },
		},
		{ { name = "bdbg", configurePreset = "debug" } }
	)
	local notes, set_ctx = capture(function()
		return context.set(root, { preset = "debug" })
	end)
	harness.truthy(set_ctx ~= nil, notes_text(notes))
	local opts = context.resolve({ kind = "cmake", root = root, build_dir = root .. "/build" })
	harness.eq(opts.build_preset, "bdbg")
	local ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, true, tostring(err))

	write_presets(
		root,
		{
			{ name = "debug", binaryDir = "${sourceDir}/preset-debug" },
			{ name = "other", binaryDir = "${sourceDir}/preset-other" },
		},
		{ { name = "bdbg", configurePreset = "other" } }
	)
	ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "retargeted build preset must fail")
	harness.truthy(tostring(err):find("no longer targets configure preset debug", 1, true) ~= nil, tostring(err))

	write_presets(root, {
		{ name = "debug", binaryDir = "${sourceDir}/preset-debug" },
		{ name = "other", binaryDir = "${sourceDir}/preset-other" },
	})
	ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "removed build preset must fail")
	harness.truthy(tostring(err):find("build preset bdbg no longer exists", 1, true) ~= nil, tostring(err))

	write_presets(
		root,
		{
			{ name = "debug", binaryDir = "${sourceDir}/preset-debug" },
			{ name = "other", binaryDir = "${sourceDir}/preset-other" },
		},
		{ { name = "bdbg", configurePreset = "debug", binaryDir = "${sourceDir}/x/${unknownMacro}" } }
	)
	ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "unresolved build preset must fail")
	harness.truthy(tostring(err):find("build preset bdbg has unresolved macros", 1, true) ~= nil, tostring(err))
end)

harness.test("preset preflight catches symlink retargeting of its resolved binaryDir", function()
	reset_all()
	local root = make_root("iso-preset-symlink", {
		{ name = "linked", binaryDir = "${sourceDir}/preset-link" },
	})
	mkdir(root .. "/real-a")
	mkdir(root .. "/real-b")
	symlink(root .. "/real-a", root .. "/preset-link")
	local notes, set_ctx = capture(function()
		return context.set(root, { preset = "linked" })
	end)
	harness.truthy(set_ctx ~= nil, notes_text(notes))
	local opts = context.resolve({ kind = "cmake", root = root, build_dir = root .. "/build" })
	local ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, true, tostring(err))

	vim.fn.delete(root .. "/preset-link")
	symlink(root .. "/real-b", root .. "/preset-link")
	ok, err = opts.validate_build_dir(opts.build_dir, "configure")
	harness.eq(ok, false, "retargeted symlink must fail instead of switching dirs")
	harness.truthy(tostring(err):find("changed from", 1, true) ~= nil, tostring(err))
end)

harness.test("kind preflight recomputes canonical dirs and rejects overlap or changed target", function()
	reset_all()
	local root = fx.cmake_basic(tmpdir("iso-kind-preflight"))
	local notes, set_ctx = capture(function()
		return context.set(root, { kind = "asan" })
	end)
	harness.truthy(set_ctx ~= nil, notes_text(notes))
	local opts = context.resolve({ kind = "cmake", root = root, build_dir = root .. "/build" })
	harness.eq(opts.build_dir, root .. "/build-asan")

	local ok, err = opts.validate_build_dir(opts.build_dir, "build")
	harness.eq(ok, true, tostring(err))
	ok, err = opts.validate_build_dir(root .. "/build", "build")
	harness.eq(ok, false, "wrong build dir must fail")
	harness.truthy(tostring(err):find("no longer matches", 1, true) ~= nil, tostring(err))

	-- Retargeting the kind dir to a valid, non-overlapping directory still fails
	-- because the resolved directory changed from the resolve() snapshot.
	mkdir(root .. "/real-target")
	symlink(root .. "/real-target", root .. "/build-asan")
	ok, err = opts.validate_build_dir(opts.build_dir, "build")
	harness.eq(ok, false, "retargeted kind dir must fail")
	harness.truthy(tostring(err):find("changed from", 1, true) ~= nil, tostring(err))

	-- Retargeting to a colliding kind dir is rejected by the overlap recheck.
	local root2 = fx.cmake_basic(tmpdir("iso-kind-preflight-overlap"))
	context.set(root2, { kind = "asan" })
	local opts2 = context.resolve({ kind = "cmake", root = root2, build_dir = root2 .. "/build" })
	mkdir(root2 .. "/build")
	symlink(root2 .. "/build", root2 .. "/build-asan")
	ok, err = opts2.validate_build_dir(opts2.build_dir, "build")
	harness.eq(ok, false)
	harness.truthy(tostring(err):find("overlaps build kind", 1, true) ~= nil, tostring(err))
end)

harness.test("clean revalidates profile preflight callback immediately before delete", function()
	reset_all()
	local root = make_root("iso-clean-callback", {
		{ name = "unused", binaryDir = "${sourceDir}/out/unused" },
	})
	mkdir(root .. "/build")
	write(root .. "/build/CMakeCache.txt", { "# cache" })
	write(root .. "/build/junk.txt", { "keep" })
	local calls = {}
	local notes, done, val = capture(function()
		return do_clean(root, {
			force = true,
			build_dir = root .. "/build",
			validate_build_dir = function(dir, phase)
				calls[#calls + 1] = { dir = dir, phase = phase }
				if #calls == 2 then
					return false, "late context collision"
				end
				return true, nil
			end,
		})
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.eq(#calls, 2, "preflight must run before confirm and again before delete")
	harness.eq(calls[1].phase, "clean")
	harness.eq(calls[2].phase, "clean")
	harness.eq(calls[1].dir, vim.fs.normalize(root .. "/build"))
	harness.truthy(has_note(notes, "late context collision"), notes_text(notes))
	harness.truthy(has_note(notes, "refusing to clean"), notes_text(notes))
	harness.eq(vim.fn.isdirectory(root .. "/build"), 1, "failed final preflight must abort delete")
	harness.eq(vim.fn.filereadable(root .. "/build/junk.txt"), 1)
	harness.eq(build.building, false, "aborted clean must release lock")

	-- First-call preflight failure also aborts without deleting.
	local root2 = make_root("iso-clean-preflight-first")
	mkdir(root2 .. "/build")
	write(root2 .. "/build/CMakeCache.txt", { "# cache" })
	local calls2 = 0
	local notes2, done2, val2 = capture(function()
		return do_clean(root2, {
			force = true,
			build_dir = root2 .. "/build",
			validate_build_dir = function()
				calls2 = calls2 + 1
				return false, "initial preflight failure"
			end,
		})
	end)
	harness.eq(done2, true)
	harness.eq(val2, false)
	harness.eq(calls2, 1)
	harness.truthy(has_note(notes2, "initial preflight failure"), notes_text(notes2))
	harness.eq(vim.fn.isdirectory(root2 .. "/build"), 1)
	harness.eq(build.building, false)
end)

harness.test("clean final revalidation recomputes independent cache, containment, root and kind checks", function()
	reset_all()
	-- Cache removed after the first validation.
	local root = make_root("iso-clean-cache")
	mkdir(root .. "/build")
	write(root .. "/build/CMakeCache.txt", { "# cache" })
	write(root .. "/build/junk.txt", { "keep" })
	local calls = 0
	local notes, done, val = capture(function()
		return do_clean(root, {
			force = true,
			build_dir = root .. "/build",
			validate_build_dir = function()
				calls = calls + 1
				if calls == 1 then
					vim.fn.delete(root .. "/build/CMakeCache.txt")
				end
				return true, nil
			end,
		})
	end)
	harness.eq(done, true)
	harness.eq(val, false)
	harness.eq(calls, 2)
	harness.truthy(has_note(notes, "refusing to clean"), notes_text(notes))
	harness.eq(vim.fn.isdirectory(root .. "/build"), 1, "missing late cache aborts delete")
	harness.eq(vim.fn.filereadable(root .. "/build/junk.txt"), 1)

	-- Symlink swapped to escape the project root after confirmation.
	local root2 = make_root("iso-clean-escape")
	local outside = tmpdir("iso-clean-outside")
	write(outside .. "/CMakeCache.txt", { "# outside" })
	write(outside .. "/outside.txt", { "survive" })
	mkdir(root2 .. "/build")
	write(root2 .. "/build/CMakeCache.txt", { "# cache" })
	write(root2 .. "/build/junk.txt", { "keep" })
	local calls2 = 0
	local notes2, done2, val2 = capture(function()
		return do_clean(root2, {
			force = true,
			build_dir = root2 .. "/build",
			validate_build_dir = function()
				calls2 = calls2 + 1
				if calls2 == 1 then
					vim.fn.delete(root2 .. "/build", "rf")
					symlink(outside, root2 .. "/build")
				end
				return true, nil
			end,
		})
	end)
	harness.eq(done2, true)
	harness.eq(val2, false)
	harness.eq(calls2, 2)
	harness.truthy(has_note(notes2, "refusing to clean"), notes_text(notes2))
	harness.eq(vim.fn.filereadable(outside .. "/outside.txt"), 1, "outside target must survive symlink swap")
	harness.eq(build.building, false)

	-- Project root loses CMakeLists.txt after confirmation.
	local root3 = make_root("iso-clean-root")
	mkdir(root3 .. "/build")
	write(root3 .. "/build/CMakeCache.txt", { "# cache" })
	write(root3 .. "/build/junk.txt", { "keep" })
	local calls3 = 0
	local notes3, done3, val3 = capture(function()
		return do_clean(root3, {
			force = true,
			build_dir = root3 .. "/build",
			validate_build_dir = function()
				calls3 = calls3 + 1
				if calls3 == 1 then
					vim.fn.delete(root3 .. "/CMakeLists.txt")
				end
				return true, nil
			end,
		})
	end)
	harness.eq(done3, true)
	harness.eq(val3, false)
	harness.truthy(has_note(notes3, "refusing to clean"), notes_text(notes3))
	harness.eq(vim.fn.filereadable(root3 .. "/build/junk.txt"), 1, "root validation failure aborts delete")

	-- Contained directory swapped to a nested path fails the direct-kind rule.
	local root4 = make_root("iso-clean-direct-kind")
	mkdir(root4 .. "/build")
	write(root4 .. "/build/CMakeCache.txt", { "# cache" })
	write(root4 .. "/build/junk.txt", { "keep" })
	local nested = root4 .. "/nested/build"
	mkdir(nested)
	write(nested .. "/CMakeCache.txt", { "# cache" })
	write(nested .. "/nested.txt", { "survive" })
	local calls4 = 0
	local notes4, done4, val4 = capture(function()
		return do_clean(root4, {
			force = true,
			build_dir = root4 .. "/build",
			validate_build_dir = function()
				calls4 = calls4 + 1
				if calls4 == 1 then
					vim.fn.delete(root4 .. "/build", "rf")
					symlink(nested, root4 .. "/build")
				end
				return true, nil
			end,
		})
	end)
	harness.eq(done4, true)
	harness.eq(val4, false)
	harness.truthy(has_note(notes4, "refusing to clean"), notes_text(notes4))
	harness.eq(vim.fn.filereadable(nested .. "/nested.txt"), 1, "nested kind dir must survive")
	harness.eq(build.building, false)
end)

harness.test("clean succeeds when both pre-delete revalidations pass", function()
	reset_all()
	local root = make_root("iso-clean-ok")
	mkdir(root .. "/build")
	write(root .. "/build/CMakeCache.txt", { "# cache" })
	write(root .. "/build/junk.txt", { "remove" })
	local calls = 0
	local notes, done, val = capture(function()
		return do_clean(root, {
			force = true,
			build_dir = root .. "/build",
			validate_build_dir = function(dir, phase)
				calls = calls + 1
				harness.eq(dir, vim.fs.normalize(root .. "/build"))
				harness.eq(phase, "clean")
				return true, nil
			end,
		})
	end)
	harness.eq(done, true)
	harness.eq(val, true, notes_text(notes))
	harness.eq(calls, 2)
	harness.eq(vim.fn.isdirectory(root .. "/build"), 0)
	harness.eq(build.building, false)
end)

context.reset_cache()
state.reset()
tools.results = nil

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P3 isolation/preflight tests")
os.exit(ok and 0 or 1)
