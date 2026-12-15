-- cpp-overkill profile skeleton (P1).
--
-- Later phases add presets, build kinds, clangd tuning, debugging, tests,
-- analysis and scaffolding. This module only owns its hooks: everything it
-- installs must be removable by teardown(), because the inactive-profile gate
-- asserts that no trace of an inactive profile remains.

local M = {}

local state = {
	group = nil,
	commands = {}, -- user commands created by setup()
	keymaps = {}, -- { bufnr = integer, modes = string[], lhs = string }
	buffers = {}, -- bufnr -> true
}

-- Commands that exist only while the profile is active.
local COMMANDS = {
	{
		name = "LeVIXCppDoctor",
		desc = "C++ Overkill: tool versions, missing tools and install hints",
		run = function()
			require("core.levix.profiles.cpp_overkill.doctor").open()
		end,
	},
}

local function on_filetype(args)
	state.buffers[args.buf] = true
	vim.b[args.buf].levix_cpp_profile = true
end

--- Install the profile hooks. Called by the profile framework on activation.
function M.setup()
	state.group = vim.api.nvim_create_augroup("LeVIXCppOverkill", { clear = true })
	vim.api.nvim_create_autocmd("FileType", {
		group = state.group,
		pattern = { "c", "cpp", "cmake" },
		callback = on_filetype,
		desc = "LeVIX cpp-overkill: per-buffer setup",
	})
	for _, command in ipairs(COMMANDS) do
		vim.api.nvim_create_user_command(command.name, command.run, { desc = command.desc })
		state.commands[#state.commands + 1] = command.name
	end
end

--- Create a buffer-local keymap owned by the profile. Teardown removes it.
---@param bufnr integer
---@param mode string|string[]
---@param lhs string
---@param rhs string|fun()
---@param opts? table
function M.track_buffer_keymap(bufnr, mode, lhs, rhs, opts)
	local modes = type(mode) == "table" and mode or { mode }
	local map_opts = vim.tbl_extend("force", { silent = true }, opts or {})
	map_opts.buffer = bufnr
	for _, single in ipairs(modes) do
		vim.keymap.set(single, lhs, rhs, map_opts)
	end
	state.keymaps[#state.keymaps + 1] = { bufnr = bufnr, modes = modes, lhs = lhs }
end

local function clear_keymaps()
	for _, map in ipairs(state.keymaps) do
		if vim.api.nvim_buf_is_valid(map.bufnr) then
			for _, mode in ipairs(map.modes) do
				pcall(vim.api.nvim_buf_del_keymap, map.bufnr, mode, map.lhs)
			end
		end
	end
	state.keymaps = {}
end

local function clear_buffers()
	for bufnr in pairs(state.buffers) do
		if vim.api.nvim_buf_is_valid(bufnr) then
			pcall(function()
				vim.b[bufnr].levix_cpp_profile = nil
			end)
		end
	end
	state.buffers = {}
end

--- Remove every hook this profile installed. Safe to call when not set up.
function M.teardown()
	for _, name in ipairs(state.commands) do
		pcall(vim.api.nvim_del_user_command, name)
	end
	state.commands = {}
	if state.group then
		pcall(vim.api.nvim_del_augroup_by_id, state.group)
		state.group = nil
	end
	clear_keymaps()
	clear_buffers()
end

return M
