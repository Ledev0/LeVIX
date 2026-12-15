-- Shared headless test harness for LeVIX profile tests.
--
-- Contract: every registered test produces exactly one outcome, and skip() is
-- counted as skipped only. `passed + failed + skipped == total` is checked in
-- summary() and a violation is itself a failure.
--
-- Usage:
--   local harness = dofile(helpers_dir .. "/harness.lua")
--   harness.test("name", function() harness.eq(actual, expected, "msg") end)
--   harness.skip("tool not installed")           -- inside a test only
--   local ok = harness.summary("suite name")      -- prints, returns bool
--   os.exit(ok and 0 or 1)
--
-- Use harness.new() for an isolated counter set (the self-test needs that).

local M = {}

-- Unique sentinel: only errors carrying this key are treated as skips. A plain
-- error({ skip = true }) from user code stays a failure.
local SKIP = {}

local function new_instance()
	local T = {
		passed = 0,
		failed = 0,
		skipped = 0,
		total = 0,
		names = {},
		failures = {},
		skips = {},
	}

	local function test(name, fn)
		T.total = T.total + 1
		if T.names[name] then
			T.failed = T.failed + 1
			T.failures[#T.failures + 1] = name .. ": duplicate test name"
			print("FAIL " .. name .. "\n     duplicate test name")
			return
		end
		T.names[name] = true

		local ok, err = pcall(fn)
		if ok then
			T.passed = T.passed + 1
			print("ok   " .. name)
		elseif type(err) == "table" and err[SKIP] then
			T.skipped = T.skipped + 1
			T.skips[#T.skips + 1] = { name = name, reason = err.reason }
			print("skip " .. name .. (err.reason and (" (" .. tostring(err.reason) .. ")") or ""))
		else
			T.failed = T.failed + 1
			T.failures[#T.failures + 1] = name .. ": " .. tostring(err)
			print("FAIL " .. name .. "\n     " .. tostring(err))
		end
	end

	local function skip(reason)
		error({ [SKIP] = true, reason = reason }, 0)
	end

	local function eq(actual, expected, msg)
		if actual ~= expected then
			error(
				string.format("%sexpected %s, got %s", msg and (msg .. ": ") or "", vim.inspect(expected), vim.inspect(actual)),
				2
			)
		end
	end

	local function truthy(value, msg)
		if not value then
			error(msg or "expected truthy value", 2)
		end
	end

	local function totals()
		return {
			passed = T.passed,
			failed = T.failed,
			skipped = T.skipped,
			total = T.total,
			failures = vim.deepcopy(T.failures),
			skips = vim.deepcopy(T.skips),
		}
	end

	local function summary(label)
		local accounted = T.passed + T.failed + T.skipped
		print("")
		print(string.format("%s: %d passed, %d failed, %d skipped", label or "tests", T.passed, T.failed, T.skipped))
		for _, failure in ipairs(T.failures) do
			print("  - " .. failure)
		end
		if accounted ~= T.total then
			print(string.format("  - harness accounting: %d outcomes for %d registered tests", accounted, T.total))
			return false
		end
		return T.failed == 0
	end

	return { test = test, skip = skip, eq = eq, truthy = truthy, totals = totals, summary = summary }
end

M.new = new_instance

local default = new_instance()
M.test = default.test
M.skip = default.skip
M.eq = default.eq
M.truthy = default.truthy
M.totals = default.totals
M.summary = default.summary

return M
