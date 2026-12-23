-- P3-R3 test: C++ event lifecycle emitters, ordering and fault isolation.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p3_events.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")
local fx = dofile(helpers .. "/fixtures.lua")

local build = require("core.levix.cpp.build")
local events = require("core.levix.cpp.events")
local cpp = require("core.levix.cpp")
local runner = require("core.levix.runner")
local debug = require("core.levix.cpp.debug")
local context = require("core.levix.profiles.cpp_overkill.context")
local state = require("core.levix.profiles.cpp_overkill.state")
local tools = require("core.levix.profiles.cpp_overkill.tools")

local temp_dirs = {}
local cache_paths = {}

local function tmpdir(name)
	local dir = vim.fs.normalize(vim.fn.tempname() .. "-" .. name)
	vim.fn.mkdir(dir, "p")
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

local function write_file(path, lines)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
end

local function cache_path(source)
	local hash = vim.fn.sha256(source):sub(1, 16)
	return vim.fn.stdpath("cache") .. "/levix/cpp/" .. hash
end

local function cmake_project(name, existing_cache)
	local root = tmpdir(name)
	write_file(root .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.21)",
		"project(levix_events CXX)",
	})
	if existing_cache then
		write_file(root .. "/build/CMakeCache.txt", { "# cache" })
		write_file(root .. "/build/compile_commands.json", { "[]" })
	end
	return root
end

local function cleanup_windows()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
		if ok and cfg.relative ~= "" then
			pcall(vim.api.nvim_win_close, win, true)
		end
	end
end

local function with_patch(tbl, key, replacement, fn)
	local real = tbl[key]
	tbl[key] = replacement
	local ok, err = pcall(fn)
	tbl[key] = real
	if not ok then
		error(err, 0)
	end
end

local function with_executables(results, fn)
	local real = vim.fn.executable
	with_patch(vim.fn, "executable", function(name)
		if results[name] ~= nil then
			return results[name]
		end
		return real(name)
	end, fn)
end

local function with_run_cmd(stub, fn)
	with_patch(build, "run_cmd", stub, fn)
end

local listener_seq = 0
local function with_user_listener(event, callback, fn)
	listener_seq = listener_seq + 1
	local group = vim.api.nvim_create_augroup("LeVIXTestP3EventsOne" .. listener_seq, { clear = true })
	vim.api.nvim_create_autocmd("User", {
		group = group,
		pattern = event,
		callback = callback,
	})
	local ok, err = pcall(fn)
	vim.api.nvim_del_augroup_by_id(group)
	if not ok then
		error(err, 0)
	end
end

local function wait_for(predicate, timeout, label)
	local ok = vim.wait(timeout, predicate, 10)
	harness.truthy(ok, (label or "async operation") .. " timed out")
end

local real_notify = vim.notify
local notifications = {}
vim.notify = function(msg, level, opts)
	notifications[#notifications + 1] = { msg = tostring(msg), level = level, opts = opts }
end

local function clear_notifications()
	notifications = {}
end

local function has_notification(needle)
	for _, note in ipairs(notifications) do
		if note.msg:find(needle, 1, true) then
			return true
		end
	end
	return false
end

local seen = {}
local watched = {
	"LeVIXCppConfigured",
	"LeVIXCppBuilt",
	"LeVIXCppTestsFinished",
	"LeVIXCppContextChanged",
}
local watch_group = vim.api.nvim_create_augroup("LeVIXTestP3EventsWatch", { clear = true })
for _, event_name in ipairs(watched) do
	vim.api.nvim_create_autocmd("User", {
		group = watch_group,
		pattern = event_name,
		callback = function(args)
			seen[#seen + 1] = {
				event = event_name,
				data = args.data,
				building = build.building,
			}
		end,
	})
end

local function clear_seen()
	seen = {}
end

local function event_names()
	local names = {}
	for _, item in ipairs(seen) do
		names[#names + 1] = item.event
	end
	return table.concat(names, ",")
end

local function test(name, fn)
	harness.test(name, function()
		local ok, err = pcall(fn)
		cleanup_windows()
		if not ok then
			error(err, 0)
		end
	end)
end

-- ── Configured ──────────────────────────────────────────────────────────────

test("standalone configure emits Configured after lock release and before on_done", function()
	clear_seen()
	local root = tmpdir("evt-configure")
	local build_dir = root .. "/custom-build"
	local order = {}
	local done, result = false, nil

	with_executables({ cmake = 1, ninja = 0 }, function()
		with_user_listener("LeVIXCppConfigured", function()
			order[#order + 1] = build.building and "event:locked" or "event:unlocked"
		end, function()
			with_run_cmd(function(cmd, _, cb)
				harness.eq(cmd[1], "cmake", "configure must spawn cmake")
				order[#order + 1] = "run"
				cb(0, {}, {})
				return 1
			end, function()
				build.cmake_configure(root, function(ok)
					order[#order + 1] = "done"
					done = true
					result = ok
				end, { silent_success = true, build_dir = build_dir })
			end)
		end)
	end)

	harness.eq(done, true)
	harness.eq(result, true)
	harness.eq(table.concat(order, ","), "run,event:unlocked,done")
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppConfigured")
	harness.eq(seen[1].data.root, root)
	harness.eq(seen[1].data.build_dir, build_dir)
	harness.eq(seen[1].data.configure_preset, nil)
	harness.eq(seen[1].data.internal, false)
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)
end)

test("preset and direct internal configure payloads carry preset and internal", function()
	local root = tmpdir("evt-configure-fields")
	with_executables({ cmake = 1, ninja = 0 }, function()
		with_run_cmd(function(_, _, cb)
			cb(0, {}, {})
			return 1
		end, function()
			clear_seen()
			local done, result = false, nil
			build.cmake_configure(root, function(ok)
				done = true
				result = ok
			end, {
				silent_success = true,
				build_dir = root .. "/preset-debug",
				configure_preset = "debug",
			})
			harness.eq(done, true)
			harness.eq(result, true)
			harness.eq(#seen, 1)
			harness.eq(seen[1].data.configure_preset, "debug")
			harness.eq(seen[1].data.internal, false)

			clear_seen()
			done, result = false, nil
			build.cmake_configure(root, function(ok)
				done = true
				result = ok
			end, {
				silent_success = true,
				build_dir = root .. "/internal-only",
				internal = true,
			})
			harness.eq(done, true)
			harness.eq(result, true)
			harness.eq(#seen, 1)
			harness.eq(seen[1].data.internal, true)
			harness.eq(seen[1].data.configure_preset, nil)
			harness.eq(build.building, false)
		end)
	end)
end)

test("failed configure paths emit no Configured", function()
	local root = tmpdir("evt-configure-fail")
	clear_seen()

	local function expect_fail(stub, opts)
		local done, result = false, nil
		with_run_cmd(stub, function()
			build.cmake_configure(root, function(ok)
				done = true
				result = ok
			end, opts)
		end)
		harness.eq(done, true)
		harness.eq(result, false)
		harness.eq(#seen, 0)
		harness.eq(build.building, false)
	end

	with_executables({ cmake = 1, ninja = 0 }, function()
		local calls = 0
		expect_fail(function(_, _, cb)
			calls = calls + 1
			cb(1, {}, { "configure failed" })
			return 1
		end, { silent_success = true, build_dir = root .. "/nonzero" })
		harness.eq(calls, 1)

		calls = 0
		expect_fail(function()
			calls = calls + 1
			return 1
		end, {
			silent_success = true,
			build_dir = root .. "/preflight",
			validate_build_dir = function()
				return false, "blocked configure"
			end,
		})
		harness.eq(calls, 0, "preflight refusal must not spawn")

		calls = 0
		expect_fail(function(_, _, cb)
			calls = calls + 1
			cb(-1, {}, {})
			return 1
		end, { silent_success = true, build_dir = root .. "/spawn" })
		harness.eq(calls, 1)
	end)

	local calls = 0
	with_executables({ cmake = 0 }, function()
		expect_fail(function()
			calls = calls + 1
			return 1
		end, { silent_success = true, build_dir = root .. "/missing-tool" })
	end)
	harness.eq(calls, 0, "missing cmake must not spawn")
end)

-- ── Built: CMake ────────────────────────────────────────────────────────────

test("successful cmake build emits Built with preset fields after lock release", function()
	clear_seen()
	local root = cmake_project("evt-build-ok", true)
	local build_dir = root .. "/build"
	local done, result = false, nil
	local events_at_done = nil
	local commands = {}

	with_executables({ cmake = 1 }, function()
		with_run_cmd(function(cmd, _, cb)
			commands[#commands + 1] = cmd
			cb(0, {}, {})
			return 1
		end, function()
			build.cmake_build(root, function(ok)
				done = true
				result = ok
				events_at_done = #seen
			end, {
				silent_success = true,
				build_dir = build_dir,
				configure_preset = "debug",
				build_preset = "release",
			})
		end)
	end)

	harness.eq(done, true)
	harness.eq(result, true)
	harness.eq(events_at_done, 1, "Built must fire before on_done")
	harness.eq(#commands, 1, "existing cache must not configure implicitly")
	harness.eq(commands[1][1], "cmake")
	harness.eq(commands[1][2], "--build")
	harness.eq(commands[1][3], "--preset")
	harness.eq(commands[1][4], "release")
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.root, root)
	harness.eq(seen[1].data.build_dir, build_dir)
	harness.eq(seen[1].data.project_kind, "cmake")
	harness.eq(seen[1].data.ok, true)
	harness.eq(seen[1].data.configure_preset, "debug")
	harness.eq(seen[1].data.build_preset, "release")
	harness.eq(seen[1].data.source, nil)
	harness.eq(seen[1].data.exit_code, 0)
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)
end)

test("failed cmake build emits Built with the process exit code", function()
	clear_seen()
	local root = cmake_project("evt-build-fail", true)
	local done, result = false, nil

	with_executables({ cmake = 1 }, function()
		with_run_cmd(function(_, _, cb)
			cb(7, {}, { "build failed" })
			return 1
		end, function()
			build.cmake_build(root, function(ok)
				done = true
				result = ok
			end, { silent_success = true, build_dir = root .. "/build" })
		end)
	end)

	harness.eq(done, true)
	harness.eq(result, false)
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.exit_code, 7)
	harness.eq(seen[1].data.project_kind, "cmake")
	harness.eq(seen[1].data.configure_preset, nil)
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)
end)

test("implicit configure emits Configured under the parent lock before Built", function()
	clear_seen()
	local root = cmake_project("evt-implicit-ok", false)
	local commands = {}
	local done, result, events_at_done = false, nil, nil

	with_executables({ cmake = 1, ninja = 1 }, function()
		with_run_cmd(function(cmd, _, cb)
			commands[#commands + 1] = cmd
			cb(0, {}, {})
			return 1
		end, function()
			build.cmake_build(root, function(ok)
				done = true
				result = ok
				events_at_done = #seen
			end, {
				silent_success = true,
				configure_preset = "debug",
			})
		end)
	end)

	harness.eq(done, true)
	harness.eq(result, true)
	harness.eq(events_at_done, 2, "Built must fire before the parent on_done")
	harness.eq(#commands, 2, "implicit configure then build")
	harness.eq(commands[1][1], "cmake")
	harness.eq(commands[1][2], "--preset")
	harness.eq(commands[1][3], "debug")
	harness.eq(commands[2][1], "cmake")
	harness.eq(commands[2][2], "--build")
	harness.eq(event_names(), "LeVIXCppConfigured,LeVIXCppBuilt")
	harness.eq(seen[1].data.internal, true)
	harness.eq(seen[1].data.configure_preset, "debug")
	harness.eq(seen[1].data.build_dir, root .. "/build")
	harness.eq(seen[1].building, true, "internal Configured runs while parent build owns the lock")
	harness.eq(seen[2].data.ok, true)
	harness.eq(seen[2].data.exit_code, 0)
	harness.eq(seen[2].data.configure_preset, "debug")
	harness.eq(seen[2].data.build_preset, nil)
	harness.eq(seen[2].building, false)
	harness.eq(build.building, false)
end)

test("implicit configure failure emits only Built without an exit code", function()
	clear_seen()
	local root = cmake_project("evt-implicit-fail", false)
	local calls = 0
	local done, result = false, nil

	with_executables({ cmake = 1, ninja = 0 }, function()
		with_run_cmd(function(_, _, cb)
			calls = calls + 1
			cb(3, {}, { "configure failed" })
			return 1
		end, function()
			build.cmake_build(root, function(ok)
				done = true
				result = ok
			end, { silent_success = true })
		end)
	end)

	harness.eq(done, true)
	harness.eq(result, false)
	harness.eq(calls, 1, "build must not spawn after configure failure")
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.exit_code, nil, "implicit configure failure has no build exit code")
	harness.eq(seen[1].data.project_kind, "cmake")
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)
end)

test("early cmake build failures emit Built without exit code except spawn failure", function()
	local root = cmake_project("evt-build-early", true)
	local build_dir = root .. "/build"

	clear_seen()
	local calls, done, result = 0, false, nil
	with_executables({ cmake = 1 }, function()
		with_run_cmd(function()
			calls = calls + 1
			return 1
		end, function()
			build.cmake_build(root, function(ok)
				done = true
				result = ok
			end, {
				silent_success = true,
				build_dir = build_dir,
				validate_build_dir = function()
					return false, "blocked build"
				end,
			})
		end)
	end)
	harness.eq(done, true)
	harness.eq(result, false)
	harness.eq(calls, 0, "preflight refusal must not spawn")
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.exit_code, nil)
	harness.eq(seen[1].data.project_kind, "cmake")
	harness.eq(build.building, false)

	clear_seen()
	calls, done, result = 0, false, nil
	with_executables({ cmake = 0 }, function()
		with_run_cmd(function()
			calls = calls + 1
			return 1
		end, function()
			build.cmake_build(root, function(ok)
				done = true
				result = ok
			end, { silent_success = true, build_dir = build_dir })
		end)
	end)
	harness.eq(done, true)
	harness.eq(result, false)
	harness.eq(calls, 0, "missing cmake must not spawn")
	harness.eq(#seen, 1)
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.exit_code, nil)
	harness.eq(build.building, false)

	clear_seen()
	done, result = false, nil
	with_executables({ cmake = 1 }, function()
		with_run_cmd(function(_, _, cb)
			cb(-1, {}, {})
			return 1
		end, function()
			build.cmake_build(root, function(ok)
				done = true
				result = ok
			end, { silent_success = true, build_dir = build_dir })
		end)
	end)
	harness.eq(done, true)
	harness.eq(result, false)
	harness.eq(#seen, 1)
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.exit_code, -1)
	harness.eq(build.building, false)
end)

-- ── Built: single-file ──────────────────────────────────────────────────────

test("single-file success and failure emit Built with exact cache path", function()
	local root = tmpdir("evt-single")
	local source = root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	local expected = cache_path(source)
	cache_paths[#cache_paths + 1] = expected
	local output = expected .. "/main"

	clear_seen()
	local done, binary = false, nil
	with_patch(build, "find_compiler_for", function()
		return "/usr/bin/g++"
	end, function()
		with_run_cmd(function(cmd, _, cb)
			harness.eq(cmd[#cmd], output, "compiler output must be the cache binary")
			harness.eq(vim.fn.isdirectory(expected), 1, "cache dir must exist before compiler spawn")
			write_file(output, { "binary" })
			cb(0, {}, {})
			return 1
		end, function()
			build.build_single(source, function(result)
				done = true
				binary = result
			end, { silent_success = true })
		end)
	end)

	harness.eq(done, true)
	harness.eq(binary, output)
	harness.eq(vim.fn.isdirectory(expected), 1, "compiler path must create the cache dir")
	harness.eq(build.cache_dir(source), expected, "M.cache_dir must keep the same path")
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.root, root)
	harness.eq(seen[1].data.build_dir, expected)
	harness.eq(seen[1].data.project_kind, "single")
	harness.eq(seen[1].data.ok, true)
	harness.eq(seen[1].data.source, source)
	harness.eq(seen[1].data.exit_code, 0)
	harness.eq(seen[1].data.configure_preset, nil)
	harness.eq(seen[1].data.build_preset, nil)
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)

	clear_seen()
	done, binary = false, "unset"
	with_patch(build, "find_compiler_for", function()
		return "/usr/bin/g++"
	end, function()
		with_run_cmd(function(_, _, cb)
			cb(4, {}, { "compile failed" })
			return 1
		end, function()
			build.build_single(source, function(result)
				done = true
				binary = result
			end, { silent_success = true })
		end)
	end)
	harness.eq(done, true)
	harness.eq(binary, nil)
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.exit_code, 4)
	harness.eq(seen[1].data.build_dir, expected)
	harness.eq(seen[1].data.project_kind, "single")
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)
end)

test("missing single-file compiler emits Built without creating the cache dir", function()
	local root = tmpdir("evt-single-missing")
	local source = root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	local expected = cache_path(source)
	cache_paths[#cache_paths + 1] = expected
	harness.eq(vim.fn.isdirectory(expected), 0, "fixture cache dir must not exist yet")

	clear_seen()
	local calls, done, binary = 0, false, "unset"
	with_patch(build, "find_compiler_for", function()
		return nil
	end, function()
		with_run_cmd(function()
			calls = calls + 1
			return 1
		end, function()
			build.build_single(source, function(result)
				done = true
				binary = result
			end, { silent_success = true })
		end)
	end)

	harness.eq(done, true)
	harness.eq(binary, nil)
	harness.eq(calls, 0, "missing compiler must not spawn")
	harness.eq(vim.fn.isdirectory(expected), 0, "event payload must not create the cache dir")
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.root, root)
	harness.eq(seen[1].data.build_dir, expected)
	harness.eq(seen[1].data.project_kind, "single")
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.source, source)
	harness.eq(seen[1].data.exit_code, nil)
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)
end)

test("single-file spawn failure emits Built with exit_code -1", function()
	local root = tmpdir("evt-single-spawn")
	local source = root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	local expected = cache_path(source)
	cache_paths[#cache_paths + 1] = expected

	clear_seen()
	local done, binary = false, "unset"
	with_patch(build, "find_compiler_for", function()
		return "/definitely/not/a/real/compiler-levix-xyz"
	end, function()
		build.build_single(source, function(result)
			done = true
			binary = result
		end, { silent_success = true })
		wait_for(function()
			return done
		end, 5000, "single-file spawn failure")
	end)

	harness.eq(binary, nil)
	harness.eq(vim.fn.isdirectory(expected), 1, "compiler path creates the cache before spawn")
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.exit_code, -1)
	harness.eq(seen[1].data.build_dir, expected)
	harness.eq(seen[1].data.project_kind, "single")
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)
end)

-- ── Lock rejection and repeated operations ─────────────────────────────────

test("lock-rejected operations emit no events and the active build emits once", function()
	clear_seen()
	local root = cmake_project("evt-lock", true)
	local source = root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	local build_dir = root .. "/build"
	local pending = nil

	with_run_cmd(function(_, _, cb)
		pending = cb
		return 1
	end, function()
		local ok, err = pcall(function()
			local active_done, active_result = false, nil
			build.cmake_build(root, function(result)
				active_done = true
				active_result = result
			end, { silent_success = true, build_dir = build_dir })
			harness.eq(build.building, true)
			harness.truthy(pending ~= nil, "active build must spawn")
			harness.eq(#seen, 0)

			local function rejected(label, run, expected)
				local done, value = false, "unset"
				run(function(result)
					done = true
					value = result
				end)
				harness.eq(done, true, label .. " must reject synchronously")
				harness.eq(value, expected, label .. " result")
				harness.eq(#seen, 0, label .. " must emit no events")
				harness.eq(build.building, true, label .. " must not release the active lock")
			end

			rejected("overlapping build", function(cb)
				build.cmake_build(root, cb, { silent_success = true, build_dir = build_dir })
			end, false)
			rejected("overlapping configure", function(cb)
				build.cmake_configure(root, cb, { silent_success = true, build_dir = build_dir })
			end, false)
			rejected("overlapping single build", function(cb)
				build.build_single(source, cb)
			end, nil)
			rejected("overlapping cmake clean", function(cb)
				build.cmake_clean(root, cb, { force = true, build_dir = build_dir })
			end, false)
			rejected("overlapping single clean", function(cb)
				build.clean_single(source, cb)
			end, false)
			harness.eq(vim.fn.isdirectory(build_dir), 1, "rejected clean must not delete")

			pending(0, {}, {})
			pending = nil
			harness.eq(active_done, true)
			harness.eq(active_result, true)
			harness.eq(#seen, 1)
			harness.eq(seen[1].event, "LeVIXCppBuilt")
			harness.eq(seen[1].data.ok, true)
			harness.eq(seen[1].data.exit_code, 0)
			harness.eq(seen[1].building, false)
			harness.eq(build.building, false)
		end)
		if pending then
			pcall(pending, 0, {}, {})
		end
		if not ok then
			error(err, 0)
		end
	end)
end)

test("repeated configure and build calls each emit one event", function()
	clear_seen()
	local root = cmake_project("evt-repeat", true)
	local build_dir = root .. "/build"
	local results = {}

	with_executables({ cmake = 1 }, function()
		with_run_cmd(function(_, _, cb)
			cb(0, {}, {})
			return 1
		end, function()
			local function callback(ok)
				results[#results + 1] = ok
			end
			build.cmake_configure(root, callback, { silent_success = true, build_dir = build_dir })
			build.cmake_configure(root, callback, { silent_success = true, build_dir = build_dir })
			build.cmake_build(root, callback, { silent_success = true, build_dir = build_dir })
			build.cmake_build(root, callback, { silent_success = true, build_dir = build_dir })
		end)
	end)

	harness.eq(#results, 4)
	for _, value in ipairs(results) do
		harness.eq(value, true)
	end
	harness.eq(#seen, 4)
	harness.eq(event_names(), "LeVIXCppConfigured,LeVIXCppConfigured,LeVIXCppBuilt,LeVIXCppBuilt")
	for _, item in ipairs(seen) do
		harness.eq(item.building, false, "standalone events fire after lock release")
	end
	harness.eq(build.building, false)
end)

test("deferred async completion emits Configured and Built only when callbacks settle", function()
	clear_seen()
	local root = cmake_project("evt-deferred", false)
	local callbacks = {}
	local done, result = false, nil

	with_executables({ cmake = 1, ninja = 0 }, function()
		with_run_cmd(function(_, _, cb)
			callbacks[#callbacks + 1] = cb
			return 1
		end, function()
			local ok, err = pcall(function()
				build.cmake_build(root, function(value)
					done = true
					result = value
				end, { silent_success = true })
				harness.eq(#callbacks, 1, "configure callback must be pending")
				harness.eq(#seen, 0, "no event before process callback")
				harness.eq(done, false)
				harness.eq(build.building, true)

				local configure_cb = callbacks[1]
				configure_cb(0, {}, {})
				harness.eq(#callbacks, 2, "successful internal configure must spawn the build")
				harness.eq(#seen, 1)
				harness.eq(seen[1].event, "LeVIXCppConfigured")
				harness.eq(seen[1].data.internal, true)
				harness.eq(seen[1].building, true)
				harness.eq(done, false)
				harness.eq(build.building, true)

				local build_cb = callbacks[2]
				build_cb(0, {}, {})
				harness.eq(#seen, 2)
				harness.eq(event_names(), "LeVIXCppConfigured,LeVIXCppBuilt")
				harness.eq(seen[2].data.ok, true)
				harness.eq(seen[2].data.exit_code, 0)
				harness.eq(seen[2].building, false)
				harness.eq(done, true)
				harness.eq(result, true)
				harness.eq(build.building, false)
			end)
			local index = 1
			while index <= #callbacks do
				pcall(callbacks[index], 0, {}, {})
				index = index + 1
			end
			if not ok then
				error(err, 0)
			end
		end)
	end)
end)

test("reentrant listener during implicit Configured is rejected by the parent lock", function()
	clear_seen()
	local root = cmake_project("evt-reentrant", false)
	local source = root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	local build_dir = root .. "/build"
	local spawns = 0
	local done, result = false, nil
	local reentrant_info = nil
	local attempts = {}

	with_executables({ cmake = 1, ninja = 0 }, function()
		with_run_cmd(function(_, _, cb)
			spawns = spawns + 1
			cb(0, {}, {})
			return 1
		end, function()
			with_user_listener("LeVIXCppConfigured", function()
				local before = #seen
				local function attempt(label, run, expected)
					local nested_done, value = false, "unset"
					run(function(nested_value)
						nested_done = true
						value = nested_value
					end)
					attempts[#attempts + 1] = {
						label = label,
						done = nested_done,
						value = value,
						expected = expected,
						building = build.building,
					}
				end
				attempt("build", function(cb)
					build.cmake_build(root, cb, { silent_success = true, build_dir = build_dir })
				end, false)
				attempt("configure", function(cb)
					build.cmake_configure(root, cb, { silent_success = true, build_dir = build_dir })
				end, false)
				attempt("single build", function(cb)
					build.build_single(source, cb)
				end, nil)
				attempt("clean", function(cb)
					build.cmake_clean(root, cb, { force = true, build_dir = build_dir })
				end, false)
				reentrant_info = {
					building = build.building,
					before = before,
					after = #seen,
				}
			end, function()
				build.cmake_build(root, function(ok)
					done = true
					result = ok
				end, { silent_success = true, build_dir = build_dir })
			end)
		end)
	end)

	harness.eq(done, true)
	harness.eq(result, true)
	harness.truthy(reentrant_info ~= nil, "Configured listener must run")
	harness.eq(reentrant_info.building, true, "parent build owns the lock during Configured")
	harness.eq(reentrant_info.after, reentrant_info.before, "rejected nested operations emit no events")
	harness.eq(#attempts, 4)
	for _, item in ipairs(attempts) do
		harness.eq(item.done, true, item.label .. " must be rejected synchronously")
		harness.eq(item.value, item.expected, item.label .. " rejection result")
		harness.eq(item.building, true, item.label .. " must leave the parent lock held")
	end
	harness.eq(spawns, 2, "only the parent configure and build may spawn")
	harness.eq(#seen, 2)
	harness.eq(event_names(), "LeVIXCppConfigured,LeVIXCppBuilt")
	harness.eq(seen[1].data.internal, true)
	harness.eq(seen[2].data.ok, true)
	harness.eq(build.building, false)
end)

-- ── Emitter fault isolation ─────────────────────────────────────────────────

test("throwing listeners do not alter build result, lock, callback or later builds", function()
	clear_seen()
	local root = cmake_project("evt-listener-throw", true)
	local build_dir = root .. "/build"

	with_executables({ cmake = 1 }, function()
		with_run_cmd(function(_, _, cb)
			cb(0, {}, {})
			return 1
		end, function()
			with_user_listener("LeVIXCppBuilt", function()
				error("listener boom")
			end, function()
				local first_done, first_result, first_events = false, nil, nil
				build.cmake_build(root, function(ok)
					first_done = true
					first_result = ok
					first_events = #seen
				end, { silent_success = true, build_dir = build_dir })
				harness.eq(first_done, true)
				harness.eq(first_result, true)
				harness.eq(first_events, 1, "on_done must still run after the throwing listener")
				harness.eq(build.building, false, "lock must release despite listener error")

				local second_done, second_result = false, nil
				build.cmake_build(root, function(ok)
					second_done = true
					second_result = ok
				end, { silent_success = true, build_dir = build_dir })
				harness.eq(second_done, true)
				harness.eq(second_result, true)
				harness.eq(build.building, false)
			end)
		end)
	end)

	harness.eq(#seen, 2, "both builds must still emit once")
	harness.eq(event_names(), "LeVIXCppBuilt,LeVIXCppBuilt")
end)

test("throwing dispatch, fallback notification and payload construction stay isolated", function()
	clear_seen()
	local root = cmake_project("evt-emitter-fault", true)
	local build_dir = root .. "/build"
	local attempts = {}

	with_executables({ cmake = 1 }, function()
		with_patch(vim.api, "nvim_exec_autocmds", function()
			error("dispatch boom")
		end, function()
			with_patch(vim, "notify", function(msg, level, opts)
				attempts[#attempts + 1] = tostring(msg)
				if tostring(msg):find("event failed", 1, true) then
					error("notify boom")
				end
			end, function()
				with_run_cmd(function(_, _, cb)
					cb(0, {}, {})
					return 1
				end, function()
					local done, result = false, nil
					build.cmake_build(root, function(ok)
						done = true
						result = ok
					end, { silent_success = true, build_dir = build_dir })
					harness.eq(done, true)
					harness.eq(result, true)
					harness.eq(build.building, false, "emitter failure must not hold the lock")
				end)
			end)
		end)
	end)

	local saw_fallback = false
	for _, msg in ipairs(attempts) do
		if msg:find("LeVIXCppBuilt event failed", 1, true) then
			saw_fallback = true
		end
	end
	harness.truthy(saw_fallback, "fallback notification must be attempted")

	-- Normal dispatch still emits after the protected failure.
	clear_seen()
	with_executables({ cmake = 1 }, function()
		with_run_cmd(function(_, _, cb)
			cb(0, {}, {})
			return 1
		end, function()
			local done, result = false, nil
			build.cmake_build(root, function(ok)
				done = true
				result = ok
			end, { silent_success = true, build_dir = build_dir })
			harness.eq(done, true)
			harness.eq(result, true)
		end)
	end)
	harness.eq(#seen, 1, "later operations must still emit normally")
	harness.eq(build.building, false)

	-- Payload-construction errors are caught by the same pcall boundary.
	clear_notifications()
	local ok = pcall(function()
		events.built(setmetatable({}, {
			__index = function()
				error("payload boom")
			end,
		}))
	end)
	harness.eq(ok, true, "payload construction error must not escape the emitter")
	harness.truthy(has_notification("LeVIXCppBuilt event failed"), "payload failure must be reported")
	harness.truthy(has_notification("payload boom"), "payload failure detail must be reported")
end)

-- ── Clean, run/debug, tests contract and ContextChanged ─────────────────────

test("clean operations emit no lifecycle events", function()
	clear_seen()
	local root = cmake_project("evt-clean", true)
	local done, result = false, nil
	build.cmake_clean(root, function(ok)
		done = true
		result = ok
	end, { force = true, build_dir = root .. "/build" })
	harness.eq(done, true)
	harness.eq(result, true)
	harness.eq(vim.fn.isdirectory(root .. "/build"), 0, "clean must remove the build dir")
	harness.eq(#seen, 0, "cmake clean must emit no lifecycle events")

	local single_root = tmpdir("evt-clean-single")
	local source = single_root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	cache_paths[#cache_paths + 1] = cache_path(source)
	done, result = false, nil
	build.clean_single(source, function(ok)
		done = true
		result = ok
	end)
	harness.eq(done, true)
	harness.eq(result, true)
	harness.eq(#seen, 0, "single clean must emit no lifecycle events")
	harness.eq(build.building, false)
end)

test("run and debug emit one Built each through the shared build path", function()
	clear_seen()
	local root = tmpdir("evt-run-single")
	local source = root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	local expected = cache_path(source)
	cache_paths[#cache_paths + 1] = expected
	local output = expected .. "/main"
	vim.cmd("edit! " .. vim.fn.fnameescape(source))

	local runner_calls = {}
	local launched = {}
	with_patch(build, "find_compiler_for", function()
		return "/usr/bin/g++"
	end, function()
		with_run_cmd(function(cmd, _, cb)
			write_file(cmd[#cmd], { "binary" })
			cb(0, {}, {})
			return 1
		end, function()
			with_patch(runner, "exec_cmd", function(cmd, cwd)
				runner_calls[#runner_calls + 1] = { cmd = cmd, cwd = cwd }
			end, function()
				cpp.run()
			end)
			harness.eq(#seen, 1, "run build must emit exactly one Built")
			harness.eq(seen[1].event, "LeVIXCppBuilt")
			harness.eq(seen[1].data.ok, true)
			harness.eq(seen[1].data.project_kind, "single")
			harness.eq(seen[1].data.build_dir, expected)
			harness.eq(seen[1].building, false)
			harness.eq(#runner_calls, 1, "run handler must receive the built binary")
			harness.eq(runner_calls[1].cwd, root)
			harness.truthy(runner_calls[1].cmd:find(output, 1, true) ~= nil, "runner command must name the cache binary")
		end)
	end)

	clear_seen()
	with_patch(build, "find_compiler_for", function()
		return "/usr/bin/g++"
	end, function()
		with_run_cmd(function(cmd, _, cb)
			write_file(cmd[#cmd], { "binary" })
			cb(0, {}, {})
			return 1
		end, function()
			with_patch(debug, "launch", function(binary, cwd)
				launched[#launched + 1] = { binary = binary, cwd = cwd }
				return true
			end, function()
				cpp.debug()
			end)
		end)
	end)
	harness.eq(#seen, 1, "debug build must emit exactly one Built")
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.ok, true)
	harness.eq(seen[1].data.project_kind, "single")
	harness.eq(#launched, 1, "debug handler must receive the built binary")
	harness.eq(launched[1].binary, output)
	harness.eq(launched[1].cwd, root)
	harness.eq(build.building, false)
end)

test("target-picker cancellation adds no event after the run build", function()
	clear_seen()
	local root = tmpdir("evt-run-cancel")
	write_file(root .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.21)",
		"project(evt_cancel CXX)",
		"add_executable(alpha main.cpp)",
		"add_executable(beta main.cpp)",
	})
	write_file(root .. "/main.cpp", { "int main() { return 0; }" })
	write_file(root .. "/build/CMakeCache.txt", { "# cache" })
	write_file(root .. "/build/compile_commands.json", { "[]" })
	write_file(root .. "/build/build.ninja", {
		"rule CXX_EXECUTABLE_LINKER__alpha_Debug",
		"  command = c++ -o alpha",
		"build alpha: CXX_EXECUTABLE_LINKER__alpha_Debug CMakeFiles/alpha.dir/main.cpp.o",
		"rule CXX_EXECUTABLE_LINKER__beta_Debug",
		"  command = c++ -o beta",
		"build beta: CXX_EXECUTABLE_LINKER__beta_Debug CMakeFiles/beta.dir/main.cpp.o",
	})
	local alpha = root .. "/build/alpha"
	local beta = root .. "/build/beta"
	write_file(alpha, { "" })
	write_file(beta, { "" })
	vim.fn.setfperm(alpha, "rwxr-xr-x")
	vim.fn.setfperm(beta, "rwxr-xr-x")
	harness.eq(vim.fn.executable(alpha), 1)
	harness.eq(vim.fn.executable(beta), 1)
	vim.cmd("edit! " .. vim.fn.fnameescape(root .. "/main.cpp"))

	local runner_calls, select_calls, select_items = 0, 0, nil
	with_executables({ cmake = 1 }, function()
		with_run_cmd(function(_, _, cb)
			cb(0, {}, {})
			return 1
		end, function()
			with_patch(vim.ui, "select", function(items, _, on_choice)
				select_calls = select_calls + 1
				select_items = items
				on_choice(nil)
			end, function()
				with_patch(runner, "exec_cmd", function()
					runner_calls = runner_calls + 1
				end, function()
					cpp.run()
				end)
			end)
		end)
	end)

	harness.eq(select_calls, 1, "two verified targets must open the picker")
	harness.eq(#(select_items or {}), 2)
	harness.eq(runner_calls, 0, "cancelling the target picker must not run")
	harness.eq(#seen, 1, "cancellation must not add a second event")
	harness.eq(seen[1].event, "LeVIXCppBuilt")
	harness.eq(seen[1].data.ok, true)
	harness.eq(seen[1].data.project_kind, "cmake")
	harness.eq(seen[1].building, false)
	harness.eq(build.building, false)
end)

test("TestsFinished emitter exposes only the forward contract fields", function()
	clear_seen()
	local root = "/tmp/levix-tests-contract"
	local build_dir = root .. "/build"
	events.tests_finished({
		root = root,
		build_dir = build_dir,
		ok = false,
		exit_code = 2,
		mode = "all",
		passed = 1,
		failed = 2,
		total = 3,
	})
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppTestsFinished")
	harness.eq(seen[1].data.root, root)
	harness.eq(seen[1].data.build_dir, build_dir)
	harness.eq(seen[1].data.ok, false)
	harness.eq(seen[1].data.exit_code, 2)
	for _, field in ipairs({ "mode", "passed", "failed", "total", "configure_preset", "build_preset", "source" }) do
		harness.eq(seen[1].data[field], nil, "unsupported field must not be copied: " .. field)
	end

	clear_seen()
	events.tests_finished({ root = root, build_dir = build_dir, ok = true })
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppTestsFinished")
	harness.eq(seen[1].data.root, root)
	harness.eq(seen[1].data.build_dir, build_dir)
	harness.eq(seen[1].data.ok, true)
	harness.eq(seen[1].data.exit_code, nil)
	local field_count = 0
	for _ in pairs(seen[1].data) do
		field_count = field_count + 1
	end
	harness.eq(field_count, 3, "required fields only when exit_code is absent")
end)

test("ContextChanged remains unchanged and emits no lifecycle events", function()
	local state_root = tmpdir("evt-state")
	state.path = state_root .. "/cpp_state.json"
	state.reset()
	tools.results = { cmake = { available = true, version = "3.28.0" } }
	context.reset_cache()
	local root = fx.cmake_basic(tmpdir("evt-context"))

	clear_seen()
	local ctx = context.set(root, { kind = "release" })
	harness.truthy(ctx ~= nil, "kind change must resolve")
	harness.eq(ctx.kind, "release")
	harness.eq(#seen, 1)
	harness.eq(seen[1].event, "LeVIXCppContextChanged")
	harness.eq(seen[1].data.root, root)
	harness.eq(seen[1].data.kind, "release")

	clear_seen()
	local target_ctx = context.set(root, { target = "app" })
	harness.truthy(target_ctx ~= nil, "target change must resolve")
	harness.eq(#seen, 1, "only ContextChanged may fire for a context update")
	harness.eq(seen[1].event, "LeVIXCppContextChanged")
	harness.eq(seen[1].data.target, "app")

	state.reset()
	tools.results = nil
	context.reset_cache()
end)

-- ── cleanup ────────────────────────────────────────────────────────────────

for _, dir in ipairs(cache_paths) do
	vim.fn.delete(dir, "rf")
end
vim.api.nvim_del_augroup_by_id(watch_group)
vim.notify = real_notify
for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P3-R3 event lifecycle tests")
os.exit(ok and 0 or 1)
