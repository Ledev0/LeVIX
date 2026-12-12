-- LeVIX health-check tests (headless, dependency-free)
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/core/test_health.lua

local health = require("core.levix.health")

local T = { passed = 0, failed = 0, skipped = 0, failures = {} }

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		T.passed = T.passed + 1
		print("ok   " .. name)
	else
		T.failed = T.failed + 1
		T.failures[#T.failures + 1] = name .. ": " .. tostring(err)
		print("FAIL " .. name .. "\n     " .. tostring(err))
	end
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

test("tree-sitter CLI is an error with the npm install hint", function()
	local records = {}
	local real_health = vim.health
	local real_executable = vim.fn.executable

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
	vim.fn.executable = function(name)
		return name == "tree-sitter" and 0 or 1
	end

	local ok, err = pcall(health.check)
	vim.health = real_health
	vim.fn.executable = real_executable
	truthy(ok, "health.check raised: " .. tostring(err))

	local found
	for _, record in ipairs(records) do
		if record.kind == "error" and record.msg:find("tree-sitter", 1, true) then
			found = record
			break
		end
	end
	truthy(found, "missing tree-sitter CLI must be reported as an error")
	eq(found.advice and found.advice[1], "npm install -g tree-sitter-cli")
end)

print("")
print(string.format("LeVIX health tests: %d passed, %d failed, %d skipped", T.passed, T.failed, T.skipped))
for _, failure in ipairs(T.failures) do
	print("  - " .. failure)
end
