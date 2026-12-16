-- Per-user cpp-overkill state in stdpath("state").
-- Only preset/kind/target are persisted; build artifacts never live here.

local M = {}

M.path = vim.fs.joinpath(vim.fn.stdpath("state"), "levix", "cpp_state.json")

local function empty()
	return { version = 1, projects = {} }
end

local function legacy_path()
	return M.legacy_path or vim.fs.joinpath(vim.fs.dirname(M.path), "cpp-overkill.json")
end

local function read_state_file(path)
	if vim.fn.filereadable(path) == 0 then
		return nil, false
	end
	local ok, lines = pcall(vim.fn.readfile, path)
	if not ok or #lines == 0 then
		return nil, true
	end
	local ok_decode, data = pcall(vim.json.decode, table.concat(lines, "\n"))
	if not ok_decode or type(data) ~= "table" or type(data.projects) ~= "table" then
		return nil, true
	end
	data.version = data.version or 1
	return data, true
end

local function migrate(current, current_exists)
	local old_path = legacy_path()
	if old_path == M.path then
		return current
	end
	local legacy, legacy_exists = read_state_file(old_path)
	if not legacy_exists or not legacy then
		return current
	end
	-- Never overwrite a corrupt or unreadable cpp_state.json silently.
	if current_exists and not current then
		return nil
	end

	local target = current or empty()
	local changed = not current_exists
	for root, entry in pairs(legacy.projects) do
		if target.projects[root] == nil and type(entry) == "table" then
			target.projects[root] = vim.deepcopy(entry)
			changed = true
		end
	end

	if not changed then
		pcall(vim.fn.delete, old_path)
		return target
	end
	if M.save(target) then
		pcall(vim.fn.delete, old_path)
	end
	return target
end

--- Read the state file, migrating legacy cpp-overkill.json safely if present.
---@return table { version: integer, projects: table<string, table> }
function M.load()
	local current, exists = read_state_file(M.path)
	local data = migrate(current, exists)
	if not data then
		return empty()
	end
	data.version = data.version or 1
	return data
end

---@param data table
---@return boolean ok
function M.save(data)
	local dir = vim.fs.dirname(M.path)
	local ok_mkdir = pcall(vim.fn.mkdir, dir, "p")
	if not ok_mkdir then
		return false
	end
	local ok_write = pcall(vim.fn.writefile, vim.split(vim.json.encode(data), "\n", { plain = true }), M.path)
	return ok_write
end

---@param root string
---@return table entry (may be empty)
function M.get(root)
	local data = M.load()
	return data.projects[root] or {}
end

--- Persist the complete context for `root`; absent/empty fields are removed.
---@param root string
---@param entry table { preset?: string|nil, kind?: string|nil, target?: string|nil }
---@return boolean ok
function M.set(root, entry)
	local data = M.load()
	local current = {}
	for _, key in ipairs({ "preset", "kind", "target" }) do
		local value = entry[key]
		if type(value) == "string" and value ~= "" then
			current[key] = value
		end
	end
	if next(current) == nil then
		data.projects[root] = nil
	else
		data.projects[root] = current
	end
	return M.save(data)
end

--- Remove all persisted context (tests and :LeVIXProfile teardown helpers).
function M.reset()
	pcall(vim.fn.delete, M.path)
end

return M
