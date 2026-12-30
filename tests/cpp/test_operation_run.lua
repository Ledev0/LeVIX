-- Phase 3 test: run/debug consume explicit finalized results and captured
-- command-flow snapshots; never read the legacy M.last mirror.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_operation_run.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local cpp = require("core.levix.cpp")
local build = require("core.levix.cpp.build")
local contract = require("core.levix.cpp.build_result")
local project_mod = require("core.levix.cpp.project")
local runner = require("core.levix.runner")
local debug = require("core.levix.cpp.debug")

local temp_dirs = {}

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

local function make_executable(path)
	write_file(path, { "" })
	vim.fn.setfperm(path, "rwxr-xr-x")
end

local function open_source(path)
	write_file(path, { "int main() { return 0; }" })
	vim.cmd("edit " .. vim.fn.fnameescape(path))
	return path
end

local function cleanup_windows()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
		if ok and cfg.relative ~= "" then
			pcall(vim.api.nvim_win_close, win, true)
		end
	end
end

local function with_patches(patches, fn)
	local saved = {}
	for index, patch in ipairs(patches) do
		saved[index] = patch[1][patch[2]]
		patch[1][patch[2]] = patch[3]
	end
	local ok, err = pcall(fn)
	for index = #patches, 1, -1 do
		local patch = patches[index]
		patch[1][patch[2]] = saved[index]
	end
	if not ok then
		error(err, 0)
	end
end

local function finalized(spec)
	local result, err = contract.finalize(spec)
	if not result then
		error("invalid test build result: " .. tostring(err), 0)
	end
	return result
end

local function make_result(root, build_dir, kind, overrides)
	local spec = {
		ok = true,
		project_kind = kind,
		root = root,
		build_dir = build_dir,
		started = 1234.5,
		exit_code = 0,
		resolution = "not_requested",
	}
	for key, value in pairs(overrides or {}) do
		spec[key] = value
	end
	return finalized(spec)
end

local function candidate(path, name, unchanged)
	return {
		name = name or vim.fn.fnamemodify(path, ":t"),
		path = path,
		mtime = unchanged and 100 or 200,
		declared = true,
		unchanged = unchanged == true,
		verified = true,
	}
end

local function selection(candidates, extra)
	local result = {
		candidates = candidates,
		verified = true,
		target_aware = true,
		skipped = 0,
	}
	for key, value in pairs(extra or {}) do
		result[key] = value
	end
	return result
end

local function poison_last(counter)
	return setmetatable({}, {
		__index = function(_, key)
			counter.reads = counter.reads + 1
			error("M.last must not be read: " .. tostring(key))
		end,
	})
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

local event_log = {}
local watch_group = vim.api.nvim_create_augroup("LeVIXTestOperationRunWatch", { clear = true })
vim.api.nvim_create_autocmd("User", {
	group = watch_group,
	pattern = "LeVIXCppBuilt",
	callback = function(args)
		event_log[#event_log + 1] = {
			event = "LeVIXCppBuilt",
			data = vim.deepcopy(args.data),
			building = build.building,
		}
	end,
})

local function clear_events()
	event_log = {}
end

local function test(name, fn)
	harness.test(name, function()
		cpp.set_context_resolver(nil)
		clear_notifications()
		clear_events()
		local ok, err = pcall(fn)
		cleanup_windows()
		cpp.set_context_resolver(nil)
		if not ok then
			error(err, 0)
		end
	end)
end

test("cmake run consumes explicit result, raw build dir and picker snapshot", function()
	local root = tmpdir("run-explicit")
	local source = open_source(root .. "/main.cpp")
	local flow_dir = root .. "/flow-build"
	local result_dir = root .. "/result build:debug"
	local nested = { label = "old" }
	local project = {
		kind = "cmake",
		root = root,
		source = source,
		build_dir = flow_dir,
		configure_preset = "flow-configure",
		build_preset = "flow-build",
		cache_variables = { NESTED = nested },
		preset_dir = true,
		target = nil,
	}
	local function validator1()
		return true
	end
	local function validator2()
		return true
	end
	project.validate_build_dir = validator1
	local result = make_result(root, result_dir, "cmake")
	local app = candidate(result_dir .. "/bin/app", "app", false)
	local tool = candidate(result_dir .. "/tools/tool", "tool", true)

	local build_call, discovery_call, select_call, run_call
	local poison_counter = { reads = 0 }
	local poison = poison_last(poison_counter)

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "last", poison },
		{ build, "resolve_executables", function()
			error("legacy resolve_executables must not be called")
		end },
		{ build, "cmake_build", function(build_root, callback, opts)
			build_call = { root = build_root, opts = opts }
			project.root = root .. "/mutated-root"
			project.build_dir = root .. "/mutated-build"
			project.target = "mutated"
			project.validate_build_dir = validator2
			nested.label = "new"
			callback(true, result)
		end },
		{ build, "discover_candidates", function(build_dir, state, opts)
			discovery_call = { dir = build_dir, state = vim.deepcopy(state), opts = opts }
			return selection({ app, tool })
		end },
		{ vim.ui, "select", function(items, opts, on_choice)
			select_call = {
				items = items,
				prompt = opts.prompt,
				labels = { opts.format_item(items[1]), opts.format_item(items[2]) },
			}
			on_choice(items[2])
		end },
		{ runner, "exec_cmd", function(cmd, cwd)
			run_call = { cmd = cmd, cwd = cwd }
		end },
	}, function()
		cpp.run()
		harness.eq(build.last, poison, "M.last mirror must remain untouched by run")
	end)

	harness.truthy(build_call ~= nil, "cmake_build must be called")
	harness.eq(build_call.root, root, "build must use captured project root")
	harness.eq(build_call.opts.silent_success, true)
	harness.eq(build_call.opts.build_dir, flow_dir, "flow build_dir snapshot")
	harness.eq(build_call.opts.configure_preset, "flow-configure")
	harness.eq(build_call.opts.build_preset, "flow-build")
	harness.eq(build_call.opts.preset_dir, true)
	harness.eq(build_call.opts.validate_build_dir, validator1, "validator captured once before mutation")
	harness.eq(build_call.opts.cache_variables.NESTED.label, "old", "nested cache snapshot immunity")
	harness.truthy(build_call.opts.cache_variables ~= project.cache_variables, "cache table must be copied")
	harness.truthy(build_call.opts.cache_variables.NESTED ~= nested, "nested cache table must be copied")

	harness.truthy(discovery_call ~= nil, "discover_candidates must be called")
	harness.eq(discovery_call.dir, result_dir, "discovery uses explicit finalized result build_dir")
	harness.eq(discovery_call.state.ok, true)
	harness.eq(discovery_call.state.started, 1234.5, "discovery state uses explicit result started")
	harness.eq(discovery_call.opts, nil)

	harness.truthy(select_call ~= nil, "multiple candidates require the picker")
	harness.eq(#select_call.items, 2)
	harness.eq(select_call.items[1].path, app.path)
	harness.eq(select_call.items[2].path, tool.path)
	harness.eq(select_call.labels[1], "bin/app")
	harness.eq(select_call.labels[2], "tools/tool  [unchanged]")

	harness.truthy(run_call ~= nil, "selected candidate must be executed")
	harness.eq(run_call.cmd, vim.fn.shellescape(tool.path), "runner receives the picked explicit candidate")
	harness.eq(run_call.cwd, root, "runner cwd must use captured flow root")
	harness.eq(poison_counter.reads, 0, "run path must not read M.last")
end)

test("cmake debug matches captured target before picker and ignores live mutations", function()
	local root = tmpdir("debug-target")
	local source = open_source(root .. "/main.cpp")
	local flow_dir = root .. "/flow-build"
	local result_dir = root .. "/result-debug"
	local project = {
		kind = "cmake",
		root = root,
		source = source,
		build_dir = flow_dir,
		target = "beta",
	}
	local result = make_result(root, result_dir, "cmake")
	local alpha = candidate(result_dir .. "/alpha", "alpha", false)
	local beta = candidate(result_dir .. "/beta", "beta", true)
	local build_call, discovery_call, select_calls, launch_call
	local poison_counter = { reads = 0 }
	local poison = poison_last(poison_counter)

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "last", poison },
		{ build, "cmake_build", function(build_root, callback, opts)
			build_call = { root = build_root, opts = opts }
			project.target = "mutated-target"
			project.root = root .. "/mutated-root"
			callback(true, result)
		end },
		{ build, "discover_candidates", function(build_dir, state)
			discovery_call = { dir = build_dir, state = vim.deepcopy(state) }
			return selection({ alpha, beta })
		end },
		{ vim.ui, "select", function()
			select_calls = (select_calls or 0) + 1
		end },
		{ debug, "launch", function(binary, cwd)
			launch_call = { binary = binary, cwd = cwd }
			return true
		end },
	}, function()
		cpp.debug()
	end)

	harness.eq(build_call.opts.build_dir, flow_dir)
	harness.eq(discovery_call.dir, result_dir)
	harness.eq(select_calls, nil, "matching target must bypass the picker")
	harness.truthy(launch_call ~= nil, "debugger must launch")
	harness.eq(launch_call.binary, beta.path, "captured target selects its candidate")
	harness.eq(launch_call.cwd, root, "debugger cwd must use captured flow root")
	harness.eq(poison_counter.reads, 0, "debug path must not read M.last")
end)

test("missing selected target warns and falls back to the picker", function()
	local root = tmpdir("run-target-missing")
	local source = open_source(root .. "/main.cpp")
	local result_dir = root .. "/result-missing"
	local project = {
		kind = "cmake",
		root = root,
		source = source,
		build_dir = root .. "/flow-build",
		target = "missing-target",
	}
	local result = make_result(root, result_dir, "cmake")
	local alpha = candidate(result_dir .. "/alpha", "alpha", false)
	local beta = candidate(result_dir .. "/beta", "beta", true)
	local select_call, run_call, launch_calls
	local poison_counter = { reads = 0 }
	local poison = poison_last(poison_counter)

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "last", poison },
		{ build, "cmake_build", function(_, callback)
			callback(true, result)
		end },
		{ build, "discover_candidates", function()
			return selection({ alpha, beta })
		end },
		{ vim.ui, "select", function(items, _, on_choice)
			select_call = { items = items }
			on_choice(items[1])
		end },
		{ runner, "exec_cmd", function(cmd, cwd)
			run_call = { cmd = cmd, cwd = cwd }
		end },
		{ debug, "launch", function()
			launch_calls = (launch_calls or 0) + 1
		end },
	}, function()
		cpp.run()
		cpp.debug()
	end)

	harness.truthy(select_call ~= nil, "missing target with multiple candidates must open the picker")
	harness.eq(#select_call.items, 2)
	harness.truthy(
		has_notification("selected target missing-target is not in this build"),
		"missing target must warn before falling back"
	)
	harness.truthy(run_call ~= nil, "picker selection must run")
	harness.eq(run_call.cmd, vim.fn.shellescape(alpha.path))
	harness.eq(run_call.cwd, root)
	harness.truthy(launch_calls ~= nil, "debug fallback must also launch")
	harness.eq(poison_counter.reads, 0)
end)

test("single run consumes finalized artifact and captured source/root", function()
	local root = tmpdir("run-single")
	local source = open_source(root .. "/single.cpp")
	local artifact = root .. "/cache/single-result"
	local project = {
		kind = "single",
		root = root,
		source = source,
	}
	local result = make_result(root, root .. "/cache", "single", {
		source = source,
		artifact = artifact,
	})
	local build_call, run_call
	local poison_counter = { reads = 0 }
	local poison = poison_last(poison_counter)

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "last", poison },
		{ build, "build_single", function(build_source, callback, opts)
			build_call = { source = build_source, opts = opts }
			project.source = root .. "/mutated.cpp"
			project.root = root .. "/mutated-root"
			callback("legacy-ignored", result)
		end },
		{ runner, "exec_cmd", function(cmd, cwd)
			run_call = { cmd = cmd, cwd = cwd }
		end },
	}, function()
		cpp.run()
	end)

	harness.eq(build_call.source, source, "single build uses captured source")
	harness.eq(build_call.opts.silent_success, true)
	harness.truthy(run_call ~= nil, "single result must run")
	harness.eq(run_call.cmd, vim.fn.shellescape(artifact), "run uses finalized artifact, not legacy arg")
	harness.eq(run_call.cwd, root, "single run cwd uses captured flow root")
	harness.eq(poison_counter.reads, 0)
end)

test("single debug reaches the manual codelldb launch config with explicit artifact", function()
	local root = tmpdir("debug-single")
	local source = open_source(root .. "/single-debug.cpp")
	local artifact = root .. "/bin/single-debug"
	make_executable(artifact)
	local project = {
		kind = "single",
		root = root,
		source = source,
	}
	local result = make_result(root, root .. "/cache", "single", {
		source = source,
		artifact = artifact,
	})
	local dap_call
	local fake_dap = {
		adapters = { codelldb = {} },
		run = function(config)
			dap_call = config
		end,
	}
	local poison_counter = { reads = 0 }
	local poison = poison_last(poison_counter)

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "last", poison },
		{ build, "build_single", function(_, callback)
			project.root = root .. "/mutated-root"
			callback("legacy-ignored", result)
		end },
		{ package.loaded, "dap", fake_dap },
	}, function()
		cpp.debug()
	end)

	harness.truthy(dap_call ~= nil, "manual codelldb launch must be invoked")
	harness.eq(dap_call.name, "LeVIX C++ (built binary)")
	harness.eq(dap_call.type, "codelldb")
	harness.eq(dap_call.request, "launch")
	harness.eq(dap_call.program, artifact, "debug program uses finalized artifact")
	harness.eq(dap_call.cwd, root, "debug cwd uses captured flow root")
	harness.eq(dap_call.stopOnEntry, true)
	harness.eq(poison_counter.reads, 0)
end)

test("failed or mismatched build callbacks never reach run, debug or discovery", function()
	local root = tmpdir("run-failed")
	local source = open_source(root .. "/failed.cpp")
	local result_dir = root .. "/failed-build"
	local failed = make_result(root, result_dir, "cmake", {
		ok = false,
		exit_code = 4,
		reason = "build failed with exit code 4",
	})
	local success = make_result(root, result_dir, "cmake")
	local failed_single = make_result(root, root .. "/cache", "single", {
		ok = false,
		source = source,
		reason = "compile failed",
	})
	local project = {
		kind = "cmake",
		root = root,
		source = source,
		build_dir = root .. "/flow-build",
	}
	local cmake_callbacks = {
		function(callback)
			callback(false, failed)
		end,
		function(callback)
			callback(true, failed)
		end,
		function(callback)
			callback(false, success)
		end,
	}
	local cmake_index = 0
	local single_callbacks = {
		function(callback)
			callback(nil, failed_single)
		end,
		function(callback)
			callback("legacy-binary", failed_single)
		end,
	}
	local single_index = 0
	local discovery_calls, select_calls, runner_calls, launch_calls = 0, 0, 0, 0
	local poison_counter = { reads = 0 }
	local poison = poison_last(poison_counter)

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "last", poison },
		{ build, "cmake_build", function(_, callback)
			cmake_index = cmake_index + 1
			cmake_callbacks[cmake_index](callback)
		end },
		{ build, "build_single", function(_, callback)
			single_index = single_index + 1
			single_callbacks[single_index](callback)
		end },
		{ build, "discover_candidates", function()
			discovery_calls = discovery_calls + 1
			error("discovery must not run after a failed build")
		end },
		{ vim.ui, "select", function()
			select_calls = select_calls + 1
		end },
		{ runner, "exec_cmd", function()
			runner_calls = runner_calls + 1
		end },
		{ debug, "launch", function()
			launch_calls = launch_calls + 1
		end },
	}, function()
		cpp.run()
		cpp.debug()
		cpp.run()
		project.kind = "single"
		cpp.run()
		cpp.debug()
	end)

	harness.eq(cmake_index, 3)
	harness.eq(single_index, 2)
	harness.eq(discovery_calls, 0)
	harness.eq(select_calls, 0)
	harness.eq(runner_calls, 0)
	harness.eq(launch_calls, 0)
	harness.eq(poison_counter.reads, 0)
end)

test("profile resolver snapshots command inputs and profile-off restores legacy options", function()
	local root = tmpdir("run-profile-off")
	local source = open_source(root .. "/profile.cpp")
	local result_dir = root .. "/resolved-result"
	local project = {
		kind = "cmake",
		root = root,
		source = source,
		build_dir = root .. "/build",
	}
	local result = make_result(root, result_dir, "cmake")
	local app = candidate(result_dir .. "/app", "app", false)
	local function validator()
		return true
	end
	local build_calls = {}
	local discovery_call, run_call
	local poison_counter = { reads = 0 }
	local poison = poison_last(poison_counter)

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "last", poison },
		{ build, "cmake_build", function(build_root, callback, opts)
			build_calls[#build_calls + 1] = { root = build_root, opts = opts }
			if callback then
				callback(true, result)
			end
		end },
		{ build, "discover_candidates", function(build_dir, state)
			discovery_call = { dir = build_dir, state = vim.deepcopy(state) }
			return selection({ app })
		end },
		{ runner, "exec_cmd", function(cmd, cwd)
			run_call = { cmd = cmd, cwd = cwd }
		end },
	}, function()
		cpp.set_context_resolver(function()
			return {
				build_dir = root .. "/resolved-build",
				configure_preset = "resolved-config",
				build_preset = "resolved-build-preset",
				cache_variables = { MODE = "resolved" },
				preset_dir = true,
				target = "app",
				validate_build_dir = validator,
			}
		end)
		cpp.build()
		cpp.set_context_resolver(nil)
		cpp.build()
		cpp.run()
	end)

	harness.eq(#build_calls, 3)
	local resolved_opts = build_calls[1].opts
	harness.eq(resolved_opts.build_dir, root .. "/resolved-build")
	harness.eq(resolved_opts.configure_preset, "resolved-config")
	harness.eq(resolved_opts.build_preset, "resolved-build-preset")
	harness.eq(resolved_opts.cache_variables.MODE, "resolved")
	harness.eq(resolved_opts.preset_dir, true)
	harness.eq(resolved_opts.validate_build_dir, validator)

	for _, index in ipairs({ 2, 3 }) do
		local legacy_opts = build_calls[index].opts
		harness.eq(legacy_opts.build_dir, root .. "/build", "profile-off restores legacy build dir")
		harness.eq(legacy_opts.configure_preset, nil)
		harness.eq(legacy_opts.build_preset, nil)
		harness.eq(legacy_opts.cache_variables, nil)
		harness.eq(legacy_opts.preset_dir, nil)
		harness.eq(legacy_opts.validate_build_dir, nil)
	end

	harness.truthy(discovery_call ~= nil, "profile-off run still discovers explicit result")
	harness.eq(discovery_call.dir, result_dir)
	harness.eq(discovery_call.state.ok, true)
	harness.truthy(run_call ~= nil)
	harness.eq(run_call.cmd, vim.fn.shellescape(app.path))
	harness.eq(run_call.cwd, root)
	harness.eq(poison_counter.reads, 0)
end)

test("configure/build/clean commands forward private flow snapshots", function()
	local root = tmpdir("flow-commands")
	local source = open_source(root .. "/commands.cpp")
	local flow_dir = root .. "/flow-build"
	local nested = { label = "old" }
	local project = {
		kind = "cmake",
		root = root,
		source = source,
		build_dir = flow_dir,
		configure_preset = "flow-configure",
		build_preset = "flow-build",
		cache_variables = { NESTED = nested },
		preset_dir = true,
		target = "flow-target",
	}
	local function validator1()
		return true
	end
	local function validator2()
		return true
	end
	project.validate_build_dir = validator1

	local calls = {}
	local function mutate_project()
		project.root = root .. "/mutated-root"
		project.source = root .. "/mutated.cpp"
		project.build_dir = root .. "/mutated-build"
		project.configure_preset = "mutated-configure"
		project.build_preset = "mutated-build-preset"
		project.preset_dir = false
		project.target = "mutated-target"
		project.validate_build_dir = validator2
		nested.label = "new"
	end
	local function restore_project()
		project.root = root
		project.source = source
		project.build_dir = flow_dir
		project.configure_preset = "flow-configure"
		project.build_preset = "flow-build"
		project.preset_dir = true
		project.target = "flow-target"
		project.validate_build_dir = validator1
		nested.label = "old"
	end
	local result = make_result(root, flow_dir, "cmake")

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "cmake_configure", function(build_root, _, opts)
			calls.configure = { root = build_root, opts = opts }
			mutate_project()
		end },
		{ build, "cmake_build", function(build_root, callback, opts)
			calls.build = { root = build_root, opts = opts }
			mutate_project()
			if callback then
				callback(true, result)
			end
		end },
		{ build, "cmake_clean", function(build_root, _, opts)
			calls.clean = { root = build_root, opts = opts }
			mutate_project()
		end },
	}, function()
		cpp.configure()
		restore_project()
		cpp.build()
		restore_project()
		cpp.clean()
	end)

	harness.truthy(calls.configure ~= nil)
	harness.eq(calls.configure.root, root)
	harness.eq(calls.configure.opts.build_dir, flow_dir)
	harness.eq(calls.configure.opts.configure_preset, "flow-configure")
	harness.eq(calls.configure.opts.build_preset, "flow-build")
	harness.eq(calls.configure.opts.cache_variables.NESTED.label, "old")
	harness.truthy(calls.configure.opts.cache_variables.NESTED ~= nested)
	harness.eq(calls.configure.opts.preset_dir, true)
	harness.eq(calls.configure.opts.validate_build_dir, validator1)

	harness.truthy(calls.build ~= nil)
	harness.eq(calls.build.root, root)
	harness.eq(calls.build.opts.build_dir, flow_dir)
	harness.eq(calls.build.opts.configure_preset, "flow-configure")
	harness.eq(calls.build.opts.build_preset, "flow-build")
	harness.eq(calls.build.opts.cache_variables.NESTED.label, "old")
	harness.truthy(calls.build.opts.cache_variables.NESTED ~= nested)
	harness.eq(calls.build.opts.preset_dir, true)
	harness.eq(calls.build.opts.validate_build_dir, validator1)

	harness.truthy(calls.clean ~= nil)
	harness.eq(calls.clean.root, root)
	harness.eq(calls.clean.opts.build_dir, flow_dir)
	harness.eq(calls.clean.opts.preset_dir, true)
	harness.eq(calls.clean.opts.validate_build_dir, validator1)
	harness.eq(calls.clean.opts.configure_preset, nil)
	harness.eq(calls.clean.opts.cache_variables, nil)
end)

test("real build event order and explicit result drive cmake run", function()
	local root = tmpdir("run-real-build")
	local source = open_source(root .. "/main.cpp")
	local build_dir = root .. "/build"
	local exe_path = build_dir .. "/app"
	make_executable(exe_path)
	vim.uv.fs_utime(exe_path, 1000, 1000)
	write_file(build_dir .. "/CMakeCache.txt", { "# cache" })
	write_file(build_dir .. "/compile_commands.json", { "[]" })
	write_file(build_dir .. "/build.ninja", {
		"build app: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
	})
	local project = {
		kind = "cmake",
		root = root,
		source = source,
		build_dir = build_dir,
	}
	local poison_counter = { reads = 0 }
	local poison = poison_last(poison_counter)
	local spawned = {}
	local run_call

	with_patches({
		{ project_mod, "detect", function()
			return project
		end },
		{ build, "last", poison },
		{ build, "resolve_executables", function()
			error("legacy resolve_executables must not be called")
		end },
		{ build, "run_cmd", function(cmd, _, callback)
			spawned[#spawned + 1] = cmd
			callback(0, {}, {})
			return 1
		end },
		{ runner, "exec_cmd", function(cmd, cwd)
			run_call = {
				cmd = cmd,
				cwd = cwd,
				events_at_run = #event_log,
				building_at_run = build.building,
				last_at_run = build.last,
			}
		end },
	}, function()
		cpp.run()
	end)

	harness.eq(#spawned, 1, "existing cache must go straight to build")
	harness.eq(spawned[1][1], "cmake")
	harness.eq(spawned[1][2], "--build")
	harness.eq(#event_log, 1)
	harness.eq(event_log[1].event, "LeVIXCppBuilt")
	harness.eq(event_log[1].data.root, root)
	harness.eq(event_log[1].data.build_dir, build_dir)
	harness.eq(event_log[1].data.ok, true)
	harness.eq(event_log[1].building, false)

	harness.truthy(run_call ~= nil, "real build result must reach runner")
	harness.eq(run_call.cmd, vim.fn.shellescape(exe_path))
	harness.eq(run_call.cwd, root)
	harness.eq(run_call.events_at_run, 1, "Built event must settle before runner")
	harness.eq(run_call.building_at_run, false, "lock must release before runner")
	harness.eq(run_call.last_at_run.ok, true)
	harness.eq(poison_counter.reads, 0, "run path must not read the poisoned legacy mirror")
end)

vim.api.nvim_del_augroup_by_id(watch_group)
vim.notify = real_notify
cpp.set_context_resolver(nil)
cleanup_windows()
for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("Phase 3 operation run/debug tests")
os.exit(ok and 0 or 1)
