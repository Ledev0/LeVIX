-- P1 test: profile framework, the inactive-profile gate, and the cpp-overkill
-- skeleton lifecycle.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p1_profile.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local repo_root = vim.fs.normalize(test_dir .. "/../..")
local profiles = require("core.levix.profiles")

local function snapshot()
	return {
		commands = vim.api.nvim_get_commands({}),
		autocmds = vim.api.nvim_get_autocmds({}),
		keymaps = vim.api.nvim_buf_get_keymap(0, "n"),
	}
end

local function capture_notifications(fn)
	local real_notify = vim.notify
	local captured = {}
	vim.notify = function(msg, level, opts)
		captured[#captured + 1] = { msg = msg, level = level, opts = opts }
	end
	local ok, err = pcall(fn)
	vim.notify = real_notify
	if not ok then
		error(err, 0)
	end
	return captured
end

local function hook_count()
	local ok, autocmds = pcall(vim.api.nvim_get_autocmds, { group = "LeVIXCppOverkill" })
	return ok and #autocmds or 0
end

-- Child startup probe: runs the real init.lua and reports what the profile
-- framework did. argv only, explicit environment (R3, R4-safe).
local function run_child(profile_env, pre_cmd)
	local env = vim.fn.environ()
	env.LEVIX_PROFILE = profile_env
	local probe = table.concat({
		'local ok, p = pcall(require, "core.levix.profiles")',
		'local active = "framework-error"',
		"if ok then active = tostring(p.active()) end",
		'local prefix = "core.levix.profiles.cpp_overkill"',
		"local modules = 0",
		"for name in pairs(package.loaded) do",
		'  if name == prefix or name:sub(1, #prefix + 1) == prefix .. "." then modules = modules + 1 end',
		"end",
		'local hooks = 0',
		'local hok, list = pcall(vim.api.nvim_get_autocmds, { group = "LeVIXCppOverkill" })',
		"if hok then hooks = #list end",
		'print("PROBE active=" .. active',
		'  .. " loaded=" .. tostring(package.loaded["core.levix.profiles.cpp_overkill"] ~= nil)',
		'  .. " tools=" .. tostring(package.loaded["core.levix.profiles.cpp_overkill.tools"] ~= nil)',
		'  .. " modules=" .. modules',
		'  .. " cmd=" .. vim.fn.exists(":LeVIXProfile")',
		'  .. " doctor=" .. vim.fn.exists(":LeVIXCppDoctor")',
		'  .. " hooks=" .. hooks',
		'  .. " gvar=" .. tostring(vim.g.levix_active_profile))',
	}, "\n")
	local argv = { vim.v.progpath, "--headless" }
	if pre_cmd then
		vim.list_extend(argv, { "--cmd", "lua " .. pre_cmd })
	end
	vim.list_extend(argv, { "-u", "init.lua", "-c", "lua " .. probe, "-c", "qa!" })
	local result = vim.system(argv, { cwd = repo_root, env = env, text = true, timeout = 120000 }):wait(120000)
	local output = (result.stdout or "") .. (result.stderr or "")
	return result.code, output:match("PROBE[^\n]*") or "", output
end

-- ── framework registration ────────────────────────────────────────────────

harness.test("setup registers cpp-overkill lazily and the profile stays unloaded", function()
	vim.env.LEVIX_PROFILE = nil
	vim.g.levix_profile = nil
	profiles.setup()

	harness.eq(vim.fn.exists(":LeVIXProfile"), 2, ":LeVIXProfile must exist after setup")
	harness.eq(profiles.active(), nil, "no profile may be active by default")
	harness.eq(
		package.loaded["core.levix.profiles.cpp_overkill"],
		nil,
		"registration must not load the profile module"
	)
	harness.truthy(vim.tbl_contains(profiles.names(), "cpp-overkill"), "cpp-overkill must be registered")
end)

harness.test("activation source priority is env, then vim.g", function()
	local real_env, real_g = vim.env.LEVIX_PROFILE, vim.g.levix_profile
	vim.env.LEVIX_PROFILE = "from-env"
	vim.g.levix_profile = "from-gvar"
	harness.eq(profiles.resolve(), "from-env", "environment must win")

	vim.env.LEVIX_PROFILE = nil
	harness.eq(profiles.resolve(), "from-gvar", "vim.g is the fallback")

	vim.g.levix_profile = "off"
	harness.eq(profiles.resolve(), nil, "off means no profile")

	vim.g.levix_profile = nil
	harness.eq(profiles.resolve(), nil, "nothing requested")

	vim.env.LEVIX_PROFILE, vim.g.levix_profile = real_env, real_g
end)

harness.test("completion offers the registered profiles plus off", function()
	local completions = vim.fn.getcompletion("LeVIXProfile ", "cmdline")
	harness.truthy(vim.tbl_contains(completions, "cpp-overkill"), "cpp-overkill must complete")
	harness.truthy(vim.tbl_contains(completions, "off"), "off must complete")
end)

harness.test("unknown profile notifies once and returns false", function()
	local notified = capture_notifications(function()
		harness.eq(profiles.activate("does-not-exist"), false, "unknown profile must fail")
		harness.eq(profiles.activate("does-not-exist"), false, "second attempt must fail too")
	end)
	harness.eq(#notified, 1, "unknown profile must notify exactly once")
	harness.truthy(notified[1].msg:match("does%-not%-exist") ~= nil, "notification must name the profile")
	harness.eq(profiles.active(), nil, "a failed activation must not mark anything active")
end)

harness.test("a failing setup is rolled back and reported", function()
	local teardown_called = false
	profiles.register("test-broken", {
		setup = function()
			error("setup exploded", 0)
		end,
		teardown = function()
			teardown_called = true
		end,
	})

	local notified = capture_notifications(function()
		harness.eq(profiles.activate("test-broken"), false, "activation must fail")
	end)
	harness.eq(teardown_called, true, "partial setup must be torn down")
	harness.eq(#notified, 1, "the failure must be reported once")
	harness.truthy(notified[1].msg:match("setup exploded") ~= nil, "notification must carry the cause")
	harness.eq(profiles.active(), nil, "failed activation must leave no active profile")
end)

-- ── lifecycle ─────────────────────────────────────────────────────────────

harness.test("activating cpp-overkill loads the module and installs its hooks", function()
	harness.eq(profiles.activate("cpp-overkill"), true, "activation must succeed")
	harness.eq(profiles.active(), "cpp-overkill", "active profile")
	harness.eq(vim.g.levix_active_profile, "cpp-overkill", "status variable")
	harness.truthy(package.loaded["core.levix.profiles.cpp_overkill"] ~= nil, "module must load on activation")
	harness.truthy(hook_count() >= 1, "FileType hooks must be installed")
	profiles.deactivate()
end)

harness.test("activate/deactivate round-trip restores commands, autocmds and keymaps", function()
	local before = snapshot()
	harness.eq(profiles.activate("cpp-overkill"), true, "activation")
	harness.truthy(hook_count() >= 1, "hooks installed")
	harness.eq(profiles.deactivate(), true, "deactivation")
	local after = snapshot()

	harness.truthy(vim.deep_equal(before.commands, after.commands), "user commands changed")
	harness.truthy(vim.deep_equal(before.autocmds, after.autocmds), "autocmds changed")
	harness.truthy(vim.deep_equal(before.keymaps, after.keymaps), "buffer keymaps changed")
	harness.eq(profiles.active(), nil, "no active profile after teardown")
	harness.eq(vim.g.levix_active_profile, nil, "status variable must be cleared")
end)

harness.test("teardown removes buffer keymaps created by the profile", function()
	harness.eq(profiles.activate("cpp-overkill"), true, "activation")
	local mod = require("core.levix.profiles.cpp_overkill")
	mod.track_buffer_keymap(0, "n", "<leader>zq", function() end, { desc = "test keymap" })
	harness.truthy(vim.fn.maparg("<leader>zq", "n") ~= "", "keymap must exist while active")

	harness.eq(profiles.deactivate(), true, "deactivation")
	harness.eq(vim.fn.maparg("<leader>zq", "n"), "", "profile keymap must be removed on teardown")
end)

harness.test(":LeVIXProfile activates, reports, and deactivates", function()
	vim.cmd("LeVIXProfile cpp-overkill")
	harness.eq(profiles.active(), "cpp-overkill", "command must activate")

	local status = capture_notifications(function()
		vim.cmd("LeVIXProfile")
	end)
	harness.eq(#status, 1, "bare command reports status")
	harness.truthy(status[1].msg:match("cpp%-overkill") ~= nil, "status must name the active profile")

	vim.cmd("LeVIXProfile off")
	harness.eq(profiles.active(), nil, "off must deactivate")
end)

-- ── inactive-profile gate (real startup) ──────────────────────────────────

harness.test("startup with the profile off loads nothing and installs nothing", function()
	local code, probe, output = run_child("")
	harness.eq(code, 0, "child startup failed: " .. output:sub(-400))
	harness.truthy(probe ~= "", "probe did not run: " .. output:sub(-400))
	harness.truthy(probe:match("active=nil") ~= nil, "no profile may be active: " .. probe)
	harness.truthy(probe:match("loaded=false") ~= nil, "profile module must not load: " .. probe)
	harness.truthy(probe:match("tools=false") ~= nil, "tool registry must not load: " .. probe)
	harness.truthy(probe:match("modules=0") ~= nil, "no cpp_overkill module may load: " .. probe)
	harness.truthy(probe:match("doctor=0") ~= nil, "doctor command must not exist: " .. probe)
	harness.truthy(probe:match("hooks=0") ~= nil, "no profile hooks may exist: " .. probe)
	harness.truthy(probe:match("cmd=2") ~= nil, ":LeVIXProfile must still exist: " .. probe)
	harness.truthy(probe:match("gvar=nil") ~= nil, "status variable must stay unset: " .. probe)
end)

harness.test("startup with LEVIX_PROFILE=cpp-overkill activates the profile", function()
	local code, probe, output = run_child("cpp-overkill")
	harness.eq(code, 0, "child startup failed: " .. output:sub(-400))
	harness.truthy(probe:match("active=cpp%-overkill") ~= nil, "env must activate: " .. probe)
	harness.truthy(probe:match("loaded=true") ~= nil, "profile module must load: " .. probe)
	harness.truthy(probe:match("tools=false") ~= nil, "tool registry stays lazy until used: " .. probe)
	harness.truthy(probe:match("doctor=2") ~= nil, "doctor command must exist: " .. probe)
	harness.truthy(probe:match("hooks=1") ~= nil or probe:match("hooks=[2-9]") ~= nil, "hooks must exist: " .. probe)
	harness.truthy(probe:match("gvar=cpp%-overkill") ~= nil, "status variable: " .. probe)
end)

harness.test("startup honors vim.g.levix_profile when the environment is unset", function()
	local code, probe, output = run_child("", "vim.g.levix_profile = 'cpp-overkill'")
	harness.eq(code, 0, "child startup failed: " .. output:sub(-400))
	harness.truthy(probe:match("active=cpp%-overkill") ~= nil, "vim.g must activate: " .. probe)
	harness.truthy(probe:match("loaded=true") ~= nil, "profile module must load: " .. probe)
end)

harness.test("LEVIX_PROFILE=off overrides vim.g.levix_profile at startup", function()
	local code, probe, output = run_child("off", "vim.g.levix_profile = 'cpp-overkill'")
	harness.eq(code, 0, "child startup failed: " .. output:sub(-400))
	harness.truthy(probe:match("active=nil") ~= nil, "env off must win: " .. probe)
	harness.truthy(probe:match("loaded=false") ~= nil, "profile module must stay unloaded: " .. probe)
	harness.truthy(probe:match("modules=0") ~= nil, "no cpp_overkill module may load: " .. probe)
	harness.truthy(probe:match("hooks=0") ~= nil, "no hooks may exist: " .. probe)
end)

local ok = harness.summary("P1 profile tests")
os.exit(ok and 0 or 1)
