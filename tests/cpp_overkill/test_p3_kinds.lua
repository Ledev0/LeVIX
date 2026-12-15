-- P3 test: build kinds -> cache variables and dedicated build dirs (task 3.2).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p3_kinds.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local kinds = require("core.levix.profiles.cpp_overkill.kinds")

local function joined(value)
	if type(value) == "string" then
		return value
	end
	return table.concat(value or {}, " ")
end

harness.test("exposes the seven kinds with debug as the default", function()
	harness.eq(table.concat(kinds.order, ","), "debug,release,relwithdebinfo,asan,tsan,msan,coverage")
	harness.eq(kinds.default_kind, "debug")
	for _, name in ipairs(kinds.order) do
		harness.truthy(kinds.get(name) ~= nil, "missing kind " .. name)
	end
	harness.eq(kinds.get("nope"), nil)
end)

harness.test("every kind gets a stable dedicated build dir; debug keeps the legacy path", function()
	local root = "/tmp/levix-kinds"
	harness.eq(kinds.build_dir(root, "debug"), root .. "/build")
	harness.eq(kinds.build_dir(root, "release"), root .. "/build-release")
	harness.eq(kinds.build_dir(root, "relwithdebinfo"), root .. "/build-relwithdebinfo")
	harness.eq(kinds.build_dir(root, "asan"), root .. "/build-asan")
	harness.eq(kinds.build_dir(root, "tsan"), root .. "/build-tsan")
	harness.eq(kinds.build_dir(root, "msan"), root .. "/build-msan")
	harness.eq(kinds.build_dir(root, "coverage"), root .. "/build-coverage")
	harness.eq(kinds.build_dir(root, "nope"), nil)

	harness.eq(kinds.is_build_dir_name("build"), true)
	harness.eq(kinds.is_build_dir_name("build-asan"), true)
	harness.eq(kinds.is_build_dir_name("build-release"), true)
	harness.eq(kinds.is_build_dir_name("custom"), false)
	harness.eq(kinds.is_build_dir_name("buildx"), false)
end)

harness.test("plain kinds set CMAKE_BUILD_TYPE only", function()
	local debug = kinds.cache_variables("debug")
	harness.eq(debug.CMAKE_BUILD_TYPE, "Debug")
	harness.eq(debug.CMAKE_CXX_FLAGS, nil)
	local release = kinds.cache_variables("release")
	harness.eq(release.CMAKE_BUILD_TYPE, "Release")
	local rel = kinds.cache_variables("relwithdebinfo")
	harness.eq(rel.CMAKE_BUILD_TYPE, "RelWithDebInfo")
end)

harness.test("asan adds sanitizer flags to C, C++ and the linker", function()
	local vars = kinds.cache_variables("asan")
	harness.eq(vars.CMAKE_BUILD_TYPE, "Debug")
	harness.truthy(joined(vars.CMAKE_C_FLAGS):find("-fsanitize=address,undefined", 1, true) ~= nil)
	harness.truthy(joined(vars.CMAKE_CXX_FLAGS):find("-fsanitize=address,undefined", 1, true) ~= nil)
	harness.truthy(joined(vars.CMAKE_CXX_FLAGS):find("-fno-omit-frame-pointer", 1, true) ~= nil)
	harness.truthy(joined(vars.CMAKE_EXE_LINKER_FLAGS):find("-fsanitize=address,undefined", 1, true) ~= nil)
end)

harness.test("tsan uses thread sanitizer and cannot be combined with asan", function()
	local vars = kinds.cache_variables("tsan")
	harness.truthy(joined(vars.CMAKE_CXX_FLAGS):find("-fsanitize=thread", 1, true) ~= nil)

	local combo, combo_err = kinds.cache_variables("asan", { also = "tsan" })
	harness.eq(combo, nil)
	harness.truthy(combo_err and combo_err:find("tsan", 1, true) ~= nil, tostring(combo_err))

	local reverse, reverse_err = kinds.cache_variables("tsan", { also = "asan" })
	harness.eq(reverse, nil)
	harness.truthy(reverse_err and reverse_err:find("asan", 1, true) ~= nil, tostring(reverse_err))
end)

harness.test("msan is clang-only and refuses gcc", function()
	local clang, err = kinds.cache_variables("msan", { compiler = "clang" })
	harness.eq(err, nil)
	harness.truthy(joined(clang.CMAKE_CXX_FLAGS):find("-fsanitize=memory", 1, true) ~= nil)
	harness.truthy(joined(clang.CMAKE_CXX_FLAGS):find("-fsanitize-memory-track-origins", 1, true) ~= nil)

	local gcc, gcc_err = kinds.cache_variables("msan", { compiler = "gcc" })
	harness.eq(gcc, nil)
	harness.truthy(gcc_err and gcc_err:find("clang", 1, true) ~= nil, tostring(gcc_err))
end)

harness.test("coverage picks the compiler-specific flags", function()
	local gcc = kinds.cache_variables("coverage", { compiler = "gcc" })
	harness.eq(gcc.CMAKE_BUILD_TYPE, "Debug")
	harness.truthy(joined(gcc.CMAKE_CXX_FLAGS):find("--coverage", 1, true) ~= nil)
	harness.truthy(joined(gcc.CMAKE_EXE_LINKER_FLAGS):find("--coverage", 1, true) ~= nil)

	local clang = kinds.cache_variables("coverage", { compiler = "clang" })
	harness.truthy(joined(clang.CMAKE_CXX_FLAGS):find("-fprofile-instr-generate", 1, true) ~= nil)
	harness.truthy(joined(clang.CMAKE_CXX_FLAGS):find("-fcoverage-mapping", 1, true) ~= nil)
end)

harness.test("unknown kinds fail gracefully", function()
	local vars, err = kinds.cache_variables("nope")
	harness.eq(vars, nil)
	harness.truthy(err and err:find("unknown", 1, true) ~= nil, tostring(err))
end)

local ok = harness.summary("P3 build kind tests")
os.exit(ok and 0 or 1)
