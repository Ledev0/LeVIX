-- LeVIX core update tests (headless, real git repositories)
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/core/test_update.lua

vim.g.levix_check_updates = false
local commands = require("core.commands")

local real_notify = vim.notify
local notifications = {}
vim.notify = function(msg, level, opts)
	notifications[#notifications + 1] = { msg = msg, level = level, opts = opts }
end

local T = { passed = 0, failed = 0, skipped = 0, failures = {} }
local temp_dirs = {}

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		T.passed = T.passed + 1
		print("ok   " .. name)
	elseif type(err) == "table" and err.skip then
		T.skipped = T.skipped + 1
	else
		T.failed = T.failed + 1
		T.failures[#T.failures + 1] = name .. ": " .. tostring(err)
		print("FAIL " .. name .. "\n     " .. tostring(err))
	end
end

local function skip(reason)
	error({ skip = true, reason = reason }, 0)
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

local function tmpdir(name)
	local dir = vim.fn.tempname() .. "-" .. name
	vim.fn.mkdir(dir, "p")
	temp_dirs[#temp_dirs + 1] = dir
	return vim.fs.normalize(dir)
end

local function writefile(path, lines)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
end

local function readfile(path)
	return table.concat(vim.fn.readfile(path), "\n")
end

local function run_git(cwd, args)
	local cmd = { "git" }
	if cwd then
		vim.list_extend(cmd, { "-C", cwd })
	end
	vim.list_extend(cmd, args)
	local output = vim.fn.system(cmd)
	if vim.v.shell_error ~= 0 then
		error(string.format("git %s failed:\n%s", table.concat(args, " "), output), 2)
	end
	return vim.trim(output)
end

local function wait_for(predicate, label)
	truthy(vim.wait(15000, predicate, 25), (label or "async git operation") .. " timed out")
end

local function has_notification(fragment)
	for _, note in ipairs(notifications) do
		if note.msg:find(fragment, 1, true) then
			return true
		end
	end
	return false
end

local function notifications_matching(fragment)
	local found = {}
	for _, note in ipairs(notifications) do
		if note.msg:find(fragment, 1, true) then
			found[#found + 1] = note
		end
	end
	return found
end

if vim.fn.executable("git") == 0 then
	print("skip update tests (git not installed)")
	print("LeVIX update tests: 0 passed, 0 failed, 1 skipped")
	vim.notify = real_notify
	return
end

local root = tmpdir("update")
local origin = root .. "/origin.git"
local seed = root .. "/seed repo"
local clone = root .. "/config with space"

run_git(nil, { "init", "--bare", "--initial-branch=main", origin })
run_git(origin, { "symbolic-ref", "HEAD", "refs/heads/main" })
run_git(nil, { "clone", origin, seed })
run_git(seed, { "config", "user.name", "LeVIX Test" })
run_git(seed, { "config", "user.email", "levix@example.com" })
writefile(seed .. "/app.txt", { "one" })
run_git(seed, { "add", "." })
run_git(seed, { "commit", "-m", "initial" })
run_git(seed, { "push", "origin", "main" })

run_git(nil, { "clone", "--branch", "main", origin, clone })
run_git(clone, { "config", "user.name", "LeVIX Test" })
run_git(clone, { "config", "user.email", "levix@example.com" })

test("feature branch update aborts without merging origin/main", function()
	run_git(clone, { "switch", "-c", "feature" })
	writefile(clone .. "/feature.txt", { "feature work" })
	run_git(clone, { "add", "." })
	run_git(clone, { "commit", "-m", "feature work" })
	local feature_head = run_git(clone, { "rev-parse", "HEAD" })

	writefile(seed .. "/app.txt", { "two" })
	run_git(seed, { "add", "." })
	run_git(seed, { "commit", "-m", "advance main" })
	run_git(seed, { "push", "origin", "main" })

	notifications = {}
	local done, ok, details = false, nil, nil
	commands.update_core(function(result, info)
		ok, details, done = result, info, true
	end, { config = clone })
	wait_for(function()
		return done
	end, "feature update")

	eq(ok, false, "update must abort on a feature branch")
	eq(details and details.reason, "not-main")
	eq(run_git(clone, { "rev-parse", "--abbrev-ref", "HEAD" }), "feature")
	eq(run_git(clone, { "rev-parse", "HEAD" }), feature_head, "feature HEAD must not move")
	eq(readfile(clone .. "/app.txt"), "one", "origin/main must not be merged into the feature branch")
	truthy(has_notification("not main"), "abort must notify that the branch is not main")
end)

test("main branch update fast-forwards from origin", function()
	run_git(clone, { "switch", "main" })
	local origin_head = run_git(seed, { "rev-parse", "HEAD" })

	notifications = {}
	local done, ok = false, nil
	commands.update_core(function(result)
		ok, done = result, true
	end, { config = clone })
	wait_for(function()
		return done
	end, "main update")

	eq(ok, true, "main update must succeed")
	eq(run_git(clone, { "rev-parse", "HEAD" }), origin_head, "main must fast-forward to origin/main")
	eq(readfile(clone .. "/app.txt"), "two")
	truthy(has_notification("updated"), "successful fast-forward must notify")
end)

test("startup update check skips non-main branches", function()
	run_git(clone, { "switch", "feature" })
	writefile(seed .. "/app.txt", { "three" })
	run_git(seed, { "add", "." })
	run_git(seed, { "commit", "-m", "advance main again" })
	run_git(seed, { "push", "origin", "main" })

	notifications = {}
	local done, ok, details = false, nil, nil
	commands.check_for_updates({
		config = clone,
		on_done = function(result, info)
			ok, details, done = result, info, true
		end,
	})
	wait_for(function()
		return done
	end, "off-main startup check")

	eq(ok, false)
	eq(details and details.skipped, true, "off-main check must be skipped")
	eq(#notifications_matching("New updates available"), 0, "feature branch must not report main updates")
end)

test("startup update check compares main against origin/main", function()
	run_git(clone, { "switch", "main" })

	notifications = {}
	local done, ok, details = false, nil, nil
	commands.check_for_updates({
		config = clone,
		on_done = function(result, info)
			ok, details, done = result, info, true
		end,
	})
	wait_for(function()
		return done
	end, "main startup check")

	eq(ok, true)
	eq(details and details.count, 1, "one commit behind origin/main expected")
	truthy(has_notification("New updates available"), "main must report available updates")
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end
vim.notify = real_notify
print("")
print(string.format("LeVIX update tests: %d passed, %d failed, %d skipped", T.passed, T.failed, T.skipped))
for _, failure in ipairs(T.failures) do
	print("  - " .. failure)
end
