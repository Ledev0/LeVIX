-- P3 test: hardened clean-dir validation (task 3.0).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p3_clean.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local build = require("core.levix.cpp.build")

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

local function make_project(name)
	local root = tmpdir(name)
	write(root .. "/CMakeLists.txt", { "project(clean_fixture CXX)" })
	return root
end

local function clean(root, opts)
	local done, result = false, nil
	build.cmake_clean(root, function(ok)
		done = true
		result = ok
	end, opts)
	return done, result
end

harness.test("legacy <root>/build is still accepted before it exists", function()
	local root = make_project("legacy")
	harness.eq(build.validate_clean_dir(root, root .. "/build"), true, "legacy build dir")
	harness.eq(build.validate_clean_dir(root, root .. "/buildx"), false, "sibling prefix")
	harness.eq(build.validate_clean_dir(root, root), false, "root itself")
	harness.eq(build.validate_clean_dir(root, "/"), false, "filesystem root")
	harness.eq(build.validate_clean_dir(nil, root .. "/build"), false, "nil root")
end)

harness.test("rejects .. segments that escape the project root", function()
	local root = make_project("dots")
	local outside = tmpdir("dots-outside")
	write(outside .. "/CMakeCache.txt", { "# cache" })
	local escape = root .. "/../" .. vim.fs.basename(outside)

	harness.eq(build.validate_clean_dir(root, escape), false, "lexical .. escape")
	harness.eq(build.validate_clean_dir(root, root .. "/../build"), false, "escaped build dir")
end)

harness.test("rejects a symlinked build dir that resolves outside the root", function()
	local root = make_project("symlink")
	local outside = tmpdir("symlink-outside")
	write(outside .. "/CMakeCache.txt", { "# cache" })
	local link = root .. "/build"
	local ok = vim.uv.fs_symlink(outside, link)
	harness.truthy(ok, "symlink fixture could not be created")
	harness.eq(build.validate_clean_dir(root, link), false, "symlink escape")
end)

harness.test("accepts nested preset dirs with CMakeCache and requires the cache on demand", function()
	local root = make_project("nested")
	local nested = root .. "/out/debug"
	write(nested .. "/CMakeCache.txt", { "# cache" })

	harness.eq(build.validate_clean_dir(root, nested), false, "legacy default stays <root>/build")
	harness.eq(build.validate_clean_dir(root, nested, { allow_nested = true }), true, "nested dir inside root")
	harness.eq(build.validate_clean_dir(root, nested, { require_cache = true }), true, "cache present")
	harness.eq(
		build.validate_clean_dir(root, root .. "/out/empty", { require_cache = true }),
		false,
		"missing cache must be refused"
	)
end)

harness.test("clean removes only the selected kind dir and leaves siblings intact", function()
	local root = make_project("kinds")
	write(root .. "/build/CMakeCache.txt", { "# debug" })
	write(root .. "/build-asan/CMakeCache.txt", { "# asan" })
	write(root .. "/keep.txt", { "keep" })

	local done, ok = clean(root, { force = true, build_dir = root .. "/build-asan" })
	harness.eq(done, true, "clean callback")
	harness.eq(ok, true, "clean result")
	harness.eq(vim.fn.isdirectory(root .. "/build-asan"), 0, "selected dir removed")
	harness.eq(vim.fn.isdirectory(root .. "/build"), 1, "sibling kind dir preserved")
	harness.eq(vim.fn.filereadable(root .. "/keep.txt"), 1, "project file preserved")
end)

harness.test("clean refuses custom dirs unless they belong to a preset", function()
	local root = make_project("custom")
	write(root .. "/custom/CMakeCache.txt", { "# cache" })

	local done, ok = clean(root, { force = true, build_dir = root .. "/custom" })
	harness.eq(done, true)
	harness.eq(ok, false, "custom dir without preset flag must be refused")
	harness.eq(vim.fn.isdirectory(root .. "/custom"), 1, "refused dir preserved")

	done, ok = clean(root, { force = true, build_dir = root .. "/custom", preset_dir = true })
	harness.eq(done, true)
	harness.eq(ok, true, "preset binaryDir is allowed")
	harness.eq(vim.fn.isdirectory(root .. "/custom"), 0, "preset dir removed")
end)

harness.test("clean refuses an outside dir even when it has a cache", function()
	local root = make_project("outside")
	local outside = tmpdir("outside-build")
	write(outside .. "/CMakeCache.txt", { "# cache" })

	local done, ok = clean(root, { force = true, build_dir = outside, preset_dir = true })
	harness.eq(done, true)
	harness.eq(ok, false)
	harness.eq(vim.fn.isdirectory(outside), 1, "outside dir must survive")
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P3 clean validation tests")
os.exit(ok and 0 or 1)
