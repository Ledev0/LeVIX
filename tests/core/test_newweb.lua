-- LeVIX new-project scaffold tests (headless, dependency-free)
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/core/test_newweb.lua

local newweb = require("core.levix.newweb")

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

local function errors()
	local found = {}
	for _, note in ipairs(notifications) do
		if note.level == vim.log.levels.ERROR then
			found[#found + 1] = note
		end
	end
	return found
end

test("missing template is reported once and leaves no project dir", function()
	notifications = {}
	local cwd = tmpdir("newweb-missing")
	local templates = cwd .. "/templates"
	writefile(templates .. "/index.html", { "<!DOCTYPE html>", "<html></html>" })

	local real_cwd = vim.fn.getcwd()
	vim.fn.chdir(cwd)
	local ok, err = pcall(newweb.new_from_template, templates, "broken-site", "Frontend", {
		"index.html",
		"missing.css",
	})
	vim.fn.chdir(real_cwd)

	eq(ok, true, "missing template must fail cleanly, not raise: " .. tostring(err))
	eq(vim.fn.isdirectory(cwd .. "/broken-site"), 0, "project directory must not be created")

	local found = errors()
	eq(#found, 1, "exactly one error notification expected")
	truthy(found[1].msg:find("missing.css", 1, true), "error must name the missing template")
	for _, note in ipairs(notifications) do
		eq(note.msg:find("E484", 1, true), nil, "missing template must not leak E484: " .. note.msg)
	end
end)

test("control scaffold creates all eight frontend template files", function()
	notifications = {}
	local cwd = tmpdir("newweb-ok")
	local templates = vim.fn.stdpath("config") .. "/templates/frontend"
	local files = {
		"index.html",
		"style.css",
		"script.js",
		"package.json",
		".prettierrc.json",
		".eslintrc.json",
		".stylelintrc.json",
		".gitignore",
	}

	local real_cwd = vim.fn.getcwd()
	local real_oil = package.loaded["core.levix.oil"]
	local opened
	package.loaded["core.levix.oil"] = {
		open = function(dir)
			opened = dir
			return vim.api.nvim_get_current_win()
		end,
	}
	vim.fn.chdir(cwd)
	local ok, result = pcall(newweb.new_web_project, "site")
	package.loaded["core.levix.oil"] = real_oil
	vim.fn.chdir(real_cwd)

	eq(ok, true, "control scaffold raised: " .. tostring(result))
	eq(result, true, "control scaffold did not report success")
	eq(#errors(), 0, "successful scaffold must not emit errors")
	eq(opened, cwd .. "/site", "scaffold must open the Oil sidebar at the project root")
	for _, file in ipairs(files) do
		eq(
			vim.fn.filereadable(cwd .. "/site/" .. file),
			1,
			"expected scaffolded file: " .. file
		)
	end
end)

test("successful scaffold opens index.html in the editor beside Oil", function()
	notifications = {}
	local cwd = tmpdir("newweb-index")
	local templates = vim.fn.stdpath("config") .. "/templates/frontend"
	local files = {
		"index.html",
		"style.css",
		"script.js",
		"package.json",
		".prettierrc.json",
		".eslintrc.json",
		".stylelintrc.json",
		".gitignore",
	}

	local real_cwd = vim.fn.getcwd()
	local real_oil = package.loaded["core.levix.oil"]
	local opened, sidebar
	package.loaded["core.levix.oil"] = {
		open = function(dir)
			opened = dir
			vim.cmd("vsplit")
			sidebar = vim.api.nvim_get_current_win()
			return sidebar
		end,
	}
	vim.fn.chdir(cwd)
	local ok, result = pcall(newweb.new_from_template, templates, "site", "Test", files)
	local current_buf = vim.api.nvim_buf_get_name(0)
	local current_win = vim.api.nvim_get_current_win()
	package.loaded["core.levix.oil"] = real_oil
	vim.fn.chdir(real_cwd)
	vim.cmd("only")

	eq(ok, true, "scaffold raised: " .. tostring(result))
	eq(result, true, "scaffold did not report success")
	eq(opened, cwd .. "/site", "Oil must open at the project root")
	truthy(current_buf:match("site/index%.html$"), "index.html must open in the editor")
	truthy(current_win ~= sidebar, "the editor pane must have focus after scaffolding")
end)

for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end
vim.notify = real_notify
print("")
print(string.format("LeVIX newweb tests: %d passed, %d failed, %d skipped", T.passed, T.failed, T.skipped))
for _, failure in ipairs(T.failures) do
	print("  - " .. failure)
end
