-- P0 test: the fixture generators must produce real, configure-able projects.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p0_fixtures.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local temp_dirs = {}
local function tmpdir(name)
	local dir = vim.fs.normalize(vim.fn.tempname() .. "-" .. name)
	vim.fn.mkdir(dir, "p")
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

local fixtures = dofile(helpers .. "/fixtures.lua") -- this line fails until fixtures.lua exists

local function read(path)
	return table.concat(vim.fn.readfile(path), "\n")
end

local function cmake_available()
	for _, tool in ipairs({ "cmake" }) do
		if vim.fn.executable(tool) == 0 then
			return false
		end
	end
	return true
end

local function configure(root, build_dir)
	local result = vim
		.system({ "cmake", "-S", root, "-B", build_dir, "-DCMAKE_BUILD_TYPE=Debug" }, { text = true })
		:wait(120000)
	return result.code, (result.stdout or "") .. (result.stderr or "")
end

harness.test("single_cpp generates one compile-ready translation unit", function()
	local root = fixtures.single_cpp(tmpdir("fx-single"))
	harness.eq(vim.fn.filereadable(root .. "/main.cpp"), 1, "main.cpp")
	harness.truthy(read(root .. "/main.cpp"):match("int main") ~= nil, "must contain main")
end)

harness.test("cmake_basic generates a single-target CMake project", function()
	local root = fixtures.cmake_basic(tmpdir("fx-basic"))
	local cmake = read(root .. "/CMakeLists.txt")
	harness.truthy(cmake:match("add_executable%(app main%.cpp%)") ~= nil, "target app")
	harness.truthy(cmake:match("cmake_minimum_required") ~= nil, "minimum version")
	harness.eq(vim.fn.filereadable(root .. "/main.cpp"), 1, "main.cpp")
end)

harness.test("cmake_nested builds an add_subdirectory chain to the requested depth", function()
	local root = fixtures.cmake_nested(tmpdir("fx-nested"), 6, "Ninja")
	harness.truthy(read(root .. "/CMakeLists.txt"):match("add_subdirectory%(level1%)") ~= nil, "root chain")
	local level_dir = root
	for level = 1, 6 do
		level_dir = level_dir .. "/level" .. level
		harness.eq(vim.fn.isdirectory(level_dir), 1, "level" .. level .. " directory")
	end
	local deepest = read(level_dir .. "/CMakeLists.txt")
	harness.truthy(deepest:match("add_executable%(deep deep%.cpp%)") ~= nil, "deep target")
	harness.eq(vim.fn.filereadable(level_dir .. "/deep.cpp"), 1, "deep.cpp")
end)

harness.test("cmake_nested rejects a non-positive depth", function()
	local ok, err = pcall(fixtures.cmake_nested, tmpdir("fx-nested-bad"), 0)
	harness.eq(ok, false, "depth 0 must raise")
	harness.truthy(tostring(err):match("depth") ~= nil, "error must mention depth: " .. tostring(err))
end)

harness.test("cmake_failing_link generates an undefined-symbol project", function()
	local root = fixtures.cmake_failing_link(tmpdir("fx-link"))
	local cmake = read(root .. "/CMakeLists.txt")
	harness.truthy(cmake:match("add_executable") ~= nil, "target")
	harness.truthy(read(root .. "/main.cpp"):match("missing_symbol") ~= nil, "undefined symbol call")
end)

harness.test("generated fixtures configure with real cmake", function()
	if not cmake_available() then
		harness.skip("cmake not installed")
	end
	local root = fixtures.cmake_basic(tmpdir("fx-cmake-basic"))
	local code, output = configure(root, root .. "/build")
	harness.eq(code, 0, "cmake_basic must configure: " .. output)
	harness.eq(vim.fn.filereadable(root .. "/build/CMakeCache.txt"), 1, "cache file")

	local link_root = fixtures.cmake_failing_link(tmpdir("fx-cmake-link"))
	local link_code, link_output = configure(link_root, link_root .. "/build")
	harness.eq(link_code, 0, "failing-link fixture must still configure: " .. link_output)
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P0 fixtures tests")
os.exit(ok and 0 or 1)
