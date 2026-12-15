-- :checkhealth section for the cpp-overkill profile.
-- Only reached while the profile is active (the core health check guards it).

local M = {}

function M.check()
	vim.health.start("LeVIX — C++ Overkill Tools")
	local ok, tools = pcall(require, "core.levix.profiles.cpp_overkill.tools")
	if not ok then
		vim.health.error("cpp-overkill tools module failed to load: " .. tostring(tools))
		return
	end
	local ok_check, err = pcall(tools.health)
	if not ok_check then
		vim.health.error("cpp-overkill tool report failed: " .. tostring(err))
	end
end

return M
