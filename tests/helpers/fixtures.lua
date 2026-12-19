-- Fixture project generators shared by the cpp_overkill tests.
--
-- Every generator takes the directory it may fill and returns the normalized
-- root path. The caller owns cleanup (tests use temp directories). Nothing here
-- runs a build tool, so generators stay fast and dependency-free.
--
--   local fx = dofile(helpers_dir .. "/fixtures.lua")
--   local root = fx.cmake_nested(tmpdir("nested"), 6, "Ninja")

local M = {}

local function normalize(path)
	return vim.fs.normalize(path)
end

local function assert_dir(dir)
	if type(dir) ~= "string" or dir == "" then
		error("fixture directory must be a non-empty string", 3)
	end
	vim.fn.mkdir(dir, "p")
	return normalize(dir)
end

local function write(root, relpath, lines)
	local path = root .. "/" .. relpath
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
	return path
end

local CMAKE_HEADER = {
	"set(CMAKE_CXX_STANDARD 17)",
	"set(CMAKE_CXX_STANDARD_REQUIRED ON)",
	"set(CMAKE_EXPORT_COMPILE_COMMANDS ON)",
	"",
}

--- One translation unit and no build system.
---@param dir string
---@return string root
function M.single_cpp(dir)
	local root = assert_dir(dir)
	write(root, "main.cpp", {
		"#include <cstdio>",
		"",
		"int main() {",
		'    std::puts("levix fixture");',
		"    return 0;",
		"}",
	})
	return root
end

--- One CMake project with a single executable target "app".
---@param dir string
---@return string root
function M.cmake_basic(dir)
	local root = assert_dir(dir)
	local cmake = vim.list_extend({
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_basic LANGUAGES CXX)",
		"",
	}, CMAKE_HEADER)
	cmake[#cmake + 1] = "add_executable(app main.cpp)"
	write(root, "CMakeLists.txt", cmake)
	write(root, "main.cpp", {
		"#include <cstdio>",
		"",
		"int main() {",
		'    std::puts("levix basic");',
		"    return 0;",
		"}",
	})
	return root
end

--- One CMake project with a preset file, an included hidden base preset, a user
--- preset and matching build/test presets. Binary dirs are
--- `<root>/preset-<preset>`, keeping presets disjoint from build-kind dirs.
---@param dir string
---@return string root
function M.cmake_presets(dir)
	local root = assert_dir(dir)
	local cmake = vim.list_extend({
		"cmake_minimum_required(VERSION 3.21)",
		"project(levix_presets LANGUAGES CXX)",
		"",
	}, CMAKE_HEADER)
	cmake[#cmake + 1] = "add_executable(app main.cpp)"
	write(root, "CMakeLists.txt", cmake)
	write(root, "main.cpp", {
		"#include <cstdio>",
		"",
		"int main() {",
		'    std::puts("levix presets");',
		"    return 0;",
		"}",
	})

	write(root, "cmake/presets/base.json", vim.split(vim.json.encode({
		version = 6,
		configurePresets = {
			{
				name = "base",
				hidden = true,
				generator = "Ninja",
				binaryDir = "${sourceDir}/preset-${presetName}",
				cacheVariables = { CMAKE_CXX_STANDARD = "17" },
			},
		},
	}), "\n", { plain = true }))

	write(root, "CMakePresets.json", vim.split(vim.json.encode({
		version = 6,
		cmakeMinimumRequired = { major = 3, minor = 21, patch = 0 },
		include = { "cmake/presets/base.json" },
		configurePresets = {
			{ name = "debug", inherits = "base", displayName = "Debug", cacheVariables = { CMAKE_BUILD_TYPE = "Debug" } },
			{ name = "release", inherits = "base", displayName = "Release", cacheVariables = { CMAKE_BUILD_TYPE = "Release" } },
			{
				name = "windows-only",
				inherits = "base",
				condition = { type = "equals", lhs = "${hostSystemName}", rhs = "Windows" },
			},
		},
		buildPresets = {
			{ name = "debug", configurePreset = "debug" },
			{ name = "release", configurePreset = "release" },
		},
		testPresets = {
			{ name = "debug", configurePreset = "debug" },
		},
	}), "\n", { plain = true }))

	write(root, "CMakeUserPresets.json", vim.split(vim.json.encode({
		version = 6,
		configurePresets = {
			{
				name = "debug-user",
				inherits = "debug",
				displayName = "Debug (user)",
				cacheVariables = { LEVIX_USER_PRESET = "1" },
			},
		},
	}), "\n", { plain = true }))

	return root
end

--- `add_subdirectory` chain: a root executable "top" plus an executable
--- "deep/<levels>" executable, mirroring the nested-target resolver tests.
---@param dir string
---@param levels integer number of nesting levels (>= 1)
---@param generator_hint? string recorded as a comment, never used by CMake
---@return string root
function M.cmake_nested(dir, levels, generator_hint)
	if type(levels) ~= "number" or levels < 1 or levels % 1 ~= 0 then
		error("cmake_nested: depth must be an integer >= 1", 3)
	end
	local root = assert_dir(dir)

	write(root, "CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_nested LANGUAGES CXX)",
		generator_hint and ("# fixture generator hint: " .. generator_hint) or "# fixture generator hint: none",
		"add_executable(top main.cpp)",
		"add_subdirectory(level1)",
	})
	write(root, "main.cpp", {
		"int main() {",
		"    return 0;",
		"}",
	})

	local prefix = {}
	for level = 1, levels do
		prefix[#prefix + 1] = "level" .. level
		local subdir = table.concat(prefix, "/")
		if level == levels then
			write(root, subdir .. "/CMakeLists.txt", { "add_executable(deep deep.cpp)" })
			write(root, subdir .. "/deep.cpp", {
				"int main() {",
				"    return 0;",
				"}",
			})
		else
			write(root, subdir .. "/CMakeLists.txt", { "add_subdirectory(level" .. (level + 1) .. ")" })
		end
	end

	return root
end

--- Configures cleanly but fails at link time (undefined symbol).
---@param dir string
---@return string root
function M.cmake_failing_link(dir)
	local root = assert_dir(dir)
	local cmake = vim.list_extend({
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_failing_link LANGUAGES CXX)",
		"",
	}, CMAKE_HEADER)
	cmake[#cmake + 1] = "add_executable(broken main.cpp)"
	write(root, "CMakeLists.txt", cmake)
	write(root, "main.cpp", {
		"extern int missing_symbol();",
		"",
		"int main() {",
		"    return missing_symbol();",
		"}",
	})
	return root
end

return M
