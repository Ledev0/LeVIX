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

local uv = vim.uv or vim.loop
local cmake_cache = nil
local probe_in_flight = false
local probe_waiters = {}
local probe_epoch = 0
local pick_seq = 0
local pending_verify = {}
local warned_versions = {}
local warned_errors = {}

local function notify(msg, level)
	vim.notify("LeVIX: " .. msg, level or vim.log.levels.INFO, { title = "LeVIX C++ Overkill" })
end

local function normalize(path)
	return vim.fs.normalize(path)
end

local function real_or_norm(path)
	local real = uv.fs_realpath(path)
	return normalize(real or path)
end

local function inside_dir(parent, path)
	parent = normalize(parent)
	path = normalize(path)
	return path == parent or path:sub(1, #parent + 1) == parent .. "/"
end

local function warn_once(key, msg, level)
	if warned_errors[key] then
		return
	end
	warned_errors[key] = true
	notify(msg, level or vim.log.levels.WARN)
end

local function path_components(path)
	local parts = {}
	for part in normalize(path):gmatch("[^/]+") do
		parts[#parts + 1] = part
	end
	return parts
end

local function path_equal(a, b)
	local pa, pb = path_components(a), path_components(b)
	if #pa ~= #pb then
		return false
	end
	for index = 1, #pa do
		if pa[index] ~= pb[index] then
			return false
		end
	end
	return true
end

-- Strict ancestor check, compared component by component (never string prefix).
local function path_is_ancestor(ancestor, descendant)
	local pa, pb = path_components(ancestor), path_components(descendant)
	if #pa >= #pb then
		return false
	end
	for index = 1, #pa do
		if pa[index] ~= pb[index] then
			return false
		end
	end
	return true
end

local function paths_overlap(a, b)
	return path_equal(a, b) or path_is_ancestor(a, b) or path_is_ancestor(b, a)
end

--- Canonicalize a path with filesystem resolution (no shell). Existing paths
--- resolve through fs_realpath; missing leaves resolve under the longest
--- existing ancestor. A dangling/unresolvable symlink component fails closed.
---@param path string
---@return string|nil canonical, string|nil err
local function canonical_path(path)
	if type(path) ~= "string" or path == "" then
		return nil, "empty path"
	end
	local norm = normalize(path)
	if norm == "" then
		return nil, "empty path"
	end
	local real = uv.fs_realpath(norm)
	if real then
		local st = uv.fs_stat(real)
		if not st or st.type ~= "directory" then
			return nil, "not a directory: " .. normalize(real)
		end
		return normalize(real), nil
	end

	local suffix = {}
	local cursor = norm
	while true do
		local parent = vim.fs.dirname(cursor)
		if not parent or parent == "" or parent == cursor then
			return nil, "no existing ancestor for " .. norm
		end
		suffix[#suffix + 1] = vim.fs.basename(cursor)
		local real_parent = uv.fs_realpath(parent)
		if real_parent then
			local parent_stat = uv.fs_stat(real_parent)
			if not parent_stat or parent_stat.type ~= "directory" then
				return nil, "non-directory path component: " .. normalize(real_parent)
			end
			local base = normalize(real_parent)
			for index = #suffix, 1, -1 do
				local candidate = normalize(vim.fs.joinpath(base, suffix[index]))
				local link, lerr = uv.fs_lstat(candidate)
				if link then
					if link.type == "link" then
						local resolved = uv.fs_realpath(candidate)
						if not resolved then
							return nil, "unresolvable symlink component: " .. candidate
						end
						local target = uv.fs_stat(candidate)
						if not target or target.type ~= "directory" then
							return nil, "non-directory path component: " .. candidate
						end
						base = normalize(resolved)
					elseif link.type ~= "directory" then
						return nil, "non-directory path component: " .. candidate
					else
						base = candidate
					end
				else
					if lerr and not tostring(lerr):find("ENOENT", 1, true) then
						return nil, "cannot inspect path component " .. candidate .. ": " .. tostring(lerr)
					end
					base = candidate
				end
			end
			return normalize(base), nil
		end
		cursor = parent
	end
end

local function canonical_kind_dirs(root)
	local dirs = {}
	for _, name in ipairs(kinds.order) do
		local build_dir = kinds.build_dir(root, name)
		local canonical, err = canonical_path(build_dir)
		dirs[name] = { build_dir = build_dir, canonical = canonical, error = err }
	end
	return dirs
end

local function kind_dir_error(root_canon, root_err, kind_dirs, kind_name)
	if not root_canon then
		return "project root cannot be canonicalized: " .. tostring(root_err)
	end
	local candidate = kind_dirs[kind_name]
	if not candidate then
		return "unknown build kind: " .. tostring(kind_name)
	end
	if not candidate.canonical then
		return string.format(
			"build kind %s directory %s cannot be canonicalized: %s",
			kind_name,
			candidate.build_dir,
			tostring(candidate.error)
		)
	end
	if path_equal(candidate.canonical, root_canon) or not path_is_ancestor(root_canon, candidate.canonical) then
		return string.format(
			"build kind %s directory %s is outside the project root",
			kind_name,
			candidate.canonical
		)
	end
	for _, other_name in ipairs(kinds.order) do
		if other_name ~= kind_name then
			local other = kind_dirs[other_name]
			if not other or not other.canonical then
				return string.format(
					"build kind %s directory %s cannot be canonicalized: %s",
					other_name,
					other and other.build_dir or "?",
					tostring(other and other.error or "missing")
				)
			end
			if paths_overlap(candidate.canonical, other.canonical) then
				return string.format(
					"build kind %s directory %s overlaps build kind %s directory %s",
					kind_name,
					candidate.canonical,
					other_name,
					other.canonical
				)
			end
		end
	end
	return nil
end

local function preset_dir_error(root, result, preset)
	if type(preset.binaryDir) ~= "string" or preset.binaryDir == "" then
		return "preset " .. preset.name .. " has no safe binaryDir under the project root"
	end
	local norm_root = normalize(root)
	local norm_dir = normalize(preset.binaryDir)
	if norm_dir == norm_root or not inside_dir(norm_root, norm_dir) then
		return "preset " .. preset.name .. " has no safe binaryDir under the project root"
	end

	local root_canon, root_err = canonical_path(root)
	if not root_canon then
		return "project root cannot be canonicalized: " .. tostring(root_err)
	end
	local dir_canon, dir_err = canonical_path(preset.binaryDir)
	if not dir_canon then
		return "preset " .. preset.name .. " binaryDir cannot be resolved safely: " .. tostring(dir_err)
	end
	if path_equal(dir_canon, root_canon) or not path_is_ancestor(root_canon, dir_canon) then
		return "preset " .. preset.name .. " has no safe binaryDir under the project root (" .. dir_canon .. ")"
	end

	local kind_dirs = canonical_kind_dirs(root)
	for _, kind_name in ipairs(kinds.order) do
		local kind_dir = kind_dirs[kind_name].canonical
		if not kind_dir then
			return string.format(
				"build kind %s directory %s cannot be canonicalized: %s",
				kind_name,
				kind_dirs[kind_name].build_dir,
				tostring(kind_dirs[kind_name].error)
			)
		end
		if paths_overlap(dir_canon, kind_dir) then
			return string.format(
				"preset %s binaryDir %s overlaps build kind %s directory %s",
				preset.name,
				dir_canon,
				kind_name,
				kind_dir
			)
		end
	end

	for _, peer in ipairs(result.configure or {}) do
		if
			peer.name ~= preset.name
			and not peer.unresolved
			and type(peer.binaryDir) == "string"
			and peer.binaryDir ~= ""
		then
			local peer_canon = canonical_path(peer.binaryDir)
			if peer_canon and paths_overlap(dir_canon, peer_canon) then
				return string.format(
					"preset %s binaryDir %s overlaps preset %s binaryDir %s",
					preset.name,
					dir_canon,
					peer.name,
					peer_canon
				)
			end
		end
	end
	return nil, dir_canon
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
	warned_errors = {}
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
	local root_canon, root_err = canonical_path(root)
	local kind_dirs = canonical_kind_dirs(root)

	local requested = kind_name
	local known = requested == nil or requested == "" or kinds.get(requested) ~= nil
	local name = (known and requested ~= nil and requested ~= "") and requested or kinds.default_kind
	local build_dir = kinds.build_dir(root, name)
	local vars, kind_error = nil, nil

	if not known then
		kind_error = "unknown build kind: " .. tostring(kind_name)
	else
		kind_error = kind_dir_error(root_canon, root_err, kind_dirs, name)
		if not kind_error then
			local var_err
			vars, var_err = build_kind_vars(build_dir, name, opts)
			if not vars then
				kind_error = var_err
			end
		end
	end

	local invalid, invalid_reason = false, nil
	if kind_error then
		name = kinds.default_kind
		build_dir = kinds.build_dir(root, name)
		local fallback_err = kind_dir_error(root_canon, root_err, kind_dirs, name)
		if fallback_err then
			invalid = true
			invalid_reason = "fallback build kind " .. name .. " is not isolated: " .. fallback_err
			if kind_error ~= invalid_reason then
				kind_error = kind_error .. "; " .. invalid_reason
			end
		else
			vars = kinds.cache_variables(name)
		end
	end

	return {
		root = root,
		kind = name,
		target = nil,
		build_dir = build_dir,
		cache_variables = vars,
		preset_dir = false,
		kind_error = kind_error,
		invalid = invalid,
		invalid_reason = invalid_reason,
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
		warn_once(root .. "\0preset\0" .. preset_name .. "\0" .. ctx.preset_error, ctx.preset_error)
		return ctx
	end
	if preset.unresolved then
		ctx.preset_error = "preset " .. preset_name .. " has unresolved macros"
		warn_once(root .. "\0preset\0" .. preset_name .. "\0" .. ctx.preset_error, ctx.preset_error)
		return ctx
	end
	local dir_err = preset_dir_error(root, result, preset)
	if dir_err then
		ctx.preset_error = dir_err
		warn_once(root .. "\0preset\0" .. preset_name .. "\0" .. dir_err, dir_err)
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
	ctx.kind_error = nil
	ctx.invalid = false
	ctx.invalid_reason = nil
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
		ctx = apply_preset(ctx, root, entry.preset)
	end
	if ctx.kind_error then
		warn_once(root .. "\0kind\0" .. tostring(ctx.kind_error), ctx.kind_error)
	end
	return ctx
end

local function validate_kind(root, kind_name, opts)
	if not kinds.get(kind_name) then
		return false, "unknown build kind: " .. tostring(kind_name)
	end
	local root_canon, root_err = canonical_path(root)
	local kind_dirs = canonical_kind_dirs(root)
	local dir_err = kind_dir_error(root_canon, root_err, kind_dirs, kind_name)
	if dir_err then
		return false, dir_err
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
	local dir_err = preset_dir_error(root, result, preset)
	if dir_err then
		return false, dir_err, false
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

--- Revalidate the resolved profile context against the current filesystem.
--- This is a preflight checked immediately before each configure/build/clean
--- spawn or deletion; it catches changes after selection-time validation.
---@param root string
---@param expected table snapshot of the context resolved at command start
---@param expected_canon string|nil canonical build dir snapshot from resolve()
---@param expected_canon_err string|nil
---@param build_dir string
---@param phase string
---@return boolean ok, string|nil err
local function validate_context_preflight(root, expected, expected_canon, expected_canon_err, build_dir, phase)
	local _ = phase
	if expected.invalid then
		return false, expected.invalid_reason or expected.kind_error or "build context is invalid"
	end
	if not expected_canon then
		return false,
			"context build directory cannot be canonicalized: " .. tostring(expected_canon_err)
	end
	local actual_canon, actual_err = canonical_path(build_dir)
	if not actual_canon then
		return false, "build directory cannot be canonicalized: " .. tostring(actual_err)
	end

	local root_canon, root_err = canonical_path(root)
	if not root_canon then
		return false, "project root cannot be canonicalized: " .. tostring(root_err)
	end
	if path_equal(actual_canon, root_canon) or not path_is_ancestor(root_canon, actual_canon) then
		return false, "build directory " .. actual_canon .. " is outside the project root"
	end

	if expected.preset then
		local result = presets.read(root)
		local preset = find_by_name(result.configure, expected.preset)
		if not preset then
			return false, "preset " .. expected.preset .. " no longer exists"
		end
		if preset.unresolved then
			return false, "preset " .. expected.preset .. " has unresolved macros"
		end
		local dir_err = preset_dir_error(root, result, preset)
		if dir_err then
			return false, dir_err
		end
		local current_canon, current_err = canonical_path(preset.binaryDir)
		if not current_canon then
			return false,
				"preset " .. expected.preset .. " binaryDir cannot be resolved safely: " .. tostring(current_err)
		end
		if not path_equal(current_canon, expected_canon) then
			return false, string.format(
				"preset %s binaryDir changed from %s to %s",
				expected.preset,
				expected_canon,
				current_canon
			)
		end
		if expected.build_preset then
			local build_preset = find_by_name(result.build, expected.build_preset)
			if not build_preset then
				return false, "build preset " .. expected.build_preset .. " no longer exists"
			end
			if build_preset.unresolved then
				return false, "build preset " .. expected.build_preset .. " has unresolved macros"
			end
			if build_preset.configurePreset ~= expected.preset then
				return false, string.format(
					"build preset %s no longer targets configure preset %s",
					expected.build_preset,
					expected.preset
				)
			end
			if type(build_preset.binaryDir) == "string" and build_preset.binaryDir ~= "" then
				local bp_canon, bp_err = canonical_path(build_preset.binaryDir)
				if not bp_canon then
					return false,
						"build preset "
							.. expected.build_preset
							.. " binaryDir cannot be resolved safely: "
							.. tostring(bp_err)
				end
				if not path_equal(bp_canon, expected_canon) then
					return false, string.format(
						"build preset %s binaryDir changed from %s to %s",
						expected.build_preset,
						expected_canon,
						bp_canon
					)
				end
			end
		end
	else
		local kind_name = expected.kind
		if not kinds.get(kind_name) then
			return false, "unknown build kind: " .. tostring(kind_name)
		end
		local kind_dirs = canonical_kind_dirs(root)
		local dir_err = kind_dir_error(root_canon, root_err, kind_dirs, kind_name)
		if dir_err then
			return false, dir_err
		end
		local current_canon = kind_dirs[kind_name].canonical
		if not path_equal(current_canon, expected_canon) then
			return false, string.format(
				"build kind %s directory changed from %s to %s",
				kind_name,
				expected_canon,
				current_canon
			)
		end
	end

	if not path_equal(expected_canon, actual_canon) then
		return false, string.format(
			"build directory %s no longer matches active context %s",
			actual_canon,
			expected_canon
		)
	end
	return true, nil
end

--- Resolver registered with core.levix.cpp while the profile is active.
---@param project table
---@return table|nil options for build.cmake_*
function M.resolve(project)
	if not project or project.kind ~= "cmake" then
		return nil
	end
	local root = normalize(project.root)
	local ctx = M.get(root)
	local expected = vim.deepcopy(ctx)
	local expected_canon, expected_canon_err = canonical_path(ctx.build_dir)
	return {
		build_dir = ctx.build_dir,
		target = ctx.target,
		configure_preset = ctx.preset,
		build_preset = ctx.build_preset,
		cache_variables = ctx.cache_variables,
		preset_dir = ctx.preset ~= nil,
		context = ctx,
		validate_build_dir = function(build_dir, phase)
			return validate_context_preflight(
				root,
				expected,
				expected_canon,
				expected_canon_err,
				build_dir,
				phase
			)
		end,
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
	if not ctx or ctx.invalid or not valid_build_cache(ctx) then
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
	if ctx.invalid then
		notify(ctx.invalid_reason or ctx.kind_error or "build context is invalid", vim.log.levels.WARN)
		return
	end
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
