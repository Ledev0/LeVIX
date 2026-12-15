-- P3 test: pure CMakePresets.json reader (task 3.1).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p3_presets.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local presets = require("core.levix.profiles.cpp_overkill.presets")

local temp_dirs = {}
local function tmpdir(name)
	local dir = vim.fs.normalize(vim.fn.tempname() .. "-" .. name)
	vim.fn.mkdir(dir, "p")
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

local function write(path, text)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(vim.split(text, "\n", { plain = true }), path)
end

local function write_json(path, value)
	write(path, vim.json.encode(value))
end

local function names(list)
	local out = {}
	for _, preset in ipairs(list or {}) do
		out[#out + 1] = preset.name
	end
	return table.concat(out, ",")
end

local function find(list, name)
	for _, preset in ipairs(list or {}) do
		if preset.name == name then
			return preset
		end
	end
	return nil
end

local function has_error(result, needle)
	for _, err in ipairs(result.errors or {}) do
		if err:find(needle, 1, true) then
			return true
		end
	end
	return false
end

harness.test("reads includes, inheritance, macros, build and test presets", function()
	local root = tmpdir("presets-basic")
	write_json(root .. "/cmake/base.json", {
		version = 6,
		configurePresets = {
			{
				name = "base",
				hidden = true,
				generator = "Ninja",
				binaryDir = "${sourceDir}/build-${presetName}",
				cacheVariables = { CMAKE_CXX_STANDARD = "17" },
			},
		},
	})
	write_json(root .. "/CMakePresets.json", {
		version = 6,
		cmakeMinimumRequired = { major = 3, minor = 21, patch = 0 },
		include = { "cmake/base.json" },
		configurePresets = {
			{ name = "debug", inherits = "base", cacheVariables = { CMAKE_BUILD_TYPE = "Debug" } },
			{ name = "release", inherits = "base", cacheVariables = { CMAKE_BUILD_TYPE = "Release" } },
		},
		buildPresets = { { name = "debug", configurePreset = "debug" } },
		testPresets = { { name = "debug", configurePreset = "debug" } },
	})

	local result = presets.read(root, { host_system = "Linux" })
	harness.eq(#result.errors, 0, "unexpected errors: " .. table.concat(result.errors, "; "))
	harness.eq(result.found, true)
	harness.eq(names(result.configure), "debug,release")
	harness.eq(names(result.build), "debug")
	harness.eq(names(result.test), "debug")
	harness.eq(result.version, 6)
	harness.eq(result.cmake_minimum, "3.25.0", "schema 6 requires CMake 3.25")

	local debug = find(result.configure, "debug")
	harness.eq(debug.binaryDir, root .. "/build-debug")
	harness.eq(debug.generator, "Ninja")
	harness.eq(debug.cacheVariables.CMAKE_CXX_STANDARD, "17", "parent cache variable inherited")
	harness.eq(debug.cacheVariables.CMAKE_BUILD_TYPE, "Debug", "child cache variable")
	harness.eq(debug.hidden, false, "hidden is not inherited")
	harness.eq(result.build[1].configurePreset, "debug")
	harness.eq(find(result.configure, "base"), nil, "hidden presets are not listed")
end)

harness.test("user presets inherit project presets and override fields", function()
	local root = tmpdir("presets-user")
	write_json(root .. "/CMakePresets.json", {
		version = 6,
		configurePresets = {
			{
				name = "debug",
				displayName = "Project Debug",
				binaryDir = "${sourceDir}/build-${presetName}",
				cacheVariables = { CMAKE_BUILD_TYPE = "Debug", SHARED = "yes" },
			},
		},
	})
	write_json(root .. "/CMakeUserPresets.json", {
		version = 6,
		configurePresets = {
			{
				name = "debug-user",
				inherits = "debug",
				cacheVariables = { SHARED = "user", LEVIX_USER = "1" },
			},
		},
	})

	local result = presets.read(root)
	harness.eq(#result.errors, 0, table.concat(result.errors, "; "))
	local user = find(result.configure, "debug-user")
	harness.truthy(user ~= nil, "user preset must be visible: " .. names(result.configure))
	harness.eq(user.binaryDir, root .. "/build-debug-user", "presetName expands for the child")
	harness.eq(user.cacheVariables.CMAKE_BUILD_TYPE, "Debug")
	harness.eq(user.cacheVariables.SHARED, "user", "child overrides parent cache variable")
	harness.eq(user.cacheVariables.LEVIX_USER, "1")
end)

harness.test("condition evaluates the host OS and hides disabled presets", function()
	local root = tmpdir("presets-condition")
	write_json(root .. "/CMakePresets.json", {
		version = 6,
		configurePresets = {
			{
				name = "linux",
				binaryDir = "${sourceDir}/build-${presetName}",
				condition = { type = "equals", lhs = "${hostSystemName}", rhs = "Linux" },
			},
			{
				name = "windows",
				binaryDir = "${sourceDir}/build-${presetName}",
				condition = { type = "equals", lhs = "${hostSystemName}", rhs = "Windows" },
			},
			{
				name = "unix-like",
				binaryDir = "${sourceDir}/build-${presetName}",
				condition = { type = "inList", string = "${hostSystemName}", list = { "Linux", "Darwin" } },
			},
			{
				name = "disabled",
				binaryDir = "${sourceDir}/build-${presetName}",
				condition = false,
			},
		},
	})

	local linux = presets.read(root, { host_system = "Linux" })
	harness.eq(names(linux.configure), "linux,unix-like")
	local mac = presets.read(root, { host_system = "Darwin" })
	harness.eq(names(mac.configure), "unix-like")
end)

harness.test("relative binaryDir resolves against the source dir", function()
	local root = tmpdir("presets-relative")
	write_json(root .. "/CMakePresets.json", {
		version = 6,
		configurePresets = { { name = "dev", binaryDir = "out/${presetName}" } },
	})
	local result = presets.read(root)
	harness.eq(#result.errors, 0, table.concat(result.errors, "; "))
	harness.eq(result.configure[1].binaryDir, root .. "/out/dev")
end)

harness.test("unknown macros are flagged as unresolved, never guessed", function()
	local root = tmpdir("presets-macro")
	write_json(root .. "/CMakePresets.json", {
		version = 6,
		configurePresets = {
			{ name = "future", binaryDir = "${sourceDir}/build-${presetName}-${mysteryMacro}" },
		},
	})
	local result = presets.read(root)
	local preset = find(result.configure, "future")
	harness.truthy(preset ~= nil, "unresolved preset must still be reported")
	harness.eq(preset.unresolved, true)
	harness.truthy(preset.binaryDir:find("${mysteryMacro}", 1, true) ~= nil, "unknown macro must stay literal")
	harness.eq(#result.errors, 0, "unresolved is not a hard parse error")
end)

harness.test("missing parents, cycles and include cycles are reported as errors", function()
	local root = tmpdir("presets-cycles")
	write_json(root .. "/cycle.json", { version = 6, include = { "CMakePresets.json" } })
	write_json(root .. "/CMakePresets.json", {
		version = 6,
		include = { "cycle.json" },
		configurePresets = {
			{ name = "orphan", inherits = "does-not-exist" },
			{ name = "a", inherits = "b" },
			{ name = "b", inherits = "a" },
			{ name = "ok", binaryDir = "${sourceDir}/build-ok" },
		},
	})

	local result = presets.read(root)
	harness.truthy(has_error(result, "does-not-exist"), "missing parent: " .. table.concat(result.errors, "; "))
	harness.truthy(has_error(result, "cycle"), "inheritance cycle: " .. table.concat(result.errors, "; "))
	harness.eq(find(result.configure, "orphan"), nil, "orphan is not usable")
	harness.truthy(find(result.configure, "ok") ~= nil, "healthy presets survive")
end)

harness.test("duplicate names across project and user files are an error", function()
	local root = tmpdir("presets-duplicate")
	write_json(root .. "/CMakePresets.json", {
		version = 6,
		configurePresets = { { name = "debug", binaryDir = "${sourceDir}/build" } },
	})
	write_json(root .. "/CMakeUserPresets.json", {
		version = 6,
		configurePresets = { { name = "debug", binaryDir = "${sourceDir}/other" } },
	})
	local result = presets.read(root)
	harness.truthy(has_error(result, "duplicate"), table.concat(result.errors, "; "))
end)

harness.test("invalid JSON and missing files degrade without raising", function()
	local empty = tmpdir("presets-empty")
	local missing = presets.read(empty)
	harness.eq(missing.found, false)
	harness.eq(#missing.configure, 0)
	harness.eq(#missing.errors, 0)

	local broken = tmpdir("presets-broken")
	write(broken .. "/CMakePresets.json", '{ "version": 6, ')
	local result = presets.read(broken)
	harness.eq(result.found, true)
	harness.eq(#result.configure, 0)
	harness.truthy(#result.errors >= 1, "JSON parse error must be reported")
end)

harness.test("schema versions map to the CMake release that introduced them", function()
	harness.eq(presets.min_cmake(1), "3.19")
	harness.eq(presets.min_cmake(3), "3.21")
	harness.eq(presets.min_cmake(6), "3.25")
	harness.eq(presets.min_cmake(8), "3.28")
	harness.eq(presets.min_cmake(10), "3.31")
	harness.eq(presets.min_cmake(99), nil)

	local root = tmpdir("presets-schema")
	write_json(root .. "/CMakePresets.json", {
		version = 10,
		configurePresets = { { name = "dev", binaryDir = "${sourceDir}/build" } },
	})
	harness.eq(presets.read(root).cmake_minimum, "3.31.0")
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P3 preset reader tests")
os.exit(ok and 0 or 1)
