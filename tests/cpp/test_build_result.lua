-- P1 test: C++ Build Result contract (pure validation and finalization).
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_build_result.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local result_contract = require("core.levix.cpp.build_result")

local function spec(overrides)
	local value = {
		ok = true,
		project_kind = "cmake",
		root = "/tmp/levix project",
		build_dir = "/tmp/levix project/build:debug",
		resolution = "not_requested",
	}
	for key, item in pairs(overrides or {}) do
		value[key] = item
	end
	return value
end

local function expect_valid(value, opts)
	local result, err = result_contract.finalize(value, opts)
	harness.eq(err, nil, "finalize unexpectedly failed")
	harness.truthy(result ~= nil, "finalize returned no result")
	return result
end

local function expect_invalid(value, opts, needle)
	local result, err = result_contract.finalize(value, opts)
	harness.eq(result, nil, "finalize must reject invalid result: " .. vim.inspect(value))
	harness.truthy(type(err) == "string" and err ~= "", "rejection must include an error message")
	if needle then
		harness.truthy(err:find(needle, 1, true), "expected error containing " .. needle .. ", got: " .. err)
	end
	return err
end

harness.test("exposes the contract vocabularies", function()
	harness.eq(table.concat(result_contract.project_kinds, ","), "single,cmake")
	harness.eq(
		table.concat(result_contract.resolutions, ","),
		"not_requested,resolved,ambiguous,unresolved,cancelled"
	)
end)

harness.test("finalizes a single-file build-only result without inventing optional fields", function()
	local draft = spec({
		project_kind = "single",
		root = "/tmp/levix project",
		build_dir = "/tmp/cache:dir",
		source = "/tmp/levix project/a:b.cpp",
		started = 123.5,
		exit_code = 0,
		artifact = "/tmp/cache:dir/a:b",
		metadata = { nested = { value = 1 }, stages = { "compile" } },
	})
	local result = expect_valid(draft)

	harness.eq(result.ok, true)
	harness.eq(result.project_kind, "single")
	harness.eq(result.root, "/tmp/levix project")
	harness.eq(result.build_dir, "/tmp/cache:dir")
	harness.eq(result.source, "/tmp/levix project/a:b.cpp")
	harness.eq(result.started, 123.5)
	harness.eq(result.exit_code, 0)
	harness.eq(result.artifact, "/tmp/cache:dir/a:b")
	harness.eq(result.resolution, "not_requested")
	harness.eq(result.executable, nil)
	harness.eq(result.target, nil)
	harness.eq(result.candidates, nil)
	harness.eq(result.reason, nil)
	harness.eq(result.metadata.nested.value, 1)
	harness.eq(result.metadata.stages[1], "compile")
	harness.truthy(result ~= draft, "finalize must return a fresh table")
end)

harness.test("failed builds are successful contract values only as not_requested", function()
	local result = expect_valid(spec({
		ok = false,
		resolution = "not_requested",
		exit_code = -1,
		reason = "compiler spawn failed",
	}))
	harness.eq(result.ok, false)
	harness.eq(result.exit_code, -1)
	harness.eq(result.reason, "compiler spawn failed")

	expect_valid(spec({ ok = false, resolution = "not_requested", exit_code = 7 }))

	for _, resolution in ipairs({ "resolved", "ambiguous", "unresolved", "cancelled" }) do
		local draft = spec({ ok = false, resolution = resolution })
		if resolution == "resolved" then
			draft.executable = "/tmp/levix project/build:debug/app"
		elseif resolution == "ambiguous" then
			draft.candidates = {
				{ path = "/tmp/levix project/build:debug/a" },
				{ path = "/tmp/levix project/build:debug/b" },
			}
		end
		expect_invalid(
			draft,
			{ is_executable = function() return true end },
			'failed builds must use resolution "not_requested"'
		)
	end
end)

harness.test("validates required fields, enums, scalar types and unknown fields", function()
	local invalid = {
		{ "non-table", "build result must be a table" },
		{ spec({ ok = "yes" }), "ok must be a boolean" },
		{ spec({ project_kind = "nested" }), "project_kind" },
		{ spec({ root = "" }), "root must be a non-empty string" },
		{ spec({ root = 42 }), "root must be a non-empty string" },
		{ spec({ build_dir = "" }), "build_dir must be a non-empty string" },
		{ spec({ resolution = "picked" }), "invalid resolution" },
		{ spec({ source = "" }), "source must be a non-empty string" },
		{ spec({ started = math.huge }), "started must be a finite number" },
		{ spec({ started = "soon" }), "started must be a finite number" },
		{ spec({ exit_code = 1.5 }), "exit_code must be an integer" },
		{ spec({ exit_code = "0" }), "exit_code must be an integer" },
		{ spec({ artifact = "" }), "artifact must be a non-empty string" },
		{ spec({ reason = "" }), "reason must be a non-empty string" },
		{ spec({ metadata = "not a table" }), "metadata must be a table" },
		{ spec({ extra = true }), "unknown build result field" },
	}
	for _, case in ipairs(invalid) do
		if type(case[1]) == "table" then
			expect_invalid(case[1], nil, case[2])
		else
			local result, err = result_contract.finalize(case[1])
			harness.eq(result, nil)
			harness.truthy(err:find(case[2], 1, true), err)
		end
	end

	local no_ok = spec()
	no_ok.ok = nil
	expect_invalid(no_ok, nil, "ok must be a boolean")
end)

harness.test("not_requested rejects executable, target and candidate payloads", function()
	local exe = "/tmp/levix project/build:debug/app"
	local target = { name = "app", path = exe }
	local candidates = { { name = "app", path = exe } }
	expect_invalid(spec({ executable = exe }), nil, '"not_requested"')
	expect_invalid(spec({ target = target }), nil, '"not_requested"')
	expect_invalid(spec({ candidates = candidates }), nil, '"not_requested"')

	local ok_false = spec({ ok = false, executable = exe })
	expect_invalid(ok_false, nil, '"not_requested"')
end)

harness.test("readable non-executable single-file artifacts are never resolved executables", function()
	local artifact = "/tmp/levix project/cache:dir/program"
	local unresolved = expect_valid(spec({
		project_kind = "single",
		build_dir = "/tmp/levix project/cache:dir",
		artifact = artifact,
		resolution = "unresolved",
		reason = "artifact is readable but not executable",
	}))
	harness.eq(unresolved.ok, true, "build itself succeeded")
	harness.eq(unresolved.artifact, artifact)
	harness.eq(unresolved.resolution, "unresolved")
	harness.eq(unresolved.executable, nil)
	harness.eq(unresolved.target, nil)

	local resolved_draft = spec({
		project_kind = "single",
		build_dir = "/tmp/levix project/cache:dir",
		artifact = artifact,
		resolution = "resolved",
		executable = artifact,
	})
	expect_invalid(resolved_draft, nil, "requires opts.is_executable")
	expect_invalid(resolved_draft, { is_executable = function() return false end }, "not validated")
	expect_invalid(resolved_draft, { is_executable = function() return "yes" end }, "not validated")
	expect_invalid(resolved_draft, {
		is_executable = function()
			error("probe exploded")
		end,
	}, "executable validation failed")
end)

harness.test("resolved requires a validated executable and consistent optional target/candidates", function()
	local exe = "/tmp/levix project/build:debug/app"
	local other = "/tmp/levix project/build:debug/other"
	local opts = {
		is_executable = function(path)
			return path == exe
		end,
	}
	local target = { name = "app", path = exe, declared = true, unchanged = false, verified = true, mtime = 10 }
	local candidates = {
		{ name = "app", path = exe, declared = true, unchanged = false, verified = true, mtime = 10 },
		{ name = "other", path = other, declared = true, unchanged = true, verified = true, mtime = 5, extra = "kept" },
	}
	local result = expect_valid(spec({
		resolution = "resolved",
		executable = exe,
		target = target,
		candidates = candidates,
		reason = "auto-selected single target",
	}), opts)
	harness.eq(result.ok, true)
	harness.eq(result.resolution, "resolved")
	harness.eq(result.executable, exe)
	harness.eq(result.target.path, exe)
	harness.eq(result.candidates[1].path, exe)
	harness.eq(result.candidates[2].extra, "kept")

	expect_valid(spec({ resolution = "resolved", executable = exe }), opts)
	expect_valid(spec({ resolution = "resolved", executable = exe, target = target }), opts)
	expect_valid(spec({ resolution = "resolved", executable = exe, candidates = candidates }), opts)
	expect_invalid(spec({ resolution = "resolved" }), opts, "requires an executable")
	expect_invalid(spec({ resolution = "resolved", executable = "" }), opts, "executable must be a non-empty string")
	expect_invalid(
		spec({ resolution = "resolved", executable = exe, target = { name = "wrong", path = other } }),
		opts,
		"target.path must equal executable"
	)
	expect_invalid(
		spec({ resolution = "resolved", executable = exe, candidates = { candidates[2] } }),
		opts,
		"executable must be one of the candidates"
	)
	expect_invalid(
		spec({ resolution = "resolved", executable = other }),
		opts,
		"executable path is not validated"
	)
end)

harness.test("ambiguous requires at least two unique candidates and never carries a selection", function()
	local a = { name = "a", path = "/tmp/build/a" }
	local b = { name = "b", path = "/tmp/build/b" }
	local result = expect_valid(spec({
		resolution = "ambiguous",
		candidates = { a, b },
		reason = "multiple declared targets",
	}))
	harness.eq(result.ok, true)
	harness.eq(result.resolution, "ambiguous")
	harness.eq(result.executable, nil)
	harness.eq(result.target, nil)
	harness.eq(#result.candidates, 2)
	harness.eq(result.candidates[1].path, a.path)
	harness.eq(result.candidates[2].path, b.path)

	expect_invalid(spec({ resolution = "ambiguous" }), nil, "requires candidates")
	expect_invalid(spec({ resolution = "ambiguous", candidates = {} }), nil, "must not be empty")
	expect_invalid(spec({ resolution = "ambiguous", candidates = { a } }), nil, "at least two candidates")
	expect_invalid(spec({ resolution = "ambiguous", candidates = { a, { path = a.path } } }), nil, "duplicate candidate")
	expect_invalid(
		spec({ resolution = "ambiguous", candidates = { a, b }, executable = a.path }),
		nil,
		'executable is only allowed when resolution is "resolved"'
	)
	expect_invalid(
		spec({ resolution = "ambiguous", candidates = { a, b }, target = a }),
		nil,
		'target is only allowed when resolution is "resolved"'
	)
end)

harness.test("unresolved and cancelled have distinct payload rules", function()
	local unresolved = expect_valid(spec({ resolution = "unresolved" }))
	harness.eq(unresolved.ok, true)
	harness.eq(unresolved.executable, nil)
	expect_valid(spec({ resolution = "unresolved", reason = "no verified executable" }))
	expect_invalid(spec({ resolution = "unresolved", executable = "/tmp/app" }), nil, "only allowed")
	expect_invalid(spec({ resolution = "unresolved", target = { path = "/tmp/app" } }), nil, "only allowed")
	expect_invalid(
		spec({ resolution = "unresolved", candidates = { { path = "/tmp/app" } } }),
		nil,
		"not allowed"
	)

	local cancelled = expect_valid(spec({
		resolution = "cancelled",
		candidates = { { name = "app", path = "/tmp/build/app" }, { name = "tool", path = "/tmp/build/tool" } },
		reason = "selection cancelled",
	}))
	harness.eq(cancelled.ok, true)
	harness.eq(cancelled.executable, nil)
	harness.eq(cancelled.target, nil)
	harness.eq(#cancelled.candidates, 2)
	expect_valid(spec({ resolution = "cancelled" }))
	expect_invalid(spec({ resolution = "cancelled", executable = "/tmp/app" }), nil, "only allowed")
	expect_invalid(spec({ resolution = "cancelled", target = { path = "/tmp/app" } }), nil, "only allowed")
end)

harness.test("target and candidate metadata are validated without discarding extra fields", function()
	local path = "/tmp/build/app"
	local candidate = { path = path, name = "app", declared = true, unchanged = false, verified = true, custom = 7 }
	local result = expect_valid(spec({ resolution = "ambiguous", candidates = { candidate, { path = "/tmp/build/other" } } }))
	harness.eq(result.candidates[1].custom, 7)
	harness.eq(result.candidates[1].declared, true)
	harness.eq(result.candidates[1].unchanged, false)
	harness.eq(result.candidates[1].verified, true)

	local bad_metadata = {
		{ { path = "" }, "path must be a non-empty string" },
		{ { path = path, name = "" }, "name must be a non-empty string" },
		{ { path = path, declared = "yes" }, "declared must be a boolean" },
		{ { path = path, unchanged = 1 }, "unchanged must be a boolean" },
		{ { path = path, verified = "true" }, "verified must be a boolean" },
		{ { path = path, mtime = math.huge }, "mtime must be a finite number" },
	}
	for _, case in ipairs(bad_metadata) do
		expect_invalid(
			spec({ resolution = "ambiguous", candidates = { case[1], { path = "/tmp/build/other" } } }),
			nil,
			case[2]
		)
	end

	expect_invalid(
		spec({ resolution = "ambiguous", candidates = { [1] = { path = path }, [3] = { path = "/tmp/build/other" } } }),
		nil,
		"contiguous array"
	)
	expect_invalid(
		spec({ resolution = "ambiguous", candidates = { [path] = { path = path } } }),
		nil,
		"must be an array"
	)
	local target_only = expect_valid(spec({
		resolution = "resolved",
		executable = path,
		target = { path = path, custom = "ok" },
	}), { is_executable = function(value) return value == path end })
	harness.eq(target_only.target.custom, "ok")
end)

harness.test("finalization deep-copies input and leaves it untouched", function()
	local exe = "/tmp/levix project/build:debug/app"
	local target = { name = "app", path = exe, verified = true, detail = { label = "app" } }
	local candidates = {
		{ name = "app", path = exe, verified = true },
		{ name = "other", path = "/tmp/levix project/build:debug/other", verified = true },
	}
	local draft = spec({
		resolution = "resolved",
		executable = exe,
		target = target,
		candidates = candidates,
		metadata = { nested = { flag = true } },
	})
	local opts = { is_executable = function(path) return path == exe end }
	local before = vim.deepcopy(draft)

	local validated = result_contract.validate(draft, opts)
	harness.eq(validated, true)
	harness.eq(vim.deep_equal(draft, before), true, "validate must not mutate input")

	local result = expect_valid(draft, opts)
	harness.eq(vim.deep_equal(draft, before), true, "finalize must not mutate input")
	harness.truthy(result ~= draft)
	harness.truthy(result.target ~= draft.target)
	harness.truthy(result.target.detail ~= draft.target.detail)
	harness.truthy(result.candidates ~= draft.candidates)
	harness.truthy(result.candidates[1] ~= draft.candidates[1])
	harness.truthy(result.metadata ~= draft.metadata)
	harness.truthy(result.metadata.nested ~= draft.metadata.nested)

	draft.root = "/tmp/changed"
	draft.executable = "/tmp/changed/app"
	draft.target.path = "/tmp/changed/app"
	draft.target.detail.label = "changed"
	draft.candidates[1].path = "/tmp/changed/app"
	draft.metadata.nested.flag = false

	harness.eq(result.root, "/tmp/levix project")
	harness.eq(result.executable, exe)
	harness.eq(result.target.path, exe)
	harness.eq(result.target.detail.label, "app")
	harness.eq(result.candidates[1].path, exe)
	harness.eq(result.metadata.nested.flag, true)
end)

local ok = harness.summary("C++ Build Result contract tests")
os.exit(ok and 0 or 1)
