-- LeVIX Dynamic Theme
-- Local colorscheme `dynamic` is generated from the current wallpaper palette
-- by ~/.config/theme/generate.py (colors/dynamic.lua). Reloads it live when
-- the generated file changes, and exposes `:LeVIXDynamic`.

local M = {}

local function cache_path()
	return vim.fn.stdpath("config") .. "/.levix_theme_cache"
end

function M.reload()
	if vim.g.colors_name ~= "dynamic" then
		return
	end
	local ok, err = pcall(vim.cmd, "colorscheme dynamic")
	if not ok then
		vim.notify("Dynamic theme reload failed: " .. tostring(err), vim.log.levels.WARN)
	end
end

function M.select()
	local ok, err = pcall(vim.cmd, "colorscheme dynamic")
	if not ok then
		vim.notify("Dynamic theme unavailable: " .. tostring(err), vim.log.levels.WARN)
		return
	end
	local file = io.open(cache_path(), "w")
	if file then
		file:write("dynamic")
		file:close()
	end
end

function M.setup()
	vim.api.nvim_create_user_command("LeVIXDynamic", function()
		M.select()
	end, { desc = "Use wallpaper-derived Dynamic theme" })

	local target = vim.fn.stdpath("config") .. "/colors/dynamic.lua"
	local scheduled = false
	local function schedule_reload()
		if scheduled then
			return
		end
		scheduled = true
		vim.defer_fn(function()
			scheduled = false
			if vim.fn.filereadable(target) == 1 then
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
		handle:start(vim.fn.stdpath("config") .. "/colors", {}, vim.schedule_wrap(function(err, filename)
			if err or not filename then
				return
			end
			if filename == "dynamic.lua" then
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
