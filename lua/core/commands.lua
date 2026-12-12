-- Import the newweb module
local newweb = require("core.levix.newweb")

local M = {}

local function notify(msg, level, opts)
	vim.notify("LeVIX: " .. msg, level or vim.log.levels.INFO, opts or { title = "LeVIX" })
end

local function git_text(lines)
	return table.concat(lines or {}, "\n")
end

local function first_line(text)
	return text:match("[^\n]+") or ""
end

--- Run git with an argv list (never a shell string) against a config dir.
---@param config string repository directory
---@param args string[] git arguments
---@param on_done fun(code: integer, stdout: string[], stderr: string[])
---@return integer job id (-1 on spawn failure)
local function run_git(config, args, on_done)
	local cmd = { "git", "-C", config }
	vim.list_extend(cmd, args)
	local stdout, stderr = {}, {}

	local function append(tbl)
		return function(_, data)
			for _, line in ipairs(data or {}) do
				if line ~= "" then
					tbl[#tbl + 1] = line
				end
			end
		end
	end

	-- nvim 0.12 raises E475 for a missing executable, so guard the spawn.
	local ok, job = pcall(vim.fn.jobstart, cmd, {
		stdout_buffered = true,
		stderr_buffered = true,
		on_stdout = append(stdout),
		on_stderr = append(stderr),
		on_exit = function(_, code)
			vim.schedule(function()
				on_done(code, stdout, stderr)
			end)
		end,
	})
	if not ok or type(job) ~= "number" or job <= 0 then
		vim.schedule(function()
			on_done(-1, stdout, stderr)
		end)
		return -1
	end
	return job
end

--- Pull LeVIX core updates. Refuses to merge on a non-main branch.
---@param on_done? fun(ok: boolean, info?: table)
---@param opts? table { config?: string } override the config repository (tests)
function M.update_core(on_done, opts)
	on_done = on_done or function() end
	opts = opts or {}
	local config = opts.config or vim.fn.stdpath("config")

	run_git(config, { "rev-parse", "--abbrev-ref", "HEAD" }, function(code, out, err)
		if code ~= 0 then
			notify(
				"cannot determine the current git branch in "
					.. config
					.. ": "
					.. first_line(git_text(err)),
				vim.log.levels.ERROR,
				{ title = "LeVIX Update" }
			)
			on_done(false, { reason = "branch" })
			return
		end

		local branch = vim.trim(git_text(out))
		if branch ~= "main" then
			notify(
				string.format(
					"core update aborted — current branch '%s' is not main. Switch to main and retry.",
					branch
				),
				vim.log.levels.WARN,
				{ title = "LeVIX Update" }
			)
			on_done(false, { branch = branch, reason = "not-main" })
			return
		end

		run_git(config, { "pull", "--ff-only", "origin", "main" }, function(pull_code, pull_out, pull_err)
			local output = git_text(pull_out) .. git_text(pull_err)
			if pull_code ~= 0 then
				notify(
					"git pull --ff-only failed (exit " .. pull_code .. "): " .. first_line(output),
					vim.log.levels.ERROR,
					{ title = "LeVIX Update" }
				)
				on_done(false, { reason = "pull", output = output })
				return
			end
			if output:find("Already up to date", 1, true) then
				notify("core is already up to date", vim.log.levels.INFO, { title = "LeVIX Update" })
				on_done(true, { updated = false, output = output })
			else
				notify("core updated successfully — restart Neovim", vim.log.levels.INFO, { title = "LeVIX Update" })
				on_done(true, { updated = true, output = output })
			end
		end)
	end)
end

--- Startup check: only compare main against origin/main.
---@param opts? table { config?: string, on_done?: fun(ok: boolean, info?: table) }
function M.check_for_updates(opts)
	opts = opts or {}
	local config = opts.config or vim.fn.stdpath("config")
	local on_done = opts.on_done or function() end

	run_git(config, { "rev-parse", "--abbrev-ref", "HEAD" }, function(code, out)
		if code ~= 0 then
			on_done(false, { reason = "branch" })
			return
		end

		local branch = vim.trim(git_text(out))
		if branch ~= "main" then
			on_done(false, { branch = branch, skipped = true })
			return
		end

		run_git(config, { "fetch", "origin", "main" }, function(fetch_code)
			if fetch_code ~= 0 then
				on_done(false, { reason = "fetch" })
				return
			end
			run_git(config, { "rev-list", "HEAD..origin/main", "--count" }, function(count_code, count_out)
				if count_code ~= 0 then
					on_done(false, { reason = "rev-list" })
					return
				end
				local count = tonumber(vim.trim(git_text(count_out))) or 0
				if count > 0 then
					notify(
						"✨ New updates available for LeVIX! Run :LeVIXUpdate to pull changes.",
						vim.log.levels.INFO,
						{ title = "LeVIX System", timeout = 10000 }
					)
				end
				on_done(true, { count = count, skipped = false })
			end)
		end)
	end)
end

-- Import the C++ build module (registers :LeVIXCpp* commands + c/cpp keymaps).
-- Guarded: a load error here must not take down the rest of the commands.
local ok_cpp, cpp = pcall(require, "core.levix.cpp")
if ok_cpp then
	pcall(cpp.setup)
else
	vim.notify("LeVIX: C++ module failed to load: " .. tostring(cpp), vim.log.levels.WARN)
end

-- LeVIXUpdate: Update LeVIX core, plugins, and Treesitter
vim.api.nvim_create_user_command("LeVIXUpdate", function()
	print(" [LeVIX] Starting core empire updates...")
	local has_lazy, lazy = pcall(require, "lazy")
	if has_lazy then
		print(" Updating plugins...")
		lazy.sync({ wait = true })
	end

	print(" Updating Treesitter parsers...")
	local has_ts, ts_install = pcall(require, "nvim-treesitter.install")
	if has_ts then
		ts_install.update({ with_sync = true })
	end

	M.update_core()
end, {})

-- LeVIXNewWeb: Scaffold a new frontend project
vim.api.nvim_create_user_command("LeVIXNewWeb", function(opts)
	local project_name = opts.args
	newweb.new_web_project(project_name)
end, { nargs = 1, desc = "Scaffold a new frontend project with HTML, CSS, and JavaScript" })

-- LeVIXTransparency: Toggle transparent background (match host terminal)
vim.api.nvim_create_user_command("LeVIXTransparency", function(opts)
	local transparency = require("core.levix.transparency")
	if opts.args == "on" then
		transparency.enable()
	elseif opts.args == "off" then
		transparency.disable()
	else
		transparency.toggle()
	end
end, {
	nargs = "?",
	complete = function()
		return { "on", "off" }
	end,
	desc = "Toggle transparent background (on/off or bare to toggle)",
})

-- Check for LeVIX updates on startup
if vim.g.levix_check_updates ~= false then
	vim.defer_fn(function()
		M.check_for_updates()
	end, 2000)
end

return M
