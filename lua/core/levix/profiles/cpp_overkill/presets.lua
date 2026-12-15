-- Pure CMakePresets.json reader (task 3.1).
--
-- Scope is deliberately the documented subset the profile needs: includes,
-- inherits, hidden presets, host-OS conditions, ${sourceDir}/${presetName} and
-- the other documented path macros, plus build/test presets. Unknown macros are
-- reported as `unresolved` instead of being guessed. No process is executed and
-- no CMake macro language beyond documented preset macros is implemented.

local M = {}

-- CMake release that introduced each preset schema version.
local MIN_CMAKE = {
	[1] = "3.19",
	[2] = "3.20",
	[3] = "3.21",
	[4] = "3.23",
	[5] = "3.24",
	[6] = "3.25",
	[7] = "3.27",
	[8] = "3.28",
	[9] = "3.30",
	[10] = "3.31",
}

---@param version integer
---@return string|nil
function M.min_cmake(version)
	return MIN_CMAKE[version]
end

local function normalize(path)
	return vim.fs.normalize(path)
end

local function is_absolute(path)
	return path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil
end

local function read_json(path)
	local ok, lines = pcall(vim.fn.readfile, path)
	if not ok then
		return nil, "cannot read " .. path
	end
	local ok_decode, data = pcall(vim.json.decode, table.concat(lines, "\n"))
	if not ok_decode then
		return nil, "invalid JSON in " .. path .. ": " .. tostring(data)
	end
	if type(data) ~= "table" then
		return nil, "preset file " .. path .. " is not a JSON object"
	end
	return data
end

--- Expand documented preset macros. Unknown macros stay literal and mark the
--- value unresolved.
---@param value string
---@param ctx table { source_dir, preset_name, file_dir, host_system, generator? }
---@return string expanded, boolean unresolved
function M.expand_macros(value, ctx)
	if type(value) ~= "string" then
		return value, false
	end
	local unresolved = false
	local expanded = value:gsub("%$(%a*){(.-)}", function(namespace, name)
		if namespace == "" then
			if name == "sourceDir" then
				return ctx.source_dir
			elseif name == "sourceParentDir" then
				return vim.fs.dirname(ctx.source_dir)
			elseif name == "sourceDirName" then
				return vim.fs.basename(ctx.source_dir)
			elseif name == "presetName" then
				return ctx.preset_name or ""
			elseif name == "fileDir" then
				return ctx.file_dir or ctx.source_dir
			elseif name == "hostSystemName" then
				return ctx.host_system
			elseif name == "generator" then
				return ctx.generator or ""
			elseif name == "dollar" then
				return "$"
			elseif name == "pathListSep" then
				return package.config:sub(1, 1)
			end
		elseif namespace == "env" or namespace == "penv" then
			return vim.env[name] or ""
		end
		unresolved = true
		return "$" .. namespace .. "{" .. name .. "}"
	end)
	return expanded, unresolved
end

local function expand_value(value, ctx)
	if type(value) == "string" then
		return M.expand_macros(value, ctx)
	end
	if type(value) == "table" then
		local out = {}
		local unresolved = false
		for key, item in pairs(value) do
			local expanded, missing = expand_value(item, ctx)
			out[key] = expanded
			unresolved = unresolved or missing
		end
		return out, unresolved
	end
	return value, false
end

--- Evaluate the documented simple condition subset.
---@param condition any
---@param ctx table
---@return boolean|nil enabled, boolean unresolved
function M.evaluate_condition(condition, ctx)
	if condition == nil or condition == vim.NIL then
		return true, false
	end
	if type(condition) == "boolean" then
		return condition, false
	end
	if type(condition) ~= "table" then
		return nil, true
	end

	local kind = condition.type
	if kind == "const" then
		return condition.value == true, false
	end
	if kind == "equals" or kind == "notEquals" then
		local lhs, lhs_missing = M.expand_macros(condition.lhs or "", ctx)
		local rhs, rhs_missing = M.expand_macros(condition.rhs or "", ctx)
		local equal = lhs == rhs
		return (kind == "equals") == equal, lhs_missing or rhs_missing
	end
	if kind == "inList" or kind == "notInList" then
		local needle, needle_missing = M.expand_macros(condition.string or "", ctx)
		local list = condition.list or {}
		local found = false
		local missing = needle_missing
		for _, candidate in ipairs(list) do
			local expanded, candidate_missing = M.expand_macros(candidate, ctx)
			missing = missing or candidate_missing
			if expanded == needle then
				found = true
				break
			end
		end
		return (kind == "inList") == found, missing
	end
	if kind == "matches" or kind == "notMatches" then
		local text, text_missing = M.expand_macros(condition.string or "", ctx)
		local pattern, pattern_missing = M.expand_macros(condition.regex or "", ctx)
		local ok, matched = pcall(string.match, text, pattern)
		if not ok then
			return nil, true
		end
		return (kind == "matches") == (matched ~= nil), text_missing or pattern_missing
	end
	if kind == "anyOf" or kind == "allOf" then
		local unresolved = false
		for _, nested in ipairs(condition.conditions or {}) do
			local enabled, missing = M.evaluate_condition(nested, ctx)
			unresolved = unresolved or missing
			if enabled == nil then
				return nil, true
			end
			if kind == "anyOf" and enabled then
				return true, unresolved
			end
			if kind == "allOf" and not enabled then
				return false, unresolved
			end
		end
		return kind == "allOf", unresolved
	end
	if kind == "not" then
		local enabled, missing = M.evaluate_condition(condition.condition, ctx)
		if enabled == nil then
			return nil, true
		end
		return not enabled, missing
	end
	return nil, true
end

local function merge_maps(into, from)
	into = into or {}
	for key, value in pairs(from or {}) do
		if value == vim.NIL then
			into[key] = nil
		else
			into[key] = value
		end
	end
	return into
end

local function merge_preset(into, preset)
	into = into or {}
	for key, value in pairs(preset) do
		if key == "cacheVariables" or key == "environment" then
			into[key] = merge_maps(into[key], value)
		elseif
			key ~= "inherits"
			and key ~= "name"
			and key ~= "hidden"
			and key ~= "origin"
			and key ~= "unresolved"
			and key ~= "description"
			and key ~= "displayName"
		then
			into[key] = value
		end
	end
	return into
end

local function as_list(value)
	if type(value) == "string" then
		return { value }
	end
	if type(value) == "table" then
		return value
	end
	return {}
end

local function host_system(opts)
	if opts.host_system then
		return opts.host_system
	end
	local uname = vim.uv.os_uname()
	if uname and uname.sysname then
		return uname.sysname
	end
	return "Linux"
end

local function collect_files(path, stack, seen, files, visible, errors, source_dir, host)
	path = normalize(path)
	if stack[path] then
		errors[#errors + 1] = "include cycle at " .. path
		return {}
	end
	if seen[path] then
		return visible[path] or { [path] = true }
	end
	stack[path] = true

	local data, err = read_json(path)
	if not data then
		errors[#errors + 1] = err
		stack[path] = nil
		return {}
	end
	if type(data.version) ~= "number" then
		errors[#errors + 1] = path .. ": missing numeric version"
		stack[path] = nil
		return {}
	end
	local minimum = M.min_cmake(data.version)
	if not minimum then
		errors[#errors + 1] = path .. ": unsupported preset version " .. tostring(data.version)
		stack[path] = nil
		return {}
	end

	local visible_here = { [path] = true }
	local include_ctx = {
		source_dir = source_dir,
		preset_name = "",
		file_dir = vim.fs.dirname(path),
		host_system = host,
	}
	for _, include in ipairs(as_list(data.include)) do
		if data.version < 4 then
			errors[#errors + 1] = path .. ": include requires preset version 4 or later"
		else
			local expanded, unresolved = M.expand_macros(include, include_ctx)
			if unresolved then
				errors[#errors + 1] = path .. ": unresolved macro in include " .. include
			else
				local target = is_absolute(expanded) and expanded or vim.fs.joinpath(vim.fs.dirname(path), expanded)
				if vim.fn.filereadable(target) == 0 then
					errors[#errors + 1] = path .. ": included file not found: " .. expanded
				else
					local included = collect_files(target, stack, seen, files, visible, errors, source_dir, host)
					for key in pairs(included) do
						visible_here[key] = true
					end
				end
			end
		end
	end

	stack[path] = nil
	seen[path] = true
	visible[path] = visible_here
	files[#files + 1] = { path = path, data = data, version = data.version }
	return visible_here
end

local function minimum_version(data)
	local required = data.cmakeMinimumRequired
	if type(required) ~= "table" then
		return nil
	end
	return string.format(
		"%s.%s.%s",
		tostring(required.major or 0),
		tostring(required.minor or 0),
		tostring(required.patch or 0)
	)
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

local function resolve_kind(kind, raws, visible, errors, base_ctx)
	local resolved = {}
	local resolving = {}

	local function error_for(name, message)
		errors[#errors + 1] = kind .. " preset " .. name .. " " .. message
	end

	-- Merge raw preset fields only. Macro expansion happens after inheritance so
	-- ${presetName} inside an inherited binaryDir expands for the child.
	local function resolve(raw)
		if resolved[raw.name] then
			return resolved[raw.name]
		end
		if resolving[raw.name] then
			error_for(raw.name, "has an inheritance cycle")
			return nil
		end
		resolving[raw.name] = true

		local merged = {}
		for _, parent_name in ipairs(as_list(raw.preset.inherits)) do
			local parent = raws[parent_name]
			if not parent then
				error_for(raw.name, "inherits missing preset " .. parent_name)
				merged = nil
				break
			end
			if not (visible[raw.origin] or {})[parent.origin] then
				error_for(raw.name, "inherits " .. parent_name .. " from a file it does not include")
				merged = nil
				break
			end
			local parent_resolved = resolve(parent)
			if not parent_resolved then
				merged = nil
				break
			end
			-- Earlier entries in `inherits` win: apply in reverse.
			merged = merge_preset(merged, parent_resolved)
		end

		if merged then
			merged = merge_preset(merged, raw.preset)
			merged.name = raw.name
			merged.hidden = raw.preset.hidden == true
			merged.origin = raw.origin
			if raw.preset.displayName ~= nil then
				merged.displayName = raw.preset.displayName
			end
			if raw.preset.description ~= nil then
				merged.description = raw.preset.description
			end
			if raw.preset.condition ~= nil then
				merged.condition = raw.preset.condition
			end
			resolved[raw.name] = merged
		end
		resolving[raw.name] = nil
		return merged
	end

	local function finalize(merged)
		local preset = vim.deepcopy(merged)
		preset.unresolved = false
		local ctx = vim.tbl_extend("force", base_ctx, {
			preset_name = merged.name,
			file_dir = vim.fs.dirname(merged.origin),
			generator = merged.generator,
		})

		for _, field in ipairs({ "binaryDir", "installDir", "toolchainFile" }) do
			if type(preset[field]) == "string" then
				local expanded, unresolved = M.expand_macros(preset[field], ctx)
				preset[field] = expanded
				preset.unresolved = preset.unresolved or unresolved
			end
		end
		for _, field in ipairs({ "cacheVariables", "environment" }) do
			if type(preset[field]) == "table" then
				local expanded, unresolved = expand_value(preset[field], ctx)
				preset[field] = expanded
				preset.unresolved = preset.unresolved or unresolved
			end
		end
		if preset.binaryDir and not is_absolute(preset.binaryDir) then
			preset.binaryDir = normalize(vim.fs.joinpath(base_ctx.source_dir, preset.binaryDir))
		end
		if preset.binaryDir then
			preset.binaryDir = normalize(preset.binaryDir)
		end

		local enabled, condition_unresolved = M.evaluate_condition(preset.condition, base_ctx)
		preset.unresolved = preset.unresolved or condition_unresolved
		-- An unresolvable condition must not silently hide a preset.
		if condition_unresolved or enabled == nil then
			preset.unresolved = true
			return preset
		end
		if not enabled then
			return nil
		end
		return preset
	end

	local listed = {}
	for _, raw in ipairs(raws.__order or {}) do
		local merged = resolve(raw)
		if merged and not merged.hidden then
			local preset = finalize(merged)
			if preset then
				listed[#listed + 1] = preset
			end
		end
	end
	return listed
end

--- Read and resolve CMakePresets.json + CMakeUserPresets.json.
---@param root string
---@param opts? { host_system?: string }
---@return table { found, version, cmake_minimum, configure, build, test, errors }
function M.read(root, opts)
	opts = opts or {}
	root = normalize(root)
	local host = host_system(opts)
	local base_ctx = {
		source_dir = root,
		preset_name = "",
		file_dir = root,
		host_system = host,
	}

	local result = {
		found = false,
		version = nil,
		cmake_minimum = nil,
		configure = {},
		build = {},
		test = {},
		errors = {},
	}

	local files, visible, seen, stack = {}, {}, {}, {}
	local main = vim.fs.joinpath(root, "CMakePresets.json")
	local user = vim.fs.joinpath(root, "CMakeUserPresets.json")
	local has_main = vim.fn.filereadable(main) == 1
	local has_user = vim.fn.filereadable(user) == 1
	if not has_main and not has_user then
		return result
	end
	result.found = true

	local main_visible = {}
	if has_main then
		main_visible = collect_files(main, stack, seen, files, visible, result.errors, root, host)
	end
	if has_user then
		local user_visible = collect_files(user, stack, seen, files, visible, result.errors, root, host)
		for key in pairs(main_visible or {}) do
			user_visible[key] = true
		end
		visible[user] = user_visible
	end
	if not has_main then
		result.errors[#result.errors + 1] = "CMakeUserPresets.json has no CMakePresets.json to include"
	end

	local raws = { configure = { __order = {} }, build = { __order = {} }, test = { __order = {} } }
	local versions = {}
	local explicit_minimum = nil

	for _, file in ipairs(files) do
		versions[#versions + 1] = file.version
		local file_min = minimum_version(file.data)
		if file_min and (not explicit_minimum or version_newer(file_min, explicit_minimum)) then
			explicit_minimum = file_min
		end

		for _, kind in ipairs({ "configure", "build", "test" }) do
			local list = file.data[kind .. "Presets"]
			if list ~= nil and type(list) ~= "table" then
				result.errors[#result.errors + 1] = file.path .. ": " .. kind .. "Presets must be an array"
			else
				for _, preset in ipairs(list or {}) do
					if type(preset) ~= "table" or type(preset.name) ~= "string" or preset.name == "" then
						result.errors[#result.errors + 1] = file.path .. ": " .. kind .. " preset without a name"
					elseif raws[kind][preset.name] then
						result.errors[#result.errors + 1] = "duplicate " .. kind .. " preset " .. preset.name
					else
						raws[kind][preset.name] = {
							name = preset.name,
							preset = preset,
							origin = file.path,
						}
						raws[kind].__order[#raws[kind].__order + 1] = raws[kind][preset.name]
					end
				end
			end
		end
	end

	local newest = nil
	for _, version in ipairs(versions) do
		if not newest or version > newest then
			newest = version
		end
	end
	result.version = newest
	local schema_minimum = newest and M.min_cmake(newest)
	if schema_minimum then
		schema_minimum = schema_minimum .. ".0"
	end
	if explicit_minimum and schema_minimum then
		result.cmake_minimum = version_newer(explicit_minimum, schema_minimum) and explicit_minimum or schema_minimum
	else
		result.cmake_minimum = explicit_minimum or schema_minimum
	end

	result.configure = resolve_kind("configure", raws.configure, visible, result.errors, base_ctx)
	result.build = resolve_kind("build", raws.build, visible, result.errors, base_ctx)
	result.test = resolve_kind("test", raws.test, visible, result.errors, base_ctx)

	local configure_by_name = {}
	for _, preset in ipairs(result.configure) do
		configure_by_name[preset.name] = preset
	end

	-- Build/test presets must reference a configure preset that exists and is
	-- visible from the preset's own file.
	for _, kind in ipairs({ "build", "test" }) do
		for _, preset in ipairs(result[kind]) do
			local referenced = preset.configurePreset
			local raw = type(referenced) == "string" and raws.configure[referenced] or nil
			if not raw then
				result.errors[#result.errors + 1] = kind
					.. " preset "
					.. preset.name
					.. " references missing configure preset "
					.. tostring(referenced)
			elseif not (visible[preset.origin] or {})[raw.origin] then
				result.errors[#result.errors + 1] = kind
					.. " preset "
					.. preset.name
					.. " references a configure preset from a file it does not include"
			else
				local configure = configure_by_name[referenced]
				preset.binaryDir = configure and configure.binaryDir or nil
			end
		end
	end

	return result
end

return M
