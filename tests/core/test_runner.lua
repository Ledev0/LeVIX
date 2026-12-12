-- LeVIX F5 runner tests (headless, stubbed toggleterm)
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/core/test_runner.lua

local runner = require("core.levix.runner")
local cpp = require("core.levix.cpp")
local build = require("core.levix.cpp.build")

local real_notify = vim.notify
vim.notify = function() end

local T = { passed = 0, failed = 0, skipped = 0, failures = {} }
local temp_dirs = {}
local SKIP = {}

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		T.passed = T.passed + 1
		print("ok   " .. name)
	elseif err == SKIP then
		T.skipped = T.skipped + 1
	else
		T.failed = T.failed + 1
		T.failures[#T.failures + 1] = name .. ": " .. tostring(err)
		print("FAIL " .. name .. "\n     " .. tostring(err))
	end
end

local function skip(reason)
	print("skip (" .. reason .. ")")
	error(SKIP, 0)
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

local function wait_for(predicate, timeout, label)
	truthy(vim.wait(timeout, predicate, 50), (label or "async operation") .. " timed out")
end

local function cleanup_windows()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
		if ok and cfg.relative ~= "" then
			pcall(vim.api.nvim_win_close, win, true)
		end
	end
end

test("F5 saves a modified C++ buffer and uses the C++ build path", function()
	if not build.find_compiler() then
		skip("no C++ compiler installed")
	end

	local dir = tmpdir("runner-cpp")
	local src = dir .. "/main.cpp"
	writefile(src, { "int main() { return 0; }" })

	vim.cmd("edit " .. vim.fn.fnameescape(src))
	vim.bo.filetype = "cpp"
	vim.api.nvim_buf_set_lines(0, 0, -1, false, { "int main() { return 42; }" })
	eq(vim.bo.modified, true, "buffer must start modified")

	local real_toggleterm = package.loaded["toggleterm.terminal"]
	local term_opts
	package.loaded["toggleterm.terminal"] = {
		Terminal = {
			new = function(_, opts)
				return {
					toggle = function()
						term_opts = opts
					end,
					shutdown = function() end,
				}
			end,
		},
	}

	local real_cpp_run = cpp.run
	local cpp_calls = 0
	cpp.run = function()
		cpp_calls = cpp_calls + 1
		return real_cpp_run()
	end

	runner.run()
	cpp.run = real_cpp_run

	eq(cpp_calls, 1, "F5 for C++ must delegate to core.levix.cpp.run")
	eq(vim.bo.modified, false, "modified buffer must be written before running")
	eq(
		table.concat(vim.fn.readfile(src), "\n"),
		"int main() { return 42; }",
		"disk must contain the saved buffer"
	)

	wait_for(function()
		return term_opts ~= nil or (not build.building and build.last and not build.last.ok)
	end, 60000, "C++ F5 build")

	package.loaded["toggleterm.terminal"] = real_toggleterm
	cleanup_windows()

	truthy(term_opts, "runner did not reach the toggleterm command")
	eq(build.last.ok, true, "C++ build must succeed")
	eq(build.last.project.kind, "single")
	eq(build.last.project.source, src, "build must use the saved source path")
	eq(term_opts.dir, dir)

	local binary = build.last.binary
	truthy(binary, "build must produce a binary")
	vim.fn.system({ binary })
	eq(vim.v.shell_error, 42, "built binary must reflect the saved source")
end)

test("F5 keeps interpreter commands unchanged for other filetypes", function()
	local dir = tmpdir("runner-python")
	local src = dir .. "/script.py"
	writefile(src, { "print('hello')" })

	vim.cmd("edit " .. vim.fn.fnameescape(src))
	vim.bo.filetype = "python"

	local real_exec = runner.exec_cmd
	local got_cmd
	runner.exec_cmd = function(cmd)
		got_cmd = cmd
	end
	runner.run()
	runner.exec_cmd = real_exec

	eq(got_cmd, "python3 " .. vim.fn.shellescape(src))
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end
vim.notify = real_notify
print("")
print(string.format("LeVIX runner tests: %d passed, %d failed, %d skipped", T.passed, T.failed, T.skipped))
for _, failure in ipairs(T.failures) do
	print("  - " .. failure)
end
