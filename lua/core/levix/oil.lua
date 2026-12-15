-- LeVIX Oil integration: one persistent explorer sidebar shared by <leader>o
-- and :LeVIXNewWeb. The plugin is only required when a function is called so
-- core modules stay loadable without Oil installed.

local M = {}

local WIDTH = 34

--- Window currently showing an Oil buffer, if any.
---@return integer|nil
function M.find()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if vim.api.nvim_win_is_valid(win) and vim.bo[vim.api.nvim_win_get_buf(win)].filetype == "oil" then
			return win
		end
	end
	return nil
end

--- Open (or focus) the left explorer sidebar at `dir`.
---@param dir? string directory to browse (nil keeps Oil's default)
---@return integer window id of the sidebar
function M.open(dir)
	local oil = require("oil")
	local existing = M.find()
	if existing then
		vim.api.nvim_set_current_win(existing)
		oil.open(dir)
		return existing
	end

	vim.cmd("topleft vsplit")
	vim.cmd("vertical resize " .. WIDTH)
	local win = vim.api.nvim_get_current_win()
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	oil.open(dir)
	return win
end

--- Close the sidebar and remove its split. Never closes the last window.
---@return boolean closed
function M.close()
	local win = M.find()
	if not win then
		return false
	end
	if vim.api.nvim_get_current_win() == win then
		require("oil").close()
	end
	if vim.api.nvim_win_is_valid(win) and #vim.api.nvim_list_wins() > 1 then
		vim.api.nvim_win_close(win, true)
		return true
	end
	return false
end

--- Toggle the sidebar from anywhere.
---@param dir? string directory used when opening
function M.toggle(dir)
	if M.find() then
		M.close()
	else
		M.open(dir)
	end
end

return M
