-- Compile-only check: every .lua file must load without a syntax error.
-- Nothing is executed, so this is safe for config files with side effects.
--
-- Run: nvim --headless -u NONE -l tests/helpers/syntax_check.lua [paths...]
-- With no argument it checks the whole repository. Exit code is non-zero when
-- at least one file fails to compile.

-- :p matters: -l may hand us a relative path, which would make the default
-- root "tests/" instead of the repository.
local script = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
local repo_root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(script))))

local paths = (type(arg) == "table" and #arg > 0) and arg or { repo_root }

local files = {}
for _, path in ipairs(paths) do
	if vim.fn.isdirectory(path) == 1 then
		local found = vim.fs.find(function(name)
			return name:match("%.lua$") ~= nil
		end, { path = path, type = "file", limit = 100000 })
		vim.list_extend(files, found)
	else
		files[#files + 1] = path
	end
end
table.sort(files)

if #files == 0 then
	print("syntax check: no Lua files found under " .. table.concat(paths, ", "))
	os.exit(1)
end

local failures = {}
for _, file in ipairs(files) do
	local chunk, err = loadfile(file)
	if not chunk then
		failures[#failures + 1] = file .. ": " .. tostring(err)
	end
end

print(string.format("syntax check: %d files, %d failed", #files, #failures))
for _, failure in ipairs(failures) do
	print("  - " .. failure)
end

os.exit(#failures == 0 and 0 or 1)
