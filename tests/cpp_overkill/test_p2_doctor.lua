-- P2 test: :LeVIXCppDoctor, profile health section and command teardown.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p2_doctor.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local tools = require("core.levix.profiles.cpp_overkill.tools")

-- Cached probe results used by every rendering test.
local function stub_results()
	tools.results = {
		gcc = { available = true, path = "/usr/bin/gcc", version = "13.2.0" },
		clangd = { available = false },
		cmake = { available = true, path = "/usr/bin/cmake", version = "3.16.0", too_old = true },
		ninja = { available = true, path = "/usr/bin/ninja", spawn_failed = true, error = "ENOEXEC" },
	}
end

local function clear_results()
	tools.results = nil
end

harness.test("the doctor command exists only while the profile is active", function()
	local profiles = require("core.levix.profiles")
	profiles.setup()
	harness.eq(vim.fn.exists(":LeVIXCppDoctor"), 0, "command must not exist while inactive")
	harness.eq(profiles.activate("cpp-overkill"), true, "activation")
	harness.eq(vim.fn.exists(":LeVIXCppDoctor"), 2, "command must exist while active")
	profiles.deactivate()
	harness.eq(vim.fn.exists(":LeVIXCppDoctor"), 0, "command must be removed on teardown")
end)

harness.test("doctor.open renders cached results in a float", function()
	local profiles = require("core.levix.profiles")
	profiles.activate("cpp-overkill")
	stub_results()

	local doctor = require("core.levix.profiles.cpp_overkill.doctor")
	local win = doctor.open()
	harness.truthy(vim.api.nvim_win_is_valid(win), "float must open")
	local lines = table.concat(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), "\n")
	harness.truthy(lines:match("tool doctor") ~= nil, "title line: " .. lines)
	harness.truthy(lines:match("gcc 13%.2%.0") ~= nil, "version line: " .. lines)
	harness.truthy(lines:match("clangd not found") ~= nil, "missing line: " .. lines)
	harness.truthy(lines:match("older than 3%.21") ~= nil, "old tool line: " .. lines)
	harness.truthy(lines:match("ninja found but version probe failed") ~= nil, "probe failure line: " .. lines)
	harness.truthy(lines:match("ENOEXEC") ~= nil, "probe failure detail: " .. lines)
	harness.truthy(lines:match("install:") ~= nil, "install advice: " .. lines)
	vim.api.nvim_win_close(win, true)

	clear_results()
	profiles.deactivate()
end)

harness.test("doctor.open updates asynchronously when the probe finishes", function()
	local profiles = require("core.levix.profiles")
	profiles.activate("cpp-overkill")
	clear_results()

	-- Deterministic async probe: results land on the next event-loop tick.
	local real_probe_all = tools.probe_all
	tools.probe_all = function(cb)
		vim.schedule(function()
			stub_results()
			cb(tools.results)
		end)
	end

	local doctor = require("core.levix.profiles.cpp_overkill.doctor")
	local win = doctor.open()
	local buf = vim.api.nvim_win_get_buf(win)
	local first = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
	harness.truthy(first:match("Probing tools") ~= nil, "probe placeholder: " .. first)

	harness.truthy(
		vim.wait(5000, function()
			if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_win_is_valid(win) then
				return true
			end
			local lines = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
			return lines:match("gcc 13%.2%.0") ~= nil and lines:match("install:") ~= nil
		end, 20),
		"doctor never rendered probe results"
	)
	if vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_win_close(win, true)
	end

	tools.probe_all = real_probe_all
	clear_results()
	profiles.deactivate()
end)

harness.test("health.check reports every tool with status and advice", function()
	local profiles = require("core.levix.profiles")
	profiles.activate("cpp-overkill")
	stub_results()

	local records = {}
	local real_health = vim.health
	vim.health = {
		start = function(section)
			records[#records + 1] = { kind = "start", msg = section }
		end,
		ok = function(msg)
			records[#records + 1] = { kind = "ok", msg = msg }
		end,
		warn = function(msg, advice)
			records[#records + 1] = { kind = "warn", msg = msg, advice = advice }
		end,
		error = function(msg, advice)
			records[#records + 1] = { kind = "error", msg = msg, advice = advice }
		end,
		info = function(msg)
			records[#records + 1] = { kind = "info", msg = msg }
		end,
	}

	local ok, err = pcall(require("core.levix.profiles.cpp_overkill.health").check)
	vim.health = real_health
	clear_results()
	profiles.deactivate()

	harness.truthy(ok, "health.check raised: " .. tostring(err))

	local start, gcc_line, missing_line, old_line, failed_line
	for _, record in ipairs(records) do
		if record.kind == "start" and record.msg:match("C%+%+ Overkill") then
			start = record
		end
		if record.kind == "ok" and record.msg:match("gcc 13%.2%.0") then
			gcc_line = record
		end
		if record.msg:match("clangd not found") then
			missing_line = record
		end
		if record.msg:match("cmake 3%.16%.0") and record.msg:match("older than") then
			old_line = record
		end
		if record.kind == "warn" and record.msg:match("ninja found but version probe failed") then
			failed_line = record
		end
	end
	harness.truthy(start ~= nil, "health must open the tool section")
	harness.truthy(gcc_line ~= nil, "present tool reported as ok")
	harness.truthy(missing_line ~= nil and missing_line.advice ~= nil, "missing tool has install advice")
	harness.truthy(old_line ~= nil and old_line.advice ~= nil, "old tool has install advice")
	harness.truthy(failed_line ~= nil and failed_line.msg:match("ENOEXEC") ~= nil, "probe failure is a warning")
end)

local ok = harness.summary("P2 doctor tests")
os.exit(ok and 0 or 1)
