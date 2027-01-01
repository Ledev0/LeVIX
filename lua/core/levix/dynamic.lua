-- LeVIX Dynamic Theme
-- Wallpaper-derived colorschemes `dynamic-dark` and `dynamic-light` are
-- generated from the current palette by ~/.config/theme/generate.py
-- (colors/dynamic-dark.lua, colors/dynamic-light.lua). Reloads the active
-- variant live when the generated files change, and exposes
-- `:LeVIXDynamic [dark|light]`, `:LeVIXDynamicDark`, `:LeVIXDynamicLight`,
-- and `:LeVIXDynamicToggle`.

local M = {}

local variants = {
	dark = "dynamic-dark",
	light = "dynamic-light",
}

local by_name = {
	["dynamic-dark"] = "dark",
	["dynamic-light"] = "light",
}

local function cache_path()
	return vim.fn.stdpath("config") .. "/.levix_theme_cache"
end

local function save_theme(name)
	local file = io.open(cache_path(), "w")
	if file then
		file:write(name)
		file:close()
	end
end

local function current_variant()
	return by_name[vim.g.colors_name or ""]
end

function M.reload()
	local name = vim.g.colors_name
	if not by_name[name] then
		return
	end
	local ok, err = pcall(vim.cmd, "colorscheme " .. name)
	if not ok then
		vim.notify("Dynamic theme reload failed: " .. tostring(err), vim.log.levels.WARN)
	end
end

function M.select(mode)
	mode = (mode or "dark"):lower()
	local name = variants[mode]
	if not name then
		vim.notify("Unknown Dynamic mode: " .. mode .. " (use dark or light)", vim.log.levels.WARN)
		return
	end
	local ok, err = pcall(vim.cmd, "colorscheme " .. name)
	if not ok then
		vim.notify("Dynamic theme unavailable: " .. tostring(err), vim.log.levels.WARN)
		return
	end
	save_theme(name)
end

function M.toggle()
	M.select(current_variant() == "dark" and "light" or "dark")
end

function M.setup()
	vim.api.nvim_create_user_command("LeVIXDynamic", function(opts)
		M.select(opts.args ~= "" and opts.args or "dark")
	end, {
		nargs = "?",
		complete = function()
			return { "dark", "light" }
		end,
		desc = "Use wallpaper-derived Dynamic theme (dark or light)",
	})
	vim.api.nvim_create_user_command("LeVIXDynamicDark", function()
		M.select("dark")
	end, { desc = "Use wallpaper-derived Dynamic dark theme" })
	vim.api.nvim_create_user_command("LeVIXDynamicLight", function()
		M.select("light")
	end, { desc = "Use wallpaper-derived Dynamic light theme" })
	vim.api.nvim_create_user_command("LeVIXDynamicToggle", function()
		M.toggle()
	end, { desc = "Toggle wallpaper-derived Dynamic dark/light theme" })

	local colors_dir = vim.fn.stdpath("config") .. "/colors"
	local scheduled = false
	local function schedule_reload()
		if scheduled then
			return
		end
		scheduled = true
		vim.defer_fn(function()
			scheduled = false
			local name = vim.g.colors_name
			if by_name[name] and vim.fn.filereadable(colors_dir .. "/" .. name .. ".lua") == 1 then
				M.reload()
			end
		end, 150)
	end

	local uv = vim.uv or vim.loop
	local handle = uv.new_fs_event()
	if not handle then
		return
	end
	local ok = pcall(function()
		handle:start(colors_dir, {}, vim.schedule_wrap(function(err, filename)
			if err or not filename then
				return
			end
			if filename == "dynamic-dark.lua" or filename == "dynamic-light.lua" then
				schedule_reload()
			end
		end))
	end)
	if not ok then
		pcall(function()
			handle:close()
		end)
		return
	end
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = vim.api.nvim_create_augroup("LeVIXDynamicTheme", { clear = true }),
		callback = function()
			pcall(function()
				handle:stop()
				handle:close()
			end)
		end,
	})
end

return M
