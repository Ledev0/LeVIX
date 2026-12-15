-- P0 test: tests/helpers/syntax_check.lua must detect a broken Lua file and
-- pass on a clean tree. It is the gate that keeps every other test honest.
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp_overkill/test_p0_syntax_check.lua

local test_dir = vim.fs.dirname(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))
local helpers = vim.fs.normalize(test_dir .. "/../helpers")
local harness = dofile(helpers .. "/harness.lua")

local repo_root = vim.fs.normalize(test_dir .. "/../..")
local checker = repo_root .. "/tests/helpers/syntax_check.lua"
local temp_dirs = {}

local function tmpdir(name)
	local dir = vim.fn.tempname() .. "-" .. name
	vim.fn.mkdir(dir, "p")
	dir = vim.fs.normalize(dir)
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

local function writefile(path, lines)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
end

-- Runs the checker through a real child nvim, argv only (R3), and returns
-- exit code plus combined output.
local function run_checker(paths)
	local argv = { vim.v.progpath, "--headless", "-u", "NONE", "-l", checker }
	vim.list_extend(argv, paths)
	local result = vim.system(argv, { text = true }):wait(60000)
	return result.code, (result.stdout or "") .. (result.stderr or "")
end

harness.test("syntax check passes on files that compile", function()
	harness.eq(vim.fn.filereadable(checker), 1, "checker must exist")

	local dir = tmpdir("syntax-ok")
	writefile(dir .. "/good.lua", { "local value = 1", "return value" })

	local code, output = run_checker({ dir })
	harness.eq(code, 0, "clean file must pass: " .. output)
	harness.truthy(output:match("1 file") or output:match("ok"), "checker must report what it checked: " .. output)
end)

harness.test("syntax check fails on a broken file and names it", function()
	local dir = tmpdir("syntax-bad")
	writefile(dir .. "/broken.lua", { "local value = = 1" })

	local code, output = run_checker({ dir })
	harness.truthy(code ~= 0, "broken file must fail the check")
	harness.truthy(output:match("broken%.lua") ~= nil, "failure must name the file: " .. output)
end)

harness.test("syntax check passes on the whole repository", function()
	local code, output = run_checker({ repo_root })
	harness.eq(code, 0, "repository must be syntactically clean: " .. output)
	local checked = tonumber(output:match("(%d+) files,"))
	harness.truthy(checked and checked >= 40, "must recurse past tests/: " .. output)
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

local ok = harness.summary("P0 syntax check tests")
os.exit(ok and 0 or 1)
