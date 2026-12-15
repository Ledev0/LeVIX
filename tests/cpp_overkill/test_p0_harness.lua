-- P0 self-test for tests/helpers/harness.lua: the only thing that makes the
-- suite trustworthy is that skip() is never counted as a pass.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p0_harness.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local real_print = print
-- child harnesses are exercised silently: their output is asserted, not shown.
local function quiet(fn)
	print = function() end
	local ok, err = pcall(fn)
	print = real_print
	if not ok then
		error(err, 0)
	end
end

harness.test("child harness counts pass, fail and skip separately", function()
	quiet(function()
		local h = harness.new()
		h.test("passes", function() end)
		h.test("fails", function()
			error("boom", 0)
		end)
		h.test("skips", function()
			h.skip("no tool")
		end)
		h.test("skips again", function()
			h.skip("no tool")
		end)

		local t = h.totals()
		harness.eq(t.passed, 1, "passed")
		harness.eq(t.failed, 1, "failed")
		harness.eq(t.skipped, 2, "skipped")
		harness.eq(t.total, 4, "total")
		harness.eq(t.passed + t.failed + t.skipped, t.total, "accounting")
		harness.eq(t.failures[1], "fails: boom", "failure text")
		harness.eq(t.skips[1].reason, "no tool", "skip reason")
	end)
end)

harness.test("skip() is not reported as passed or failed", function()
	quiet(function()
		local h = harness.new()
		h.test("skips", function()
			h.skip("missing dependency")
		end)
		local t = h.totals()
		harness.eq(t.passed, 0, "a skip must never count as passed")
		harness.eq(t.failed, 0, "a skip must never count as failed")
		harness.eq(t.skipped, 1, "skip count")
	end)
end)

harness.test("summary() fails on any failure and on bad accounting", function()
	quiet(function()
		local clean = harness.new()
		clean.test("ok", function() end)
		harness.eq(clean.summary("clean"), true, "clean summary")

		local dirty = harness.new()
		dirty.test("bad", function()
			error("boom", 0)
		end)
		harness.eq(dirty.summary("dirty"), false, "failed summary")

		-- a test that raises the skip sentinel with a different payload must not
		-- be misfiled as a skip.
		local shape = harness.new()
		shape.test("plain table error", function()
			error({ skip = true, reason = "fake" }, 0)
		end)
		local t = shape.totals()
		harness.eq(t.failed, 1, "only the real skip sentinel counts as skipped")
		harness.eq(t.skipped, 0, "fake skip must not count")
	end)
end)

harness.test("duplicate test names are reported, not silently merged", function()
	quiet(function()
		local h = harness.new()
		h.test("same", function() end)
		h.test("same", function() end)
		local t = h.totals()
		harness.eq(t.total, 2, "both registrations counted")
		harness.eq(t.failed, 1, "duplicate name is a failure")
		harness.eq(t.passed, 1, "first test still passes")
		harness.eq(t.passed + t.failed + t.skipped, t.total, "accounting")
	end)
end)

harness.test("eq and truthy report the expected values", function()
	quiet(function()
		local h = harness.new()
		h.test("eq mismatch", function()
			h.eq(1, 2, "numbers")
		end)
		h.test("truthy nil", function()
			h.truthy(nil, "must be set")
		end)
		local t = h.totals()
		harness.eq(t.failed, 2, "both assertions must fail")
		harness.eq(t.failures[1]:match("numbers: expected 2, got 1") ~= nil, true, "eq message")
		harness.eq(t.failures[2]:match("must be set") ~= nil, true, "truthy message")
	end)
end)

local ok = harness.summary("P0 harness self-test")
os.exit(ok and 0 or 1)
