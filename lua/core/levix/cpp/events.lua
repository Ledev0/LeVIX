-- LeVIX C++ — lifecycle events
-- Profile-agnostic User autocmd emitters for build/configure/test completion.
--
-- Payloads copy the effective operation paths verbatim; this module never
-- normalizes or rewrites them.
--
-- Emitter failures are isolated from callers: payload construction, dispatch
-- and fallback notification are each pcall-protected, so an emitter problem
-- cannot alter a build result, hold the operation lock or suppress on_done.
--
-- Contract:
--   LeVIXCppConfigured: { root, build_dir, configure_preset?, internal }
--   LeVIXCppBuilt: { root, build_dir, project_kind, ok,
--                    configure_preset?, build_preset?, source?, exit_code? }
--   LeVIXCppTestsFinished: { root, build_dir, ok, exit_code? }
--     Forward contract for the P8 test runner; no current operation emits it.

local M = {}

local function report_failure(event, err)
	pcall(function()
		vim.notify(
			"LeVIX: " .. event .. " event failed: " .. tostring(err),
			vim.log.levels.ERROR,
			{ title = "LeVIX C++" }
		)
	end)
end

local function emit(event, info, fields)
	local ok, err = pcall(function()
		local data = {}
		for _, field in ipairs(fields) do
			data[field] = info[field]
		end
		vim.api.nvim_exec_autocmds("User", { pattern = event, data = data })
	end)
	if not ok then
		report_failure(event, err)
	end
end

--- Emit LeVIXCppConfigured after a successful CMake configure.
---@param info table { root, build_dir, configure_preset?, internal }
function M.configured(info)
	emit("LeVIXCppConfigured", info, { "root", "build_dir", "configure_preset", "internal" })
end

--- Emit LeVIXCppBuilt for the terminal result of an accepted build attempt.
---@param info table { root, build_dir, project_kind, ok,
---   configure_preset?, build_preset?, source?, exit_code? }
function M.built(info)
	emit("LeVIXCppBuilt", info, {
		"root",
		"build_dir",
		"project_kind",
		"ok",
		"configure_preset",
		"build_preset",
		"source",
		"exit_code",
	})
end

--- Emit LeVIXCppTestsFinished on terminal completion of an accepted test run.
--- P8 owns the runner and must call this exactly once on completion, including
--- nonzero test failures, and never for rejected/preflight-cancelled runs.
---@param info table { root, build_dir, ok, exit_code? }
function M.tests_finished(info)
	emit("LeVIXCppTestsFinished", info, { "root", "build_dir", "ok", "exit_code" })
end

return M
