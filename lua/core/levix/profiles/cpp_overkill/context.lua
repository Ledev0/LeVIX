-- Active cpp-overkill build context (task 3.3) and pickers (task 3.5).
--
-- A context is { root, preset?, kind, target?, build_dir, cache_variables,
-- build_preset?, preset_dir }. It is persisted per root in state.lua and is the
-- only source of build directories for the profile, so two kinds or presets can
-- never share a build tree.

local M = {}

local kinds = require("core.levix.profiles.cpp_overkill.kinds")
local presets = require("core.levix.profiles.cpp_overkill.presets")
local state = require("core.levix.profiles.cpp_overkill.state")

local cmake_cache = nil
local probe_in_flight = false
local probe_waiters = {}
local probe_epoch = 0
local pick_seq = 0
local pending_verify = {}
local warned_versions = {}

local function notify(msg, level)
	vim.notify("LeVIX: " .. msg, level or vim.log.levels.INFO, { title = "LeVIX C++ Overkill" })
end

local function normalize(path)
	return vim.fs.normalize(path)
end

local function real_or_norm(path)
	local real = vim.uv.fs_realpath(path)
	return normalize(real or path)
end

local function inside_dir(parent, path)
	parent = normalize(parent)
	path = normalize(path)
	return path == parent or path:sub(1, #parent + 1) == parent .. "/"
end

local function version_parts(version)
	local parts = {}
	for piece in tostring(version):gmatch("[^.]+") do
		parts[#parts + 1] = tonumber(piece:match("^%d+")) or 0
	end
	return parts
end

local function version_newer(a, b)
	local pa, pb = version_parts(a), version_parts(b)
	for index = 1, math.max(#pa, #pb) do
		local left, right = pa[index] or 0, pb[index] or 0
		if left ~= right then
			return left > right
		end
	end
	return false
end

local function fire_context_changed(ctx)
	vim.api.nvim_exec_autocmds("User", {
		pattern = "LeVIXCppContextChanged",
		data = ctx,
	})
end

local function find_by_name(list, name)
	for _, preset in ipairs(list or {}) do
		if preset.name == name then
			return preset
		end
	end
	return nil
end

--- Clear cached CMake probe results and invalidate any in-flight callbacks.
function M.reset_cache()
	probe_epoch = probe_epoch + 1
	cmake_cache = nil
	probe_in_flight = false
	probe_waiters = {}
	pending_verify = {}
	warned_versions = {}
end

local function installed_cmake()
	local tools = package.loaded["core.levix.profiles.cpp_overkill.tools"]
	if tools and tools.results ~= nil then
		return tools.results.cmake or { available = false }
	end
	return cmake_cache
end

--- Probe CMake asynchronously once on demand; never blocks the UI.
---@param cb fun(res: table|nil)
function M.ensure_cmake_version(cb)
	cb = cb or function() end
	local known = installed_cmake()
	if known ~= nil then
		cb(known)
		return
	end
	probe_waiters[#probe_waiters + 1] = cb
	if probe_in_flight then
		return
	end

	probe_in_flight = true
	local epoch = probe_epoch
	local tools = require("core.levix.profiles.cpp_overkill.tools")
	local cmake_def
	for _, def in ipairs(tools.definitions) do
		if def.id == "cmake" then
			cmake_def = def
			break
		end
	end
	if not cmake_def then
		probe_in_flight = false
		cmake_cache = { available = false }
		local waiters = probe_waiters
		probe_waiters = {}
		for _, waiter in ipairs(waiters) do
			waiter(cmake_cache)
		end
		return
	end

	tools.probe({ cmake_def }, function(results)
		if epoch ~= probe_epoch then
			return
		end
		cmake_cache = (results and results.cmake) or { available = false }
		probe_in_flight = false
		local waiters = probe_waiters
		probe_waiters = {}
		for _, waiter in ipairs(waiters) do
			waiter(cmake_cache)
		end
	end)
end

local function check_cmake_minimum(result, cmake_res)
	local min_ver = result and result.cmake_minimum
	if not min_ver then
		return true, nil, false
	end
	if cmake_res == nil then
		return false, "verifying CMake >= " .. min_ver .. "…", true
	end
	if not cmake_res.available or not cmake_res.version then
		return false, "cannot verify CMake >= " .. min_ver .. " (CMake version unknown) — using kind build dirs", false
	end
	if version_newer(min_ver, cmake_res.version) then
		return false,
			"CMake " .. cmake_res.version .. " is older than the preset requirement " .. min_ver .. " — using kind build dirs",
			false
	end
	return true, nil, false
end

-- ── compiler detection ────────────────────────────────────────────────────

local function classify_compiler(path)
	if type(path) ~= "string" or path == "" then
		return nil
	end
	local base = vim.fs.basename(path):lower()
	if base:find("clang", 1, true) then
		return "clang"
	end
	if base:match("^g%+%+") or base:match("^gcc") then
		return "gcc"
	end
	return nil
end

local function read_cached_compiler(build_dir)
	local cache_path = build_dir .. "/CMakeCache.txt"
	if vim.fn.filereadable(cache_path) == 0 then
		return nil
	end
	local cxx, c
	for _, line in ipairs(vim.fn.readfile(cache_path)) do
		cxx = cxx or line:match("^CMAKE_CXX_COMPILER:FILEPATH=(.+)$")
		c = c or line:match("^CMAKE_C_COMPILER:FILEPATH=(.+)$")
	end
	local family = classify_compiler(cxx) or classify_compiler(c)
	if not family and (cxx or c) then
		for _, cmake_file in ipairs(vim.fn.glob(build_dir .. "/CMakeFiles/*/CMakeCXXCompiler.cmake", false, true)) do
			local text = table.concat(vim.fn.readfile(cmake_file), "\n")
			if text:find('CMAKE_CXX_COMPILER_ID "Clang"', 1, true) then
				family = "clang"
				break
			elseif text:find('CMAKE_CXX_COMPILER_ID "GNU"', 1, true) then
				family = "gcc"
				break
			end
		end
	end
	if not cxx and not c and not family then
		return nil
	end
	return { family = family, c = c, cxx = cxx, cached = true }
end

local function resolve_bin_path(entry)
	if not entry or not entry.available or not entry.path then
		return nil
	end
	if entry.path:sub(1, 1) == "/" then
		return entry.path
	end
	local resolved = vim.fn.exepath(entry.path)
	return resolved ~= "" and resolved or entry.path
end

local function tools_compilers()
	local tools = require("core.levix.profiles.cpp_overkill.tools")
	local avail = tools.results or tools.availability()
	return {
		clang = resolve_bin_path(avail.clang),
		clangxx = resolve_bin_path(avail["clang++"]),
		gcc = resolve_bin_path(avail.gcc),
		gxx = resolve_bin_path(avail["g++"]),
	}
end

local function resolve_compiler(build_dir, kind_name, opts)
	if opts and opts.compiler then
		local comp = { family = opts.compiler, explicit = true }
		if opts.compiler == "clang" then
			local avail = tools_compilers()
			comp.c = avail.clang or "clang"
			comp.cxx = avail.clangxx or "clang++"
		end
		return comp
	end
	local cached = read_cached_compiler(build_dir)
	if cached and cached.family then
		return cached
	end
	local env_cxx, env_cc = vim.env.CXX, vim.env.CC
	local env_family = classify_compiler(env_cxx) or classify_compiler(env_cc)
	if env_family then
		return { family = env_family, c = env_cc, cxx = env_cxx, explicit = true }
	end
	local avail = tools_compilers()
	if kind_name == "msan" then
		if avail.clang and avail.clangxx then
			return { family = "clang", c = avail.clang, cxx = avail.clangxx, configure_explicit = true }
		end
		return nil, "msan requires clang, which is not installed"
	end
	if avail.gxx or avail.gcc then
		return { family = "gcc" }
	end
	if avail.clangxx or avail.clang then
		return { family = "clang", c = avail.clang, cxx = avail.clangxx, configure_explicit = true }
	end
	return {}
end

local function build_kind_vars(build_dir, name, opts)
	local comp, comp_err = resolve_compiler(build_dir, name, opts)
	if not comp then
		return nil, comp_err
	end
	local vars, var_err = kinds.cache_variables(name, { compiler = comp.family })
	if not vars then
		return nil, var_err
	end
	if not comp.cached and (name == "msan" or comp.configure_explicit) then
		if comp.c and comp.c ~= "" then
			vars.CMAKE_C_COMPILER = comp.c
		end
		if comp.cxx and comp.cxx ~= "" then
			vars.CMAKE_CXX_COMPILER = comp.cxx
		end
	end
	return vars
end

-- ── context resolution ────────────────────────────────────────────────────

local function kind_context(root, kind_name, opts)
	local name = kinds.get(kind_name) and kind_name or kinds.default_kind
	local build_dir = kinds.build_dir(root, name)
	local vars, err = build_kind_vars(build_dir, name, opts)
	local kind_error = nil
	if not vars then
		kind_error = err
		name = kinds.default_kind
		build_dir = kinds.build_dir(root, name)
		vars = kinds.cache_variables(name)
	end
	return {
		root = root,
		kind = name,
		target = nil,
		build_dir = build_dir,
		cache_variables = vars,
		preset_dir = false,
		kind_error = kind_error,
	}
end

local function schedule_get_verify(root, expected_preset)
	if pending_verify[root] == expected_preset then
		return
	end
	pending_verify[root] = expected_preset
	local epoch = probe_epoch
	M.ensure_cmake_version(function(_)
		if epoch ~= probe_epoch then
			return
		end
		if pending_verify[root] == expected_preset then
			pending_verify[root] = nil
		end
		if state.get(root).preset ~= expected_preset then
			return
		end
		fire_context_changed(M.get(root))
	end)
end

local function apply_preset(ctx, root, preset_name)
	local result = presets.read(root)
	local preset = find_by_name(result.configure, preset_name)
	if not preset then
		ctx.preset_error = "preset " .. preset_name .. " no longer exists"
		return ctx
	end
	if preset.unresolved then
		ctx.preset_error = "preset " .. preset_name .. " has unresolved macros"
		return ctx
	end
	if not preset.binaryDir or not inside_dir(root, preset.binaryDir) then
		ctx.preset_error = "preset " .. preset_name .. " has no safe binaryDir under the project root"
		return ctx
	end

	local ok, err, pending = check_cmake_minimum(result, installed_cmake())
	if not ok then
		ctx.preset_error = err
		if pending then
			ctx.verifying = true
			schedule_get_verify(root, preset_name)
		elseif not warned_versions[root] then
			warned_versions[root] = true
			notify(err, vim.log.levels.WARN)
		end
		return ctx
	end

	ctx.preset = preset.name
	ctx.build_dir = preset.binaryDir
	ctx.cache_variables = nil
	ctx.preset_dir = true
	local build_preset = find_by_name(result.build, preset.name)
	if not build_preset then
		for _, candidate in ipairs(result.build) do
			if candidate.configurePreset == preset.name then
				build_preset = candidate
				break
			end
		end
	end
	ctx.build_preset = build_preset and build_preset.name or nil
	return ctx
end

--- Resolve a persisted context against the current presets on disk.
---@param root string
---@param opts? { compiler?: "gcc"|"clang" }
---@return table context
function M.get(root, opts)
	root = normalize(root)
	local entry = state.get(root)
	local ctx = kind_context(root, entry.kind, opts)
	ctx.target = entry.target
	ctx.preset = nil
	ctx.build_preset = nil
	if entry.preset then
		return apply_preset(ctx, root, entry.preset)
	end
	return ctx
end

local function validate_kind(root, kind_name, opts)
	if not kinds.get(kind_name) then
		return false, "unknown build kind: " .. tostring(kind_name)
	end
	local vars, err = build_kind_vars(kinds.build_dir(root, kind_name), kind_name, opts)
	if not vars then
		return false, err
	end
	return true, nil
end

local function validate_preset(root, preset_name)
	local result = presets.read(root)
	local preset = find_by_name(result.configure, preset_name)
	if not preset then
		return false, "unknown configure preset: " .. tostring(preset_name), false
	end
	if preset.unresolved then
		return false, "preset " .. preset_name .. " has unresolved macros", false
	end
	if not preset.binaryDir or not inside_dir(root, preset.binaryDir) then
		return false, "preset " .. preset_name .. " has no safe binaryDir under the project root", false
	end
	return check_cmake_minimum(result, installed_cmake())
end

local function same_entry(a, b)
	return a.preset == b.preset and a.kind == b.kind and a.target == b.target
end

local function defer_set_preset(root, changes, opts, snapshot, cb)
	local epoch = probe_epoch
	M.ensure_cmake_version(function(_)
		if epoch ~= probe_epoch or not same_entry(state.get(root), snapshot) then
			if cb then
				cb(nil)
			end
			return
		end
		M.set(root, changes, { compiler = opts.compiler, cb = cb })
	end)
end

--- Apply a context change. Refuses unknown/unverified presets/kinds and notifies once.
---@param root string
---@param changes table { preset?: string, kind?: string, target?: string }
---@param opts_or_cb? table|fun(ctx: table|nil)
---@return table|nil context
function M.set(root, changes, opts_or_cb)
	root = normalize(root)
	changes = changes or {}
	local opts = type(opts_or_cb) == "table" and opts_or_cb or {}
	local cb = type(opts_or_cb) == "function" and opts_or_cb or opts.cb
	local current = state.get(root)
	local next_entry = {
		preset = current.preset,
		kind = current.kind or kinds.default_kind,
		target = current.target,
	}

	if changes.kind ~= nil then
		local ok, err = validate_kind(root, changes.kind, opts)
		if not ok then
			notify(err, vim.log.levels.WARN)
			if cb then
				cb(nil)
			end
			return nil
		end
		next_entry.kind = changes.kind
		next_entry.preset = nil
	end

	if changes.preset ~= nil then
		if changes.preset == "" or changes.preset == "off" then
			next_entry.preset = nil
		else
			local ok, err, pending = validate_preset(root, changes.preset)
			if pending then
				defer_set_preset(root, changes, opts, current, cb)
				if not cb then
					notify(err, vim.log.levels.WARN)
				end
				return nil
			end
			if not ok then
				notify(err, vim.log.levels.WARN)
				if cb then
					cb(nil)
				end
				return nil
			end
			next_entry.preset = changes.preset
		end
	end

	if changes.target ~= nil then
		next_entry.target = changes.target == "" and nil or changes.target
	end

	if not state.set(root, next_entry) then
		notify("could not persist the C++ build context", vim.log.levels.ERROR)
		if cb then
			cb(nil)
		end
		return nil
	end

	local ctx = M.get(root, opts)
	fire_context_changed(ctx)
	if cb then
		cb(ctx)
	end
	return ctx
end

--- Resolver registered with core.levix.cpp while the profile is active.
---@param project table
---@return table|nil options for build.cmake_*
function M.resolve(project)
	if not project or project.kind ~= "cmake" then
		return nil
	end
	local ctx = M.get(project.root)
	return {
		build_dir = ctx.build_dir,
		target = ctx.target,
		configure_preset = ctx.preset,
		build_preset = ctx.build_preset,
		cache_variables = ctx.cache_variables,
		preset_dir = ctx.preset ~= nil,
		context = ctx,
	}
end

function M.install()
	local cpp = require("core.levix.cpp")
	if type(cpp.set_context_resolver) == "function" then
		cpp.set_context_resolver(M.resolve)
	end
end

function M.uninstall()
	M.reset_cache()
	local cpp = require("core.levix.cpp")
	if type(cpp.set_context_resolver) == "function" then
		cpp.set_context_resolver(nil)
	end
end

-- ── pickers & target discovery ────────────────────────────────────────────

--- Root for a picker command: current CMake buffer, else cwd with CMakeLists.
---@return string|nil
function M.current_root()
	local project = require("core.levix.cpp.project").detect()
	if project and project.kind == "cmake" then
		return project.root
	end
	local cwd = normalize(vim.uv.cwd() or "")
	if cwd ~= "" and vim.fn.filereadable(cwd .. "/CMakeLists.txt") == 1 then
		return cwd
	end
	notify("open a C/C++ file inside a CMake project first", vim.log.levels.WARN)
	return nil
end

local function pick(items, opts, cb)
	if #items == 0 then
		notify(opts.empty, vim.log.levels.WARN)
		return
	end
	vim.ui.select(items, opts, function(choice)
		if choice then
			cb(choice)
		end
	end)
end

local function open_preset_picker(root, result)
	pick(result.configure, {
		prompt = "C++ configure preset",
		empty = "no visible configure presets",
		format_item = function(preset)
			local label = preset.displayName or preset.name
			return label .. "  [" .. preset.name .. "]  " .. (preset.binaryDir or "no binaryDir")
		end,
	}, function(preset)
		if M.set(root, { preset = preset.name }) then
			notify("preset: " .. preset.name .. " (" .. preset.binaryDir .. ")")
		end
	end)
end

---@param root? string
function M.pick_preset(root)
	root = root or M.current_root()
	if not root then
		return
	end
	local result = presets.read(root)
	if not result.found then
		notify("no CMakePresets.json or CMakeUserPresets.json in " .. root, vim.log.levels.WARN)
		return
	end
	if #result.errors > 0 then
		notify("preset file problem: " .. result.errors[1], vim.log.levels.WARN)
	end

	pick_seq = pick_seq + 1
	local my_seq = pick_seq
	local epoch = probe_epoch
	M.ensure_cmake_version(function(cmake_res)
		if epoch ~= probe_epoch or my_seq ~= pick_seq then
			return
		end
		local ok, err = check_cmake_minimum(result, cmake_res)
		if not ok then
			notify(err, vim.log.levels.WARN)
			return
		end
		open_preset_picker(root, result)
	end)
end

---@param root? string
function M.pick_kind(root)
	root = root or M.current_root()
	if not root then
		return
	end
	local items = {}
	for _, name in ipairs(kinds.order) do
		items[#items + 1] = { name = name, definition = kinds.get(name) }
	end
	pick(items, {
		prompt = "C++ build kind",
		empty = "no build kinds",
		format_item = function(kind)
			local def = kind.definition
			local detail = def.build_type
			if kind.name == "asan" or kind.name == "tsan" or kind.name == "msan" or kind.name == "coverage" then
				detail = detail .. ", " .. (def.compiler or "gcc/clang")
			end
			return kind.name .. "  (" .. detail .. ")  " .. def.dir
		end,
	}, function(kind)
		if M.set(root, { kind = kind.name }) then
			notify("build kind: " .. kind.name .. " (" .. kinds.build_dir(root, kind.name) .. ")")
		end
	end)
end

local function valid_build_cache(ctx)
	local build_dir = ctx and ctx.build_dir
	if type(build_dir) ~= "string" or vim.fn.isdirectory(build_dir) == 0 then
		return false
	end
	local cache_path = build_dir .. "/CMakeCache.txt"
	if vim.fn.filereadable(cache_path) == 0 then
		return false
	end
	local home_dir, cache_dir
	for _, line in ipairs(vim.fn.readfile(cache_path)) do
		home_dir = home_dir or line:match("^CMAKE_HOME_DIRECTORY:INTERNAL=(.+)$")
		cache_dir = cache_dir or line:match("^CMAKE_CACHEFILE_DIR:INTERNAL=(.+)$")
	end
	if home_dir and ctx.root and real_or_norm(home_dir) ~= real_or_norm(ctx.root) then
		return false
	end
	if cache_dir and real_or_norm(cache_dir) ~= real_or_norm(build_dir) then
		return false
	end
	return true
end

--- Executables verified by the existing build resolver for this context.
--- Works across Neovim restarts whenever CMakeCache.txt and generator target
--- metadata exist in `ctx.build_dir`, and ensures every target stays inside it.
---@param ctx table
---@return table[] candidates
function M.targets(ctx)
	if not valid_build_cache(ctx) then
		return {}
	end
	local build = require("core.levix.cpp.build")
	local declared = build.find_target_executables(ctx.build_dir)
	if #declared == 0 then
		return {}
	end
	local last = (build.last and build.last.ok) and build.last or { ok = true }
	local selection = build.resolve_executables(ctx.build_dir, last)
	local norm_build = normalize(ctx.build_dir)
	local real_build = real_or_norm(ctx.build_dir)
	local verified = {}
	for _, exe in ipairs(selection.candidates or {}) do
		local norm_exe = normalize(exe.path)
		local real_exe = real_or_norm(exe.path)
		if inside_dir(norm_build, norm_exe) and norm_exe ~= norm_build and inside_dir(real_build, real_exe) then
			verified[#verified + 1] = exe
		end
	end
	return verified
end

---@param root? string
function M.pick_target(root)
	root = root or M.current_root()
	if not root then
		return
	end
	local ctx = M.get(root)
	local candidates = M.targets(ctx)
	if #candidates == 0 then
		notify("no verified target in " .. ctx.build_dir .. " — configure/build first", vim.log.levels.WARN)
		return
	end
	pick(candidates, {
		prompt = "C++ target",
		empty = "no targets",
		format_item = function(exe)
			return exe.name .. "  " .. exe.path
		end,
	}, function(exe)
		if M.set(root, { target = exe.name }) then
			notify("target: " .. exe.name)
		end
	end)
end

return M
