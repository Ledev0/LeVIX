-- Phase 3 test: operation-local build results, snapshots, settlement and
-- internal configure ownership.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_build_operation.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local build = require("core.levix.cpp.build")
local contract = require("core.levix.cpp.build_result")
local events = require("core.levix.cpp.events")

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
	vim.fn.writefile(lines or { "" }, path)
end

local function cache_path(source)
	local hash = vim.fn.sha256(source):sub(1, 16)
	return vim.fn.stdpath("cache") .. "/levix/cpp/" .. hash
end

local function cmake_project(name, existing_cache)
	local root = tmpdir(name)
	write_file(root .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_operation CXX)",
		"add_executable(app main.cpp)",
	})
	write_file(root .. "/main.cpp", { "int main() { return 0; }" })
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

local function with_counting_finalize(fn)
	local real = contract.finalize
	local stats = { calls = 0, specs = {} }
	contract.finalize = function(spec, opts)
		stats.calls = stats.calls + 1
		stats.specs[stats.calls] = vim.deepcopy(spec)
		return real(spec, opts)
	end
	local ok, err = pcall(fn, stats)
	contract.finalize = real
	if not ok then
		error(err, 0)
	end
	return stats
end

local event_log = {}

local function new_callback()
	local calls = {}
	local function cb(...)
		local n = select("#", ...)
		local args = { ... }
		calls[#calls + 1] = {
			n = n,
			args = args,
			building = build.building,
			events_at_call = #event_log,
			last_at_call = vim.deepcopy(build.last),
		}
	end
	return calls, cb
end

local real_notify = vim.notify
local notifications = {}
local notify_hook = nil
vim.notify = function(msg, level, opts)
	notifications[#notifications + 1] = { msg = tostring(msg), level = level, opts = opts }
	if notify_hook then
		notify_hook(tostring(msg), level, opts)
	end
end

local function clear_notifications()
	notifications = {}
	notify_hook = nil
end

local function has_notification(needle)
	for _, note in ipairs(notifications) do
		if note.msg:find(needle, 1, true) then
			return true
		end
	end
	return false
end

local watch_group = vim.api.nvim_create_augroup("LeVIXTestBuildOperationWatch", { clear = true })
for _, event_name in ipairs({ "LeVIXCppConfigured", "LeVIXCppBuilt" }) do
	vim.api.nvim_create_autocmd("User", {
		group = watch_group,
		pattern = event_name,
		callback = function(args)
			event_log[#event_log + 1] = {
				event = event_name,
				data = vim.deepcopy(args.data),
				building = build.building,
				last = vim.deepcopy(build.last),
			}
		end,
	})
end

local function clear_events()
	event_log = {}
end

harness.test("single success finalizes once and settles before its callback", function()
	local root = tmpdir("op-single-ok")
	local source = root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	local cache = cache_path(source)
	cache_paths[#cache_paths + 1] = cache
	local output = cache .. "/main"
	clear_events()
	clear_notifications()

	local show_calls = 0
	local calls, cb = new_callback()
	local calls_before_callback = 0
	local finalize_stats
	with_patch(build, "find_compiler_for", function()
		return "/usr/bin/g++"
	end, function()
		with_patch(build, "show_output", function()
			show_calls = show_calls + 1
			return 0
		end, function()
			local opts = { silent_success = true }
			with_patch(build, "run_cmd", function(cmd, _, done)
				harness.eq(cmd[#cmd], output, "compiler output path")
				write_file(output, { "binary" })
				done(0, {}, {})
				done(0, {}, {})
				return 1
			end, function()
				finalize_stats = with_counting_finalize(function()
					build.build_single(source, cb, opts)
					opts.silent_success = false
					calls_before_callback = #calls
				end)
			end)
		end)
	end)

	harness.eq(finalize_stats.calls, 1, "exactly one finalize per accepted build")
	harness.eq(calls_before_callback, 1, "callback must run synchronously once")
	harness.eq(#calls, 1, "duplicate process callback must not settle again")
	harness.eq(calls[1].n, 2, "callback receives legacy value and finalized result")
	harness.eq(calls[1].args[1], output)
	local result = calls[1].args[2]
	harness.truthy(type(result) == "table", "result must be a table")
	harness.eq(calls[1].building, false, "lock must be released before callback")
	harness.eq(calls[1].events_at_call, 1, "event must fire before callback")
	harness.truthy(calls[1].last_at_call, "M.last must update before callback")
	harness.eq(calls[1].last_at_call.ok, true)
	harness.eq(calls[1].last_at_call.binary, output)
	harness.eq(result.ok, true)
	harness.eq(result.project_kind, "single")
	harness.eq(result.root, root)
	harness.eq(result.build_dir, cache)
	harness.eq(result.source, source)
	harness.eq(result.artifact, output)
	harness.eq(result.exit_code, 0)
	harness.eq(result.resolution, "not_requested")
	harness.eq(result.executable, nil)
	harness.eq(result.target, nil)
	harness.eq(result.candidates, nil)
	harness.truthy(type(result.started) == "number", "started must be finite wall time")
	harness.eq(contract.validate(result), true)
	harness.eq(show_calls, 0, "mutating caller opts.silent_success after start must not show output")

	harness.eq(build.last.ok, true)
	harness.eq(build.last.binary, output)
	harness.eq(build.last.started, result.started)
	harness.eq(build.last.project.kind, "single")
	harness.eq(build.last.project.source, source)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].event, "LeVIXCppBuilt")
	harness.eq(event_log[1].building, false, "event fires after lock release")
	harness.truthy(event_log[1].last, "M.last must update before Built event")
	harness.eq(event_log[1].last.ok, true)
	harness.eq(event_log[1].last.binary, output)
	harness.eq(event_log[1].data.build_dir, cache)
	harness.eq(event_log[1].data.ok, true)
	harness.eq(build.building, false)
end)

harness.test("single failure paths return failed finalized results and legacy nil", function()
	local root = tmpdir("op-single-fail")
	local source = root .. "/main.cpp"
	write_file(source, { "int main( { broken" })
	local cache = cache_path(source)
	cache_paths[#cache_paths + 1] = cache
	clear_events()
	clear_notifications()

	local calls, cb = new_callback()
	local finalize_stats = with_counting_finalize(function()
		with_patch(build, "find_compiler_for", function()
			return "/usr/bin/g++"
		end, function()
			with_patch(build, "show_output", function()
				return 0
			end, function()
				with_patch(build, "run_cmd", function(_, _, done)
					done(3, {}, { "compile failed" })
					done(3, {}, { "compile failed" })
					return 1
				end, function()
					build.build_single(source, cb, { silent_success = true })
				end)
			end)
		end)
	end)

	harness.eq(finalize_stats.calls, 1)
	harness.eq(#calls, 1)
	harness.eq(calls[1].n, 2)
	harness.eq(calls[1].args[1], nil)
	local result = calls[1].args[2]
	harness.eq(result.ok, false)
	harness.eq(result.exit_code, 3)
	harness.truthy(result.reason:find("3", 1, true) ~= nil, "failure reason must carry exit code")
	harness.eq(result.artifact, nil)
	harness.eq(result.resolution, "not_requested")
	harness.eq(result.executable, nil)
	harness.eq(result.target, nil)
	harness.eq(result.candidates, nil)
	harness.eq(build.last.ok, false)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].data.ok, false)
	harness.eq(event_log[1].data.exit_code, 3)
	harness.eq(build.building, false)

	-- Early missing-compiler failure also settles once with a finalized result.
	local root2 = tmpdir("op-single-no-compiler")
	local source2 = root2 .. "/main.cpp"
	write_file(source2, { "int main() { return 0; }" })
	local cache2 = cache_path(source2)
	cache_paths[#cache_paths + 1] = cache2
	clear_events()
	local calls2, cb2 = new_callback()
	local finalize_stats2 = with_counting_finalize(function()
		with_patch(build, "find_compiler_for", function()
			return nil
		end, function()
			build.build_single(source2, cb2, { silent_success = true })
		end)
	end)
	harness.eq(finalize_stats2.calls, 1)
	harness.eq(#calls2, 1)
	harness.eq(calls2[1].n, 2)
	harness.eq(calls2[1].args[1], nil)
	local result2 = calls2[1].args[2]
	harness.eq(result2.ok, false)
	harness.eq(result2.exit_code, nil)
	harness.truthy(result2.reason:find("compiler", 1, true) ~= nil)
	harness.eq(vim.fn.isdirectory(cache2), 0, "missing compiler must not create cache dir")
	harness.eq(build.last.ok, false)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].data.ok, false)
	harness.eq(event_log[1].data.exit_code, nil)
	harness.eq(build.building, false)
end)

harness.test("cmake success snapshots options, captures validator once and returns result", function()
	local root = cmake_project("op-cmake-ok", true)
	local build_dir = root .. "/build"
	clear_events()
	clear_notifications()

	local validator_calls = {}
	local validator1 = function(dir, phase)
		validator_calls[#validator_calls + 1] = { dir = dir, phase = phase, which = 1 }
		return true
	end
	local validator2 = function(dir, phase)
		validator_calls[#validator_calls + 1] = { dir = dir, phase = phase, which = 2 }
		return true
	end
	local opts = {
		silent_success = true,
		build_dir = build_dir,
		configure_preset = "debug",
		build_preset = "release",
		cache_variables = { NESTED = { value = "old" } },
		validate_build_dir = validator1,
	}
	local pending
	local calls, cb = new_callback()
	local finalize_stats
	with_executables({ cmake = 1 }, function()
		with_patch(build, "run_cmd", function(cmd, _, done)
			harness.eq(cmd[1], "cmake")
			harness.eq(cmd[2], "--build")
			harness.eq(cmd[3], "--preset")
			harness.eq(cmd[4], "release")
			pending = done
			return 1
		end, function()
			finalize_stats = with_counting_finalize(function()
				build.cmake_build(root, cb, opts)
				harness.eq(build.building, true)
				harness.truthy(pending ~= nil, "build command must spawn")
				opts.build_dir = root .. "/mutated"
				opts.configure_preset = "mutated"
				opts.build_preset = "mutated"
				opts.cache_variables.NESTED.value = "mutated"
				opts.validate_build_dir = validator2
				pending(0, {}, {})
				pending(0, {}, {})
			end)
		end)
	end)

	harness.eq(finalize_stats.calls, 1)
	harness.eq(#calls, 1)
	harness.eq(calls[1].n, 2)
	harness.eq(calls[1].args[1], true)
	local result = calls[1].args[2]
	harness.eq(result.ok, true)
	harness.eq(result.project_kind, "cmake")
	harness.eq(result.root, root)
	harness.eq(result.build_dir, build_dir)
	harness.eq(result.source, nil)
	harness.eq(result.exit_code, 0)
	harness.eq(result.resolution, "not_requested")
	harness.eq(result.executable, nil)
	harness.eq(result.target, nil)
	harness.eq(result.candidates, nil)
	harness.eq(contract.validate(result), true)
	harness.eq(#validator_calls, 1)
	harness.eq(validator_calls[1].dir, build_dir)
	harness.eq(validator_calls[1].phase, "build")
	harness.eq(validator_calls[1].which, 1)
	harness.eq(build.last.ok, true)
	harness.eq(build.last.project.kind, "cmake")
	harness.eq(build.last.project.root, root)
	harness.eq(build.last.started, result.started)
	harness.eq(build.last.binary, nil)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].building, false)
	harness.eq(event_log[1].data.configure_preset, "debug")
	harness.eq(event_log[1].data.build_preset, "release")
	harness.eq(event_log[1].data.exit_code, 0)
	harness.eq(calls[1].building, false)
	harness.eq(build.building, false)
end)

harness.test("cmake failure and preflight refusal settle once with failed results", function()
	local root = cmake_project("op-cmake-fail", true)
	local build_dir = root .. "/build"
	clear_events()
	clear_notifications()

	local pending
	local calls, cb = new_callback()
	local finalize_stats
	with_executables({ cmake = 1 }, function()
		with_patch(build, "show_output", function()
			return 0
		end, function()
			with_patch(build, "run_cmd", function(_, _, done)
				pending = done
				return 1
			end, function()
				finalize_stats = with_counting_finalize(function()
					build.cmake_build(root, cb, {
						silent_success = true,
						build_dir = build_dir,
						configure_preset = "debug",
					})
					pending(7, {}, { "build failed" })
					pending(7, {}, { "build failed" })
				end)
			end)
		end)
	end)
	harness.eq(finalize_stats.calls, 1)
	harness.eq(#calls, 1)
	harness.eq(calls[1].n, 2)
	harness.eq(calls[1].args[1], false)
	local result = calls[1].args[2]
	harness.eq(result.ok, false)
	harness.eq(result.exit_code, 7)
	harness.truthy(result.reason:find("7", 1, true) ~= nil)
	harness.eq(result.resolution, "not_requested")
	harness.eq(result.artifact, nil)
	harness.eq(result.executable, nil)
	harness.eq(result.target, nil)
	harness.eq(result.candidates, nil)
	harness.eq(build.last.ok, false)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].data.ok, false)
	harness.eq(event_log[1].data.exit_code, 7)
	harness.eq(event_log[1].data.configure_preset, "debug")
	harness.eq(build.building, false)

	clear_events()
	local spawns = 0
	local calls2, cb2 = new_callback()
	local finalize_stats2
	with_executables({ cmake = 1 }, function()
		with_patch(build, "run_cmd", function()
			spawns = spawns + 1
			return 1
		end, function()
			finalize_stats2 = with_counting_finalize(function()
				build.cmake_build(root, cb2, {
					silent_success = true,
					build_dir = build_dir,
					validate_build_dir = function()
						return false, "blocked build"
					end,
				})
			end)
		end)
	end)
	harness.eq(spawns, 0)
	harness.eq(finalize_stats2.calls, 1)
	harness.eq(#calls2, 1)
	harness.eq(calls2[1].n, 2)
	harness.eq(calls2[1].args[1], false)
	local result2 = calls2[1].args[2]
	harness.eq(result2.ok, false)
	harness.eq(result2.exit_code, nil)
	harness.eq(result2.reason, "blocked build")
	harness.eq(result2.resolution, "not_requested")
	harness.eq(build.last.ok, false)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].data.ok, false)
	harness.eq(event_log[1].data.exit_code, nil)
	harness.eq(build.building, false)
end)

harness.test("standalone configure snapshots after lock and isolates Configured failures", function()
	local root = tmpdir("op-configure-snapshot")
	write_file(root .. "/CMakeLists.txt", { "cmake_minimum_required(VERSION 3.16)", "project(cfg CXX)" })
	local build_dir = root .. "/custom-build"
	clear_events()
	clear_notifications()

	local validator_calls = {}
	local validator1 = function(dir, phase)
		validator_calls[#validator_calls + 1] = { dir = dir, phase = phase, which = 1 }
		return true
	end
	local validator2 = function(dir, phase)
		validator_calls[#validator_calls + 1] = { dir = dir, phase = phase, which = 2 }
		return true
	end
	local nested = setmetatable({ label = "old" }, {
		__tostring = function(self)
			return self.label
		end,
	})
	local opts = {
		silent_success = true,
		build_dir = build_dir,
		configure_preset = "debug",
		cache_variables = { SIMPLE = "old", NESTED = nested },
		validate_build_dir = validator1,
	}
	local configured_calls = {}
	local real_events_configured = events.configured
	events.configured = function(info)
		configured_calls[#configured_calls + 1] = {
			info = vim.deepcopy(info),
			building = build.building,
		}
		error("configured stub boom")
	end
	notify_hook = function(msg)
		if msg:find("LeVIXCppConfigured event failed", 1, true) then
			error("notify boom")
		end
	end
	local real_executable = vim.fn.executable
	local mutated = false
	local captured_cmd
	local calls, cb = new_callback()
	local ok, err = pcall(function()
		with_patch(vim.fn, "executable", function(name)
			if name == "cmake" then
				if not mutated then
					mutated = true
					opts.build_dir = root .. "/mutated"
					opts.configure_preset = "mutated"
					opts.cache_variables.SIMPLE = "new"
					opts.cache_variables.NESTED.label = "new"
					opts.validate_build_dir = validator2
				end
				return 1
			end
			if name == "ninja" then
				return 0
			end
			return real_executable(name)
		end, function()
			with_patch(build, "run_cmd", function(cmd, _, done)
				captured_cmd = vim.deepcopy(cmd)
				done(0, {}, {})
				return 1
			end, function()
				build.cmake_configure(root, cb, opts)
			end)
		end)
	end)
	events.configured = real_events_configured
	notify_hook = nil
	if not ok then
		error(err, 0)
	end

	harness.truthy(captured_cmd ~= nil, "configure must spawn cmake")
	harness.eq(captured_cmd[1], "cmake")
	harness.eq(captured_cmd[2], "--preset")
	harness.eq(captured_cmd[3], "debug")
	local joined = table.concat(captured_cmd, " ")
	harness.truthy(joined:find("-DSIMPLE=old", 1, true) ~= nil, "simple cache value must be snapshotted")
	harness.truthy(joined:find("-DNESTED=old", 1, true) ~= nil, "nested cache value must be deep-copied")
	harness.eq(joined:find("mutated", 1, true), nil, "mutated configure inputs must not reach args")
	harness.eq(#validator_calls, 1)
	harness.eq(validator_calls[1].which, 1)
	harness.eq(validator_calls[1].dir, build_dir)
	harness.eq(validator_calls[1].phase, "configure")
	harness.eq(#configured_calls, 1, "Configured must be attempted once")
	harness.eq(configured_calls[1].info.root, root)
	harness.eq(configured_calls[1].info.build_dir, build_dir)
	harness.eq(configured_calls[1].info.configure_preset, "debug")
	harness.eq(configured_calls[1].info.internal, false)
	harness.eq(configured_calls[1].building, false, "standalone Configured fires after lock release")
	harness.eq(#calls, 1)
	harness.eq(calls[1].n, 1, "configure callback is scalar")
	harness.eq(calls[1].args[1], true)
	harness.eq(calls[1].building, false)
	harness.eq(#event_log, 0, "stubbed throwing emitter must not be retried")
	harness.truthy(has_notification("LeVIXCppConfigured event failed"), "emitter failure must be reported")
	harness.truthy(has_notification("configured stub boom"), "emitter error detail must be reported")
	harness.eq(build.building, false)
end)

harness.test("clean snapshots options after lock acquisition", function()
	local root = tmpdir("op-clean-snapshot")
	write_file(root .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(clean_snapshot CXX)",
	})
	local build_dir = root .. "/build"
	write_file(build_dir .. "/CMakeCache.txt", { "# cache" })
	write_file(build_dir .. "/artifact", { "binary" })
	local mutated_dir = root .. "/mutated-build"
	write_file(mutated_dir .. "/keep.txt", { "keep" })

	local validator_calls = {}
	local validator1 = function(dir, phase)
		validator_calls[#validator_calls + 1] = { dir = dir, phase = phase, which = 1 }
		return true
	end
	local validator2 = function(dir, phase)
		validator_calls[#validator_calls + 1] = { dir = dir, phase = phase, which = 2 }
		return true
	end
	local opts = {
		build_dir = build_dir,
		force = true,
		preset_dir = true,
		validate_build_dir = validator1,
	}
	local real_validate_root = build.validate_clean_root
	local mutated = false
	build.validate_clean_root = function(dir)
		if not mutated then
			mutated = true
			opts.build_dir = mutated_dir
			opts.force = false
			opts.preset_dir = false
			opts.validate_build_dir = validator2
		end
		return real_validate_root(dir)
	end
	local calls, cb = new_callback()
	local ok, err = pcall(build.cmake_clean, root, cb, opts)
	build.validate_clean_root = real_validate_root
	if not ok then
		error(err, 0)
	end

	harness.eq(#calls, 1)
	harness.eq(calls[1].n, 1)
	harness.eq(calls[1].args[1], true)
	harness.eq(vim.fn.isdirectory(build_dir), 0, "clean must delete the snapshotted build dir")
	harness.truthy(vim.fn.isdirectory(mutated_dir) == 1, "mutated build dir must not be targeted")
	harness.eq(#validator_calls, 2, "snapshotted validator runs for initial and final preflight")
	harness.eq(validator_calls[1].which, 1)
	harness.eq(validator_calls[2].which, 1)
	harness.eq(validator_calls[1].dir, build_dir)
	harness.eq(build.building, false)
end)

harness.test("lock rejection reads no options, finalizes nothing and preserves state", function()
	local root = cmake_project("op-lock-reject", true)
	local build_dir = root .. "/build"
	clear_events()
	clear_notifications()

	local sentinel = { ok = false, sentinel = true }
	local saved_last = build.last
	build.last = sentinel
	local pending
	local active_calls, active_cb = new_callback()
	local finalize_stats
	with_executables({ cmake = 1 }, function()
		with_patch(build, "run_cmd", function(_, _, done)
			pending = done
			return 1
		end, function()
			finalize_stats = with_counting_finalize(function(stats)
				local ok, err = pcall(function()
					build.cmake_build(root, active_cb, { silent_success = true, build_dir = build_dir })
					harness.eq(build.building, true)
					harness.truthy(pending ~= nil)

					local reads = 0
					local rejected_build_opts = setmetatable({}, {
						__index = function()
							reads = reads + 1
							return nil
						end,
					})
					local rejected_build_calls, rejected_build_cb = new_callback()
					build.cmake_build(root, rejected_build_cb, rejected_build_opts)
					harness.eq(reads, 0, "rejected build must not snapshot caller opts")
					harness.eq(#rejected_build_calls, 1)
					harness.eq(rejected_build_calls[1].n, 1)
					harness.eq(rejected_build_calls[1].args[1], false)
					harness.eq(rejected_build_calls[1].events_at_call, 0)

					local configure_reads = 0
					local rejected_configure_opts = setmetatable({}, {
						__index = function()
							configure_reads = configure_reads + 1
							return nil
						end,
					})
					local rejected_configure_calls, rejected_configure_cb = new_callback()
					build.cmake_configure(root, rejected_configure_cb, rejected_configure_opts)
					harness.eq(configure_reads, 0, "rejected configure must not snapshot caller opts")
					harness.eq(#rejected_configure_calls, 1)
					harness.eq(rejected_configure_calls[1].n, 1)
					harness.eq(rejected_configure_calls[1].args[1], false)
					harness.eq(rejected_configure_calls[1].events_at_call, 0)

					local single_reads = 0
					local rejected_single_opts = setmetatable({}, {
						__index = function()
							single_reads = single_reads + 1
							return nil
						end,
					})
					local rejected_single_calls, rejected_single_cb = new_callback()
					build.build_single(root .. "/main.cpp", rejected_single_cb, rejected_single_opts)
					harness.eq(single_reads, 0, "rejected single build must not snapshot caller opts")
					harness.eq(#rejected_single_calls, 1)
					harness.eq(rejected_single_calls[1].n, 1)
					harness.eq(rejected_single_calls[1].args[1], nil)
					harness.eq(rejected_single_calls[1].events_at_call, 0)

					local clean_reads = 0
					local rejected_clean_opts = setmetatable({}, {
						__index = function()
							clean_reads = clean_reads + 1
							return nil
						end,
					})
					local rejected_clean_calls, rejected_clean_cb = new_callback()
					build.cmake_clean(root, rejected_clean_cb, rejected_clean_opts)
					harness.eq(clean_reads, 0, "rejected clean must not snapshot caller opts")
					harness.eq(#rejected_clean_calls, 1)
					harness.eq(rejected_clean_calls[1].n, 1)
					harness.eq(rejected_clean_calls[1].args[1], false)
					harness.eq(rejected_clean_calls[1].events_at_call, 0)

					harness.eq(stats.calls, 0, "rejected attempts must not finalize")
					harness.eq(#event_log, 0, "rejected attempts emit no events")
					harness.eq(build.last, sentinel, "rejected attempts leave M.last untouched")
					harness.eq(build.building, true, "rejected attempts leave the active lock held")
				end)
				if pending then
					pending(0, {}, {})
				end
				if not ok then
					error(err, 0)
				end
			end)
		end)
	end)
	build.last = saved_last

	harness.eq(finalize_stats.calls, 1, "only the accepted build finalizes")
	harness.eq(#active_calls, 1)
	harness.eq(active_calls[1].n, 2)
	harness.eq(active_calls[1].args[1], true)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].event, "LeVIXCppBuilt")
	harness.eq(build.building, false)
end)

harness.test("late duplicate build callbacks cannot settle twice or release a newer lock", function()
	local root = cmake_project("op-late-build", true)
	local build_dir = root .. "/build"
	clear_events()
	clear_notifications()

	local pending = {}
	local calls1, cb1 = new_callback()
	local calls2, cb2 = new_callback()
	local finalize_stats
	with_executables({ cmake = 1 }, function()
		with_patch(build, "run_cmd", function(_, _, done)
			pending[#pending + 1] = done
			return 1
		end, function()
			finalize_stats = with_counting_finalize(function(stats)
				build.cmake_build(root, cb1, { silent_success = true, build_dir = build_dir })
				local first = pending[1]
				harness.truthy(first ~= nil)
				first(0, {}, {})
				first(0, {}, {})
				harness.eq(#calls1, 1)
				harness.eq(stats.calls, 1)
				harness.eq(#event_log, 1)
				harness.eq(build.building, false)

				build.cmake_build(root, cb2, { silent_success = true, build_dir = build_dir })
				harness.eq(build.building, true, "second operation must own the lock")
				first(0, {}, {})
				harness.eq(build.building, true, "late old callback must not release the newer lock")
				harness.eq(#calls1, 1, "late old callback must not call old callback again")
				harness.eq(stats.calls, 1, "late old callback must not finalize again")
				harness.eq(#event_log, 1, "late old callback must not emit again")
				pending[2](0, {}, {})
			end)
		end)
	end)

	harness.eq(#calls2, 1)
	harness.eq(calls2[1].args[1], true)
	harness.eq(finalize_stats.calls, 2)
	harness.eq(#event_log, 2)
	harness.eq(event_log[2].event, "LeVIXCppBuilt")
	harness.eq(build.building, false)
end)

harness.test("finalization failure releases lock safely with one-argument legacy callback", function()
	local root = tmpdir("op-finalize-fail-single")
	local source = root .. "/main.cpp"
	write_file(source, { "int main() { return 0; }" })
	local cache = cache_path(source)
	cache_paths[#cache_paths + 1] = cache
	local output = cache .. "/main"
	clear_events()
	clear_notifications()

	local saved_last = build.last
	local sentinel = { ok = "sentinel" }
	build.last = sentinel
	local real_finalize = contract.finalize
	local finalize_calls = 0
	local bad_error = setmetatable({}, {
		__tostring = function()
			error("tostring boom")
		end,
	})
	contract.finalize = function()
		finalize_calls = finalize_calls + 1
		error(bad_error)
	end
	local calls, cb = new_callback()
	local ok, err = pcall(function()
		with_patch(build, "find_compiler_for", function()
			return "/usr/bin/g++"
		end, function()
			with_patch(build, "run_cmd", function(_, _, done)
				write_file(output, { "binary" })
				done(0, {}, {})
				done(0, {}, {})
				return 1
			end, function()
				build.build_single(source, cb, { silent_success = true })
			end)
		end)
	end)
	contract.finalize = real_finalize
	if not ok then
		build.last = saved_last
		error(err, 0)
	end
	harness.eq(finalize_calls, 1)
	harness.eq(#calls, 1, "failure callback must run once")
	harness.eq(calls[1].n, 1, "failure callback receives one argument only")
	harness.eq(calls[1].args[1], nil, "single legacy failure value is nil")
	harness.eq(build.last, sentinel, "finalization failure must not write M.last")
	harness.eq(#event_log, 0, "finalization failure emits no Built event")
	harness.eq(build.building, false, "finalization failure releases owned lock")
	harness.truthy(has_notification("build result finalization failed"), "unprintable failure must be reported")
	harness.truthy(has_notification("<unprintable error>"), "safe fallback detail must be reported")

	-- CMake finalization failure: legacy false, reporting protected from notify errors.
	local root2 = cmake_project("op-finalize-fail-cmake", true)
	local build_dir = root2 .. "/build"
	clear_events()
	clear_notifications()
	local sentinel2 = { ok = "sentinel2" }
	build.last = sentinel2
	local finalize_calls2 = 0
	contract.finalize = function()
		finalize_calls2 = finalize_calls2 + 1
		return nil, "invalid finalized result"
	end
	notify_hook = function(msg)
		if msg:find("build result finalization failed", 1, true) then
			error("notify failure boom")
		end
	end
	local calls2, cb2 = new_callback()
	local ok2, err2 = pcall(function()
		with_executables({ cmake = 1 }, function()
			with_patch(build, "run_cmd", function(_, _, done)
				done(0, {}, {})
				done(0, {}, {})
				return 1
			end, function()
				build.cmake_build(root2, cb2, { silent_success = true, build_dir = build_dir })
			end)
		end)
	end)
	contract.finalize = real_finalize
	notify_hook = nil
	build.last = saved_last
	if not ok2 then
		error(err2, 0)
	end
	harness.eq(finalize_calls2, 1)
	harness.eq(#calls2, 1)
	harness.eq(calls2[1].n, 1)
	harness.eq(calls2[1].args[1], false)
	harness.eq(#event_log, 0)
	harness.eq(build.building, false)
	harness.truthy(has_notification("build result finalization failed"), "finalization failure must be reported")
	harness.truthy(has_notification("invalid finalized result"), "finalization detail must be reported")
end)

harness.test("implicit configure forwards a private snapshot and parent owns the lock", function()
	local root = cmake_project("op-implicit-snapshot", false)
	local build_dir = root .. "/custom-build"
	clear_events()
	clear_notifications()

	local nested = setmetatable({ label = "old" }, {
		__tostring = function(self)
			return self.label
		end,
	})
	local validator_calls = {}
	local validator1 = function(dir, phase)
		validator_calls[#validator_calls + 1] = { dir = dir, phase = phase, which = 1 }
		return true
	end
	local validator2 = function(dir, phase)
		validator_calls[#validator_calls + 1] = { dir = dir, phase = phase, which = 2 }
		return true
	end
	local opts = {
		silent_success = true,
		build_dir = build_dir,
		configure_preset = "debug",
		build_preset = "release",
		cache_variables = { MODE = nested },
		validate_build_dir = validator1,
	}
	local captured_configure = nil
	local configure_cb = nil
	local build_cb = nil
	local captured_build_cmd = nil
	local calls, cb = new_callback()
	local finalize_stats = with_counting_finalize(function()
		with_patch(build, "cmake_configure", function(configure_root, done, configure_opts)
			captured_configure = {
				root = configure_root,
				opts = configure_opts,
			}
			configure_cb = done
		end, function()
			build.cmake_build(root, cb, opts)
		end)
		harness.truthy(captured_configure ~= nil, "implicit configure must be called")
		harness.eq(build.building, true, "parent owns lock across implicit configure")
		harness.eq(captured_configure.root, root)
		harness.eq(captured_configure.opts.internal, true)
		harness.eq(captured_configure.opts.build_dir, build_dir)
		harness.eq(captured_configure.opts.configure_preset, "debug")
		harness.eq(captured_configure.opts.validate_build_dir, validator1)
		harness.truthy(captured_configure.opts._owner_active() == true)

		opts.build_dir = root .. "/mutated"
		opts.configure_preset = "mutated"
		opts.build_preset = "mutated"
		opts.cache_variables.MODE.label = "mutated"
		opts.validate_build_dir = validator2
		harness.eq(captured_configure.opts.build_dir, build_dir)
		harness.eq(captured_configure.opts.configure_preset, "debug")
		harness.eq(captured_configure.opts.cache_variables.MODE.label, "old", "nested cache value must be deep-copied")
		harness.truthy(
			captured_configure.opts.cache_variables.MODE ~= nested,
			"nested cache table must not alias caller table"
		)
		harness.eq(captured_configure.opts.validate_build_dir, validator1)

		local build_spawns = 0
		with_patch(build, "run_cmd", function(cmd, _, done)
			build_spawns = build_spawns + 1
			captured_build_cmd = vim.deepcopy(cmd)
			build_cb = done
			return 1
		end, function()
			configure_cb(true)
			configure_cb(true)
			configure_cb(false)
		end)
		harness.eq(build_spawns, 1, "duplicate configure callbacks must not continue twice")
		harness.truthy(captured_build_cmd ~= nil, "parent must spawn build after configure success")
		harness.eq(captured_build_cmd[1], "cmake")
		harness.eq(captured_build_cmd[2], "--build")
		harness.eq(captured_build_cmd[3], "--preset")
		harness.eq(captured_build_cmd[4], "release")
		harness.eq(build.building, true)
		build_cb(0, {}, {})
		configure_cb(true)
	end)

	harness.eq(finalize_stats.calls, 1)
	harness.eq(#calls, 1)
	harness.eq(calls[1].n, 2)
	harness.eq(calls[1].args[1], true)
	local result = calls[1].args[2]
	harness.eq(result.ok, true)
	harness.eq(result.build_dir, build_dir)
	harness.eq(result.configure_preset, nil, "preset fields are event payload, not result fields")
	harness.eq(#validator_calls, 1)
	harness.eq(validator_calls[1].which, 1)
	harness.eq(validator_calls[1].phase, "build")
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].event, "LeVIXCppBuilt")
	harness.eq(event_log[1].data.configure_preset, "debug")
	harness.eq(event_log[1].data.build_preset, "release")
	harness.eq(build.building, false)
end)

harness.test("implicit configure failure finalizes the parent failure with configure metadata", function()
	local root = cmake_project("op-implicit-fail", false)
	clear_events()
	clear_notifications()

	local configure_done
	local configure_calls = 0
	local build_calls = 0
	local calls, cb = new_callback()
	local finalize_stats = with_counting_finalize(function()
		with_executables({ cmake = 1, ninja = 0 }, function()
			with_patch(build, "show_output", function()
				return 0
			end, function()
				with_patch(build, "run_cmd", function(cmd, _, done)
					if cmd[2] == "--build" then
						build_calls = build_calls + 1
					else
						configure_calls = configure_calls + 1
						configure_done = done
					end
					return 1
				end, function()
					build.cmake_build(root, cb, { silent_success = true })
					harness.eq(build.building, true)
					harness.truthy(configure_done ~= nil)
					configure_done(3, {}, { "configure failed" })
					configure_done(0, {}, {})
				end)
			end)
		end)
	end)

	harness.eq(configure_calls, 1)
	harness.eq(build_calls, 0, "failed configure must not spawn build")
	harness.eq(finalize_stats.calls, 1)
	harness.eq(#calls, 1)
	harness.eq(calls[1].n, 2)
	harness.eq(calls[1].args[1], false)
	local result = calls[1].args[2]
	harness.eq(result.ok, false)
	harness.eq(result.exit_code, nil)
	harness.eq(result.reason, "implicit cmake configure failed")
	harness.eq(result.metadata.phase, "configure")
	harness.eq(result.resolution, "not_requested")
	harness.eq(result.executable, nil)
	harness.eq(result.target, nil)
	harness.eq(result.candidates, nil)
	harness.eq(build.last.ok, false)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].event, "LeVIXCppBuilt")
	harness.eq(event_log[1].data.ok, false)
	harness.eq(event_log[1].data.exit_code, nil)
	harness.eq(build.building, false)
end)

harness.test("internal configure ignores late completion after parent settlement", function()
	local root = tmpdir("op-internal-inactive")
	write_file(root .. "/CMakeLists.txt", { "cmake_minimum_required(VERSION 3.16)", "project(inactive CXX)" })
	local build_dir = root .. "/build"
	clear_events()
	clear_notifications()

	local pending
	local calls, cb = new_callback()
	local show_calls = 0
	with_executables({ cmake = 1, ninja = 0 }, function()
		with_patch(build, "show_output", function()
			show_calls = show_calls + 1
			return 0
		end, function()
			with_patch(build, "run_cmd", function(_, _, done)
				pending = done
				return 1
			end, function()
				build.cmake_configure(root, cb, {
					internal = true,
					silent_success = true,
					build_dir = build_dir,
					_owner_active = function()
						return false
					end,
				})
				harness.truthy(pending ~= nil)
				harness.eq(build.building, false, "internal configure never owns a standalone lock")
				pending(0, {}, { "late configure output" })
				pending(0, {}, {})
			end)
		end)
	end)

	harness.eq(#calls, 0, "late internal configure must not invoke parent callback")
	harness.eq(#event_log, 0, "late internal configure must not emit Configured")
	harness.eq(show_calls, 0, "late completion must not display output")
	harness.eq(has_notification("cmake configure ok"), false, "late completion must not notify success")
	harness.eq(build.building, false)
end)

harness.test("caller-side Built and internal Configured failures cannot block continuation", function()
	local root = cmake_project("op-events-built", true)
	local build_dir = root .. "/build"
	clear_events()
	clear_notifications()

	local calls, cb = new_callback()
	local event_stub_calls = 0
	local real_events_built = events.built
	events.built = function()
		event_stub_calls = event_stub_calls + 1
		error("built stub boom")
	end
	notify_hook = function(msg)
		if msg:find("LeVIXCppBuilt event failed", 1, true) then
			error("notify built boom")
		end
	end
	local finalize_stats
	local ok, err = pcall(function()
		with_executables({ cmake = 1 }, function()
			with_patch(build, "run_cmd", function(_, _, done)
				done(0, {}, {})
				return 1
			end, function()
				finalize_stats = with_counting_finalize(function()
					build.cmake_build(root, cb, { silent_success = true, build_dir = build_dir })
				end)
			end)
		end)
	end)
	events.built = real_events_built
	notify_hook = nil
	if not ok then
		error(err, 0)
	end
	harness.eq(finalize_stats.calls, 1)
	harness.eq(#calls, 1)
	harness.eq(calls[1].n, 2)
	harness.eq(calls[1].args[1], true)
	harness.eq(event_stub_calls, 1, "failed emitter must not be retried")
	harness.eq(#event_log, 0)
	harness.truthy(has_notification("LeVIXCppBuilt event failed"))
	harness.truthy(has_notification("built stub boom"))
	harness.eq(build.building, false)

	-- Internal Configured emitter failure must not block the parent build.
	local root2 = cmake_project("op-events-internal", false)
	clear_events()
	clear_notifications()
	local configured_stub_calls = 0
	local real_events_configured = events.configured
	events.configured = function()
		configured_stub_calls = configured_stub_calls + 1
		error("internal configured stub boom")
	end
	notify_hook = function(msg)
		if msg:find("LeVIXCppConfigured event failed", 1, true) then
			error("notify configured boom")
		end
	end
	local calls2, cb2 = new_callback()
	local finalize_stats2
	local spawned = {}
	local ok2, err2 = pcall(function()
		with_executables({ cmake = 1, ninja = 0 }, function()
			with_patch(build, "run_cmd", function(cmd, _, done)
				spawned[#spawned + 1] = cmd
				done(0, {}, {})
				return 1
			end, function()
				finalize_stats2 = with_counting_finalize(function()
					build.cmake_build(root2, cb2, {
						silent_success = true,
						configure_preset = "debug",
					})
				end)
			end)
		end)
	end)
	events.configured = real_events_configured
	notify_hook = nil
	if not ok2 then
		error(err2, 0)
	end
	harness.eq(configured_stub_calls, 1)
	harness.eq(#spawned, 2, "parent must still continue to the build command")
	harness.eq(finalize_stats2.calls, 1)
	harness.eq(#calls2, 1)
	harness.eq(calls2[1].n, 2)
	harness.eq(calls2[1].args[1], true)
	harness.eq(calls2[1].args[2].ok, true)
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].event, "LeVIXCppBuilt")
	harness.truthy(has_notification("LeVIXCppConfigured event failed"))
	harness.truthy(has_notification("internal configured stub boom"))
	harness.eq(build.building, false)
end)

for _, dir in ipairs(cache_paths) do
	vim.fn.delete(dir, "rf")
end
vim.api.nvim_del_augroup_by_id(watch_group)
vim.notify = real_notify
cleanup_windows()
for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("Phase 3 build operation tests")
os.exit(ok and 0 or 1)
