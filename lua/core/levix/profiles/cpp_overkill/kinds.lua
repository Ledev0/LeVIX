-- Pure build kinds for cpp-overkill (task 3.2).
-- A kind maps to one dedicated build directory plus the CMake cache variables
-- needed to keep that configuration isolated from every other kind.

local M = {}

M.default_kind = "debug"
M.order = { "debug", "release", "relwithdebinfo", "asan", "tsan", "msan", "coverage" }

local function flags(...)
	return { ... }
end

local DEFS = {
	debug = {
		dir = "build",
		build_type = "Debug",
	},
	release = {
		dir = "build-release",
		build_type = "Release",
	},
	relwithdebinfo = {
		dir = "build-relwithdebinfo",
		build_type = "RelWithDebInfo",
	},
	asan = {
		dir = "build-asan",
		build_type = "Debug",
		c_flags = flags("-fsanitize=address,undefined", "-fno-omit-frame-pointer"),
		cxx_flags = flags("-fsanitize=address,undefined", "-fno-omit-frame-pointer"),
		linker_flags = flags("-fsanitize=address,undefined"),
		conflicts = { "tsan" },
	},
	tsan = {
		dir = "build-tsan",
		build_type = "Debug",
		c_flags = flags("-fsanitize=thread"),
		cxx_flags = flags("-fsanitize=thread"),
		linker_flags = flags("-fsanitize=thread"),
		conflicts = { "asan" },
	},
	msan = {
		dir = "build-msan",
		build_type = "Debug",
		c_flags = flags("-fsanitize=memory", "-fsanitize-memory-track-origins"),
		cxx_flags = flags("-fsanitize=memory", "-fsanitize-memory-track-origins"),
		linker_flags = flags("-fsanitize=memory"),
		compiler = "clang",
	},
	coverage = {
		dir = "build-coverage",
		build_type = "Debug",
		coverage = true,
	},
}

---@param name string
---@return table|nil
function M.get(name)
	return DEFS[name]
end

---@param root string
---@param name string
---@return string|nil
function M.build_dir(root, name)
	local definition = DEFS[name]
	if not definition then
		return nil
	end
	return vim.fs.joinpath(root, definition.dir)
end

---@param name string
---@return boolean
function M.is_build_dir_name(name)
	return name == "build" or name:match("^build%-[%w_%-]+$") ~= nil
end

local function join_flags(list)
	return table.concat(list, " ")
end

--- CMake cache variables for a kind. Returns nil, reason for invalid combos.
---@param name string
---@param opts? { compiler?: "gcc"|"clang", also?: string }
---@return table|nil vars
---@return string|nil error
function M.cache_variables(name, opts)
	opts = opts or {}
	local definition = DEFS[name]
	if not definition then
		return nil, "unknown build kind: " .. tostring(name)
	end
	if definition.compiler and opts.compiler and opts.compiler ~= definition.compiler then
		return nil, name .. " requires " .. definition.compiler .. ", not " .. opts.compiler
	end
	if opts.also then
		for _, conflict in ipairs(definition.conflicts or {}) do
			if conflict == opts.also then
				return nil, name .. " and " .. opts.also .. " cannot be combined"
			end
		end
	end

	local vars = { CMAKE_BUILD_TYPE = definition.build_type }
	if definition.c_flags then
		vars.CMAKE_C_FLAGS = join_flags(definition.c_flags)
	end
	if definition.cxx_flags then
		vars.CMAKE_CXX_FLAGS = join_flags(definition.cxx_flags)
	end
	if definition.linker_flags then
		vars.CMAKE_EXE_LINKER_FLAGS = join_flags(definition.linker_flags)
	end
	if definition.coverage then
		if opts.compiler == "clang" then
			vars.CMAKE_C_FLAGS = "-fprofile-instr-generate -fcoverage-mapping"
			vars.CMAKE_CXX_FLAGS = "-fprofile-instr-generate -fcoverage-mapping"
			vars.CMAKE_EXE_LINKER_FLAGS = "-fprofile-instr-generate"
		else
			vars.CMAKE_C_FLAGS = "--coverage"
			vars.CMAKE_CXX_FLAGS = "--coverage"
			vars.CMAKE_EXE_LINKER_FLAGS = "--coverage"
		end
	end
	return vars
end

return M
