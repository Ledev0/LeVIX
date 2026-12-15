-- LeVIX profile framework: opt-in feature sets with zero cost when inactive.
--
-- A profile is registered with `register(name, { setup = fn, teardown = fn })`.
-- Activation order is LEVIX_PROFILE, then `vim.g.levix_profile`, then
-- `:LeVIXProfile <name>`. The framework itself loads at startup; profile
-- modules are required only when their profile is activated.
--
-- Inactive contract (P1 gate): with no profile active, no module under
-- `core.levix.profiles.<name>` is in package.loaded and no hooks exist.

local M = {}

local registry = {}
local active_name = nil
local setup_done = false

-- Built-in profiles. Registration keeps only the module path, so nothing is
-- loaded until the profile is actually activated.
local BUILTINS = {
	["cpp-overkill"] = "core.levix.profiles.cpp_overkill",
}

local function lazy_spec(module)
	return {
		setup = function()
			local profile = require(module)
			if type(profile.setup) ~= "function" then
				error(module .. " does not export setup()", 0)
			end
			profile.setup()
		end,
		teardown = function()
			local profile = package.loaded[module]
			if type(profile) == "table" and type(profile.teardown) == "function" then
				profile.teardown()
			end
		end,
	}
end

--- Register a profile. The spec table must provide setup(); teardown is
--- optional but every profile that installs hooks should provide it.
---@param name string
---@param spec { setup: fun(), teardown?: fun() }
---@return table spec
function M.register(name, spec)
	if type(name) ~= "string" or name == "" then
		error("profile name must be a non-empty string", 2)
	end
	if type(spec) ~= "table" then
		error("profile spec for '" .. name .. "' must be a table", 2)
	end
	if type(spec.setup) ~= "function" then
		error("profile '" .. name .. "' must provide setup()", 2)
	end
	if spec.teardown ~= nil and type(spec.teardown) ~= "function" then
		error("profile '" .. name .. "' teardown must be a function", 2)
	end
	registry[name] = spec
	return spec
end

--- Registered profile names, sorted.
---@return string[]
function M.names()
	local names = vim.tbl_keys(registry)
	table.sort(names)
	return names
end

--- Name of the active profile, or nil.
---@return string|nil
function M.active()
	return active_name
end

--- "off"/"none"/"" mean no profile.
---@param value string|nil
---@return string|nil
local function normalize(value)
	if type(value) ~= "string" or value == "" then
		return nil
	end
	local lowered = value:lower()
	if lowered == "off" or lowered == "none" then
		return nil
	end
	return value
end

--- Profile requested by the environment or vim.g. "off"/"none"/"" mean none.
---@return string|nil
function M.resolve()
	local env = vim.env.LEVIX_PROFILE
	if type(env) == "string" and env ~= "" then
		return normalize(env)
	end
	return normalize(vim.g.levix_profile)
end

--- Activate a profile. Passing nil/""/"off" deactivates the current one.
--- Unknown names notify once and return false; a failing setup is rolled back.
---@param name string|nil
---@return boolean ok
function M.activate(name)
	if name == nil or name == "" or name == "off" then
		M.deactivate()
		return true
	end
	if type(name) ~= "string" then
		error("profile name must be a string", 2)
	end

	local spec = registry[name]
	if not spec then
		vim.notify_once(
			"LeVIX: unknown profile '" .. name .. "' (available: " .. table.concat(M.names(), ", ") .. ")",
			vim.log.levels.WARN,
			{ title = "LeVIX Profiles" }
		)
		return false
	end

	if active_name == name then
		return true
	end
	if active_name then
		M.deactivate()
	end

	local ok, err = pcall(spec.setup)
	if not ok then
		vim.notify(
			"LeVIX: profile '" .. name .. "' failed to activate: " .. tostring(err),
			vim.log.levels.ERROR,
			{ title = "LeVIX Profiles" }
		)
		if spec.teardown then
			pcall(spec.teardown)
		end
		return false
	end

	active_name = name
	vim.g.levix_active_profile = name
	vim.api.nvim_exec_autocmds("User", { pattern = "LeVIXProfileChanged", data = { profile = name } })
	return true
end

--- Deactivate the active profile and remove everything it installed.
---@return boolean was_active
function M.deactivate()
	if not active_name then
		return false
	end

	local name = active_name
	active_name = nil
	vim.g.levix_active_profile = nil

	local spec = registry[name]
	if spec and spec.teardown then
		local ok, err = pcall(spec.teardown)
		if not ok then
			vim.notify(
				"LeVIX: profile '" .. name .. "' teardown failed: " .. tostring(err),
				vim.log.levels.ERROR,
				{ title = "LeVIX Profiles" }
			)
		end
	end

	vim.api.nvim_exec_autocmds("User", { pattern = "LeVIXProfileChanged", data = { profile = "" } })
	return true
end

--- :LeVIXProfile [name|off]. Bare command reports the active profile.
function M.register_command()
	if vim.fn.exists(":LeVIXProfile") == 2 then
		return
	end
	vim.api.nvim_create_user_command("LeVIXProfile", function(opts)
		local arg = vim.trim(opts.args or "")
		if arg == "" then
			vim.notify(
				"LeVIX profile: " .. (active_name or "none") .. " (available: " .. table.concat(M.names(), ", ") .. ")",
				vim.log.levels.INFO,
				{ title = "LeVIX Profiles" }
			)
			return
		end
		M.activate(arg)
	end, {
		nargs = "?",
		complete = function(lead)
			local candidates = M.names()
			candidates[#candidates + 1] = "off"
			return vim.tbl_filter(function(candidate)
				return vim.startswith(candidate, lead)
			end, candidates)
		end,
		desc = "Activate a LeVIX profile (off deactivates)",
	})
end

--- Startup entry point: register built-ins, install the command, and honour
--- the requested profile. Safe to call more than once.
function M.setup()
	if setup_done then
		return
	end
	setup_done = true

	for name, module in pairs(BUILTINS) do
		if not registry[name] then
			M.register(name, lazy_spec(module))
		end
	end
	M.register_command()

	local requested = M.resolve()
	if requested then
		M.activate(requested)
	end
end

return M
