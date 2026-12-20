-- :LeVIXCppDoctor — asynchronous tool report in a floating window.
-- Never blocks: while the probe runs the float shows progress, then updates.

local M = {}

local WIDTH = 78

local function tools_module()
	return require("core.levix.profiles.cpp_overkill.tools")
end

local function geometry(height)
	local available = math.max(vim.o.lines - 4, 5)
	height = math.min(math.max(height, 3), available)
	return {
		relative = "editor",
		row = math.max(math.floor((vim.o.lines - height) / 2), 0),
		col = math.max(math.floor((vim.o.columns - WIDTH) / 2), 0),
		width = WIDTH,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " C++ Overkill — Tools ",
	}
end

local function render(tools, rows)
	local tags = { ok = "ok  ", warn = "warn", error = "err ", info = "info" }
	local lines = { "C++ Overkill — tool doctor", "" }
	for _, row in ipairs(rows) do
		lines[#lines + 1] = string.format("%s  %s", tags[row.status] or "info", tools.describe(row))
		if row.status ~= "ok" and (not row.available or row.too_old) then
			lines[#lines + 1] = "      install: " .. tools.install_hint(row)
		end
	end
	lines[#lines + 1] = ""
	lines[#lines + 1] = "q or <Esc> closes · :LeVIXCppDoctor refreshes after tools change"
	return lines
end

local function set_lines(win, buf, lines)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	vim.bo[buf].modifiable = true
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	if vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_win_set_config(win, geometry(#lines))
	end
end

local function open_float(lines)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	local win = vim.api.nvim_open_win(buf, true, geometry(#lines))
	vim.bo[buf].modifiable = false
	vim.bo[buf].bufhidden = "wipe"
	local function close()
		pcall(vim.api.nvim_win_close, win, true)
	end
	vim.keymap.set("n", "q", close, { buffer = buf, desc = "Close tool doctor" })
	vim.keymap.set("n", "<Esc>", close, { buffer = buf, desc = "Close tool doctor" })
	return win, buf
end

--- Open the doctor. Returns the window id of the float.
---@return integer win
function M.open()
	local tools = tools_module()
	if tools.results then
		local win = open_float(render(tools, tools.rows(tools.results)))
		return win
	end

	local win, buf = open_float({ "C++ Overkill — tool doctor", "", "Probing tools…" })
	tools.probe_all(function(results)
		set_lines(win, buf, render(tools, tools.rows(results)))
	end)
	return win
end

return M
