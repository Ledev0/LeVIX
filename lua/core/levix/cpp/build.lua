-- LeVIX C++ — build engine
-- Async job execution (argv tables only, never shell strings), single-file
-- builds via an external cache dir, CMake configure/build/clean, quickfix
-- population, executable discovery and target-aware run selection.
--
-- M.last tracks the most recent build:
--   { ok, binary?, started?, project }
-- Run/debug are gated by the build callback result. CMake artifacts are
-- verified against executable targets declared by the generated build system
-- (Ninja edges / CMake link.txt) before they are offered for execution.

local M = {}

local events = require("core.levix.cpp.events")

M.last = nil
--- Single operation lock: true while a build, configure, or clean owns the slot.
M.building = false

-- Owner token for the lock. It is not a second lock: it only lets the
-- operation that acquired the slot release it, even if a callback fires late.
local operation = nil
local operation_seq = 0

local COMPILER_CANDIDATES = {
	cpp = { "g++", "clang++", "c++" },
	c = { "gcc", "clang", "cc" },
}

local STD_FLAGS = { cpp = "-std=c++20", c = "-std=c17" }

local SKIP_DIRS = {
	CMakeFiles = true,
	_deps = true,
	Testing = true,
	[".git"] = true,
}

-- Directories that may contain throwaway link metadata (try-compile scratch,
-- fetched dependencies, CTest scaffolding) but never user-facing targets.
local TARGET_SCAN_SKIP_DIRS = {
	CMakeScratch = true,
	_deps = true,
	Testing = true,
	[".git"] = true,
}

local function uv()
	return vim.uv or vim.loop
end

--- Filesystem mtime as wall-clock seconds, or nil when the file is missing.
---@param path string
---@return number|nil
local function file_mtime(path)
	local stat = uv().fs_stat(path)
	if not stat or not stat.mtime then
		return nil
	end
	return stat.mtime.sec + (stat.mtime.nsec or 0) / 1e9
end

--- Versioned/shared libraries and object files are not runnable targets.
---@param name string
---@return boolean
local function is_library(name)
	return name:match("%.so[%.%d]*$") ~= nil
		or name:match("%.dylib$") ~= nil
		or name:match("%.dll$") ~= nil
		or name:match("%.a$") ~= nil
		or name:match("%.o$") ~= nil
		or name:match("%.cmake$") ~= nil
end

local function notify(msg, level, title)
	vim.notify("LeVIX: " .. msg, level or vim.log.levels.INFO, { title = title or "LeVIX C++" })
end

--- Optional caller-supplied build-tree preflight (profile hooks attach this).
--- build.lua stays profile-agnostic: without a callback the legacy behavior is
--- unchanged. A callback failure fails closed before spawning or deleting.
---@param opts table
---@param build_dir string
---@param phase string
---@return boolean ok, string|nil err
local function preflight_build_dir(opts, build_dir, phase)
	local validate = opts and opts.validate_build_dir
	if validate == nil then
		return true, nil
	end
	if type(validate) ~= "function" then
		return false, "validate_build_dir must be a function"
	end
	local called, ok, err = pcall(validate, build_dir, phase)
	if not called then
		return false, "build directory validation failed: " .. tostring(ok)
	end
	if ok then
		return true, nil
	end
	return false, err or "build directory validation failed"
end

--- Wall-clock seconds with sub-second precision (build freshness comparisons).
---@return number
local function walltime()
	local u = uv()
	if u.gettimeofday then
		local sec, usec = u.gettimeofday()
		return sec + usec / 1e6
	end
	return os.time()
end

--- Resolve the first available compiler from candidates (PATH lookup).
---@param candidates? string[]
---@return string|nil absolute executable path
function M.find_compiler(candidates)
	for _, exe in ipairs(candidates or COMPILER_CANDIDATES.cpp) do
		local path = vim.fn.exepath(exe)
		if path ~= "" then
			return path
		end
	end
	return nil
end

--- Compiler for a source extension: C sources get a C driver, not g++.
---@param ext string|nil
---@return string|nil
function M.find_compiler_for(ext)
	local lang = (ext or ""):lower() == "c" and "c" or "cpp"
	return M.find_compiler(COMPILER_CANDIDATES[lang])
end

--- Pure single-file cache path (same formula as M.cache_dir, no mkdir).
---@param source string
---@return string
local function cache_dir_path(source)
	local hash = vim.fn.sha256(source):sub(1, 16)
	return vim.fn.stdpath("cache") .. "/levix/cpp/" .. hash
end

--- External cache dir for single-file builds (never next to the source).
---@param source string
---@return string
function M.cache_dir(source)
	local base = cache_dir_path(source)
	vim.fn.mkdir(base, "p")
	return base
end

--- Argv for compiling one source file with debug symbols.
---@param opts table { compiler: string, source: string, output: string, ext?: string }
---@return string[]
function M.single_file_cmd(opts)
	local lang = (opts.ext or "cpp"):lower() == "c" and "c" or "cpp"
	return {
		opts.compiler,
		"-g",
		"-Wall",
		"-Wextra",
		STD_FLAGS[lang],
		opts.source,
		"-o",
		opts.output,
	}
end

--- Severity bucket for a compiler diagnostic label.
---@param sev string
---@return string
local function severity_type(sev)
	if sev:match("^error") or sev == "fatal error" then
		return "E"
	end
	if sev == "note" then
		return "N"
	end
	if sev == "info" then
		return "I"
	end
	return "W"
end

--- Resolve a diagnostic filename. Relative paths are tried against `cwd`
--- (the compiler's working directory) before falling back to the raw value.
---@param file string
---@param cwd? string
---@return string
function M.resolve_filename(file, cwd)
	if vim.fn.filereadable(file) == 1 then
		return vim.fs.normalize(file)
	end
	if cwd and cwd ~= "" and file:sub(1, 1) ~= "/" then
		local candidate = vim.fs.normalize(cwd .. "/" .. file)
		if vim.fn.filereadable(candidate) == 1 then
			return candidate
		end
	end
	return file
end

--- Parse compiler diagnostics into quickfix items.
--- Handles "file:line:col: severity: msg" and "file:line: severity: msg".
---@param lines string[]
---@param cwd? string directory the compiler ran in (relative path resolution)
---@return table[] quickfix items
function M.parse_diagnostics(lines, cwd)
	local items = {}
	local seen = {}
	for _, line in ipairs(lines or {}) do
		local file, lnum, col, sev, msg = line:match("^(.-):(%d+):(%d+): (%a+[%w ]-): (.*)$")
		if not file then
			file, lnum, sev, msg = line:match("^(.-):(%d+): (%a+[%w ]-): (.*)$")
		end
		if not file then
			-- Linker diagnostics often omit a severity: "file:line: message".
			-- ld may also omit the space: "file:line:(.text+0x5): ...".
			file, lnum, msg = line:match("^(.-):(%d+):%s*(.*)$")
			if file and file ~= "" and msg and msg ~= "" then
				sev = "error"
			else
				file, msg = nil, nil
			end
		end
		if file and msg and sev then
			file = M.resolve_filename(file, cwd)
			local key = table.concat({ file, lnum, col or "", sev, msg }, "|")
			if not seen[key] then
				seen[key] = true
				items[#items + 1] = {
					filename = file,
					lnum = tonumber(lnum),
					col = tonumber(col) or 1,
					text = msg,
					type = severity_type(sev),
				}
			end
		end
	end
	return items
end

--- Replace the quickfix list. Always runs, so a fixed build clears old errors.
---@param items table[]|nil
---@return integer count
function M.set_quickfix(items)
	vim.fn.setqflist({}, " ", { title = "LeVIX C++ Build", items = items or {} })
	return #(items or {})
end

--- Run a command asynchronously, capturing stdout/stderr separately.
---@param cmd string[] argv — never a shell string
---@param opts? table { cwd?: string }
---@param on_done fun(code: integer, stdout: string[], stderr: string[])
---@return integer job id (-1 on failure)
function M.run_cmd(cmd, opts, on_done)
	opts = opts or {}
	local stdout, stderr = {}, {}

	local function append(tbl)
		return function(_, data)
			for _, l in ipairs(data or {}) do
				if l ~= "" then
					tbl[#tbl + 1] = l
				end
			end
		end
	end

	-- nvim 0.12 raises E475 for a missing executable or an invalid cwd
	-- instead of returning <= 0, so the spawn must be pcall-guarded.
	local ok, job = pcall(vim.fn.jobstart, cmd, {
		cwd = opts.cwd,
		stdout_buffered = true,
		stderr_buffered = true,
		on_stdout = append(stdout),
		on_stderr = append(stderr),
		on_exit = function(_, code)
			vim.schedule(function()
				on_done(code, stdout, stderr)
			end)
		end,
	})
	if not ok or type(job) ~= "number" or job <= 0 then
		vim.schedule(function()
			on_done(-1, stdout, stderr)
		end)
		return -1
	end
	return job
end

--- Compute a centered float geometry that always fits inside the editor.
--- A rounded border costs two cells on each axis; on screens too small for a
--- bordered float, fall back to a borderless window instead of overflowing.
---@param columns integer editor width in cells
---@param lines integer editor height in cells
---@param line_count integer number of output lines
---@return table { width, height, row, col, border }
function M.output_geometry(columns, lines, line_count)
	columns = math.max(1, math.floor(columns or vim.o.columns))
	lines = math.max(1, math.floor(lines or vim.o.lines))
	line_count = math.max(1, line_count or 1)

	local border = 2
	local max_width = columns - border - 2 -- border + breathing room
	local max_height = lines - border - 2
	if max_width < 1 or max_height < 1 then
		border = 0
		max_width = columns
		max_height = lines
	end

	local width = math.min(120, math.max(60, columns - 20), max_width)
	local height = math.min(30, math.max(8, line_count), max_height)
	width = math.max(1, width)
	height = math.max(1, height)

	return {
		width = width,
		height = height,
		row = math.max(0, math.floor((lines - (height + border)) / 2)),
		col = math.max(0, math.floor((columns - (width + border)) / 2)),
		border = border,
	}
end

--- Show captured output in a floating scratch window (existing float UI style).
---@param title string
---@param lines string[]
---@return integer win
function M.show_output(title, lines)
	if not lines or #lines == 0 then
		lines = { "(no output)" }
	end
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)

	local geo = M.output_geometry(vim.o.columns, vim.o.lines, #lines)
	local config = {
		relative = "editor",
		style = "minimal",
		row = geo.row,
		col = geo.col,
		width = geo.width,
		height = geo.height,
	}
	if geo.border > 0 then
		config.border = "rounded"
		config.title = " " .. title .. " "
	end

	local win = vim.api.nvim_open_win(buf, true, config)
	vim.keymap.set("n", "q", function()
		vim.api.nvim_win_close(win, true)
	end, { buffer = buf })
	vim.keymap.set("n", "<Esc>", function()
		vim.api.nvim_win_close(win, true)
	end, { buffer = buf })
	return win
end

--- Safety gate for clean operations: only directories inside <root> are
--- deletable. Realpaths are compared, so symlinks cannot escape the project.
---@param root string
---@param dir string
---@param opts? { require_cache?: boolean }
---@return boolean
function M.validate_clean_dir(root, dir, opts)
	opts = opts or {}
	if type(root) ~= "string" or type(dir) ~= "string" or root == "" or dir == "" then
		return false
	end
	local real_root = vim.uv.fs_realpath(root)
	if not real_root then
		return false
	end
	real_root = vim.fs.normalize(real_root)

	local real_dir = vim.uv.fs_realpath(vim.fs.normalize(dir))
	if not real_dir then
		-- Missing dir: canonicalize the parent so `<root>/build` stays valid
		-- before its first configure, without accepting `..` escapes.
		local normalized = vim.fs.normalize(dir)
		local parent = vim.fs.dirname(normalized)
		if parent == normalized then
			return false
		end
		local real_parent = vim.uv.fs_realpath(parent)
		if not real_parent then
			return false
		end
		real_dir = vim.fs.normalize(vim.fs.joinpath(real_parent, vim.fs.basename(normalized)))
	end
	real_dir = vim.fs.normalize(real_dir)

	if real_dir == real_root or real_dir:sub(1, #real_root + 1) ~= real_root .. "/" then
		return false
	end
	-- Legacy API contract: without opts, only <root>/build. Callers that know
	-- about preset/kind directories opt in explicitly.
	if not opts.require_cache and not opts.allow_nested then
		if real_dir ~= vim.fs.joinpath(real_root, "build") then
			return false
		end
	end
	if opts.require_cache and vim.fn.filereadable(real_dir .. "/CMakeCache.txt") == 0 then
		return false
	end
	return true
end

--- Reject roots that must never be cleaned (/, $HOME, non-CMake dirs).
---@param root string|nil
---@return boolean ok, string|nil reason
function M.validate_clean_root(root)
	if type(root) ~= "string" or root == "" then
		return false, "empty project root"
	end
	local norm = vim.fs.normalize(root)
	if norm == "/" then
		return false, "project root is /"
	end
	if norm == vim.fs.normalize(vim.fn.expand("~")) then
		return false, "project root is $HOME"
	end
	if vim.fn.filereadable(norm .. "/CMakeLists.txt") == 0 then
		return false, "no CMakeLists.txt in " .. norm
	end
	return true, nil
end

--- Acquire the single operation slot (build, configure, or clean).
---@param kind string "build"|"configure"|"clean"
---@return table|nil owner token, nil when another operation is active
local function begin_operation(kind)
	if M.building or operation then
		local current = operation and operation.kind or "another operation"
		local label
		if current == "build" then
			label = "a build"
		elseif current == "configure" or current == "clean" then
			label = "a CMake " .. current
		else
			label = "another operation"
		end
		notify(label .. " is already running — wait for it to finish", vim.log.levels.WARN)
		return nil
	end
	operation_seq = operation_seq + 1
	operation = { kind = kind, id = operation_seq }
	M.building = true
	return operation
end

--- Release the slot only when `token` still owns it. This keeps late or
--- duplicate callbacks from clearing a newer operation's lock.
---@param token table|nil
local function end_operation(token)
	if not token or operation ~= token then
		return
	end
	operation = nil
	M.building = false
end

-- ── single-file builds ──────────────────────────────────────────────────────

--- Build one source file. on_done(binary|nil).
---@param source string
---@param on_done? fun(binary: string|nil)
---@param opts? table { silent_success?: boolean } suppress the output float on success
function M.build_single(source, on_done, opts)
	on_done = on_done or function() end
	opts = opts or {}

	local token = begin_operation("build")
	if not token then
		on_done(nil)
		return
	end

	local ext = vim.fn.fnamemodify(source, ":e"):lower()
	local cwd = vim.fn.fnamemodify(source, ":h")
	local dir = cache_dir_path(source)
	local function finish(binary, exit_code)
		end_operation(token)
		events.built({
			root = cwd,
			build_dir = dir,
			project_kind = "single",
			ok = binary ~= nil,
			source = source,
			exit_code = exit_code,
		})
		on_done(binary)
	end

	local compiler = M.find_compiler_for(ext)
	if not compiler then
		M.last = { ok = false }
		notify("no compiler found for ." .. ext .. " (g++/clang++/gcc on PATH)", vim.log.levels.ERROR)
		finish(nil)
		return
	end

	vim.fn.mkdir(dir, "p")
	local output = dir .. "/" .. vim.fn.fnamemodify(source, ":t:r")
	local cmd = M.single_file_cmd({ compiler = compiler, source = source, output = output, ext = ext })
	local started = walltime()

	M.run_cmd(cmd, { cwd = cwd }, function(code, out, err)
		local lines = {}
		vim.list_extend(lines, out)
		vim.list_extend(lines, err)
		local items = M.parse_diagnostics(lines, cwd)
		M.set_quickfix(items)

		if code == 0 and vim.fn.filereadable(output) == 1 then
			if not opts.silent_success then
				M.show_output("LeVIX C++ Build", lines)
			end
			M.last = { ok = true, binary = output, started = started, project = { kind = "single", source = source } }
			notify("build ok → " .. output)
			finish(output, code)
		else
			M.show_output("LeVIX C++ Build", lines)
			M.last = { ok = false }
			notify(
				string.format(
					"build failed (exit %d)%s",
					code,
					#items > 0 and (" — " .. #items .. " diagnostic(s) in quickfix") or ""
				),
				vim.log.levels.ERROR
			)
			finish(nil, code)
		end
	end)
end

-- ── CMake ───────────────────────────────────────────────────────────────────

--- Configure a CMake project (compile_commands.json, Ninja on fresh caches).
--- Never overrides an existing generator or build type.
---@param root string
---@param on_done? fun(ok: boolean)
---@param opts? table { silent_success?: boolean, internal?: boolean,
---   build_dir?: string, configure_preset?: string, cache_variables?: table }
---   internal = true means the parent build already owns the operation slot.
---   build_dir defaults to <root>/build. configure_preset uses `cmake --preset`
---   and lets CMake resolve the binaryDir. cache_variables are only applied to a
---   fresh cache so an existing configuration is never silently overridden.
function M.cmake_configure(root, on_done, opts)
	on_done = on_done or function() end
	opts = opts or {}
	local build_dir = opts.build_dir and vim.fs.normalize(opts.build_dir) or (root .. "/build")
	local fresh = vim.fn.filereadable(build_dir .. "/CMakeCache.txt") == 0

	local token
	if not opts.internal then
		token = begin_operation("configure")
		if not token then
			on_done(false)
			return
		end
	end
	local function finish(ok)
		end_operation(token)
		if ok then
			events.configured({
				root = root,
				build_dir = build_dir,
				configure_preset = opts.configure_preset,
				internal = not not opts.internal,
			})
		end
		on_done(ok)
	end

	if vim.fn.executable("cmake") ~= 1 then
		notify("cmake not found on PATH — install CMake or fix $PATH", vim.log.levels.ERROR)
		finish(false)
		return
	end

	local cmd
	if opts.configure_preset then
		cmd = { "cmake", "--preset", opts.configure_preset }
		vim.list_extend(cmd, { "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON" })
	else
		cmd = { "cmake", "-S", root, "-B", build_dir, "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON" }
		if fresh and vim.fn.executable("ninja") == 1 then
			vim.list_extend(cmd, { "-G", "Ninja" })
		end
		-- Only pick a build type for fresh caches: never override user config.
		if fresh and not (opts.cache_variables and opts.cache_variables.CMAKE_BUILD_TYPE) then
			vim.list_extend(cmd, { "-DCMAKE_BUILD_TYPE=Debug" })
		end
	end
	if fresh and opts.cache_variables then
		local keys = vim.tbl_keys(opts.cache_variables)
		table.sort(keys)
		for _, key in ipairs(keys) do
			vim.list_extend(cmd, { "-D" .. key .. "=" .. tostring(opts.cache_variables[key]) })
		end
	end

	local pf_ok, pf_err = preflight_build_dir(opts, build_dir, "configure")
	if not pf_ok then
		notify("refusing to configure: " .. tostring(pf_err), vim.log.levels.ERROR)
		finish(false)
		return
	end

	M.run_cmd(cmd, { cwd = root }, function(code, out, err)
		local lines = {}
		vim.list_extend(lines, out)
		vim.list_extend(lines, err)

		if code == 0 then
			if not opts.silent_success then
				M.show_output("LeVIX C++ Configure", lines)
			end
			notify("cmake configure ok (" .. build_dir .. ")")
			finish(true)
		else
			M.show_output("LeVIX C++ Configure", lines)
			notify("cmake configure failed (exit " .. code .. ")", vim.log.levels.ERROR)
			finish(false)
		end
	end)
end

--- Build a CMake project, configuring first when the cache or compile DB is missing.
---@param root string
---@param on_done? fun(ok: boolean)
---@param opts? table { silent_success?: boolean, build_dir?: string,
---   build_preset?: string, configure_preset?: string, cache_variables?: table }
---   build_preset uses `cmake --build --preset`; configure_preset and
---   cache_variables are forwarded when an implicit configure is needed.
function M.cmake_build(root, on_done, opts)
	on_done = on_done or function() end
	opts = opts or {}
	local build_dir = opts.build_dir and vim.fs.normalize(opts.build_dir) or (root .. "/build")

	local token = begin_operation("build")
	if not token then
		on_done(false)
		return
	end
	local function finish(ok, exit_code)
		end_operation(token)
		events.built({
			root = root,
			build_dir = build_dir,
			project_kind = "cmake",
			ok = ok,
			configure_preset = opts.configure_preset,
			build_preset = opts.build_preset,
			exit_code = exit_code,
		})
		on_done(ok)
	end

	local started = walltime()

	local function do_build()
		if vim.fn.executable("cmake") ~= 1 then
			M.last = { ok = false }
			notify("cmake not found on PATH — install CMake or fix $PATH", vim.log.levels.ERROR)
			finish(false)
			return
		end
		local cmd
		if opts.build_preset then
			cmd = { "cmake", "--build", "--preset", opts.build_preset, "--parallel" }
		else
			cmd = { "cmake", "--build", build_dir, "--parallel" }
		end
		local pf_ok, pf_err = preflight_build_dir(opts, build_dir, "build")
		if not pf_ok then
			M.last = { ok = false }
			notify("refusing to build: " .. tostring(pf_err), vim.log.levels.ERROR)
			finish(false)
			return
		end
		M.run_cmd(cmd, { cwd = root }, function(code, out, err)
			local lines = {}
			vim.list_extend(lines, out)
			vim.list_extend(lines, err)
			local items = M.parse_diagnostics(lines, root)
			M.set_quickfix(items)

			if code == 0 then
				if not opts.silent_success then
					M.show_output("LeVIX C++ Build", lines)
				end
				M.last = {
					ok = true,
					started = started,
					project = { kind = "cmake", root = root },
				}
				notify("cmake build ok")
				finish(true, code)
			else
				M.show_output("LeVIX C++ Build", lines)
				M.last = { ok = false }
				notify(
					string.format(
						"cmake build failed (exit %d)%s",
						code,
						#items > 0 and (" — " .. #items .. " diagnostic(s) in quickfix") or ""
					),
					vim.log.levels.ERROR
				)
				finish(false, code)
			end
		end)
	end

	local cache = vim.fn.filereadable(build_dir .. "/CMakeCache.txt") == 1
	local compile_db = vim.fn.filereadable(build_dir .. "/compile_commands.json") == 1
	if not cache or not compile_db then
		M.cmake_configure(root, function(ok)
			if ok then
				do_build()
			else
				M.last = { ok = false }
				finish(false)
			end
		end, {
			silent_success = opts.silent_success,
			internal = true,
			build_dir = build_dir,
			configure_preset = opts.configure_preset,
			cache_variables = opts.cache_variables,
			validate_build_dir = opts.validate_build_dir,
		})
	else
		do_build()
	end
end

--- Walk the build dir for executable files (depth-limited, skips CMakeFiles,
--- fetched deps and test scaffolding; newest first).
---@param build_dir string
---@return table[] { name, path, mtime }
function M.find_executables(build_dir)
	local acc = {}
	local u = uv()

	local function walk(dir, depth)
		if depth > 3 then
			return
		end
		local fd = u.fs_scandir(dir)
		if not fd then
			return
		end
		while true do
			local name, kind = u.fs_scandir_next(fd)
			if not name then
				break
			end
			local path = dir .. "/" .. name
			if kind == "directory" then
				if not SKIP_DIRS[name] then
					walk(path, depth + 1)
				end
			elseif kind == "file" or kind == "link" then
				if not is_library(name) and vim.fn.executable(path) == 1 then
					acc[#acc + 1] = { name = name, path = path, mtime = file_mtime(path) or 0 }
				end
			end
		end
	end

	walk(vim.fs.normalize(build_dir), 1)
	table.sort(acc, function(a, b)
		if a.mtime ~= b.mtime then
			return a.mtime > b.mtime
		end
		return a.path < b.path
	end)
	return acc
end

--- First output token of a Ninja build edge. Ninja escapes spaces as "$ ".
---@param outputs string
---@return string
local function first_ninja_output(outputs)
	local out = {}
	local i, n = 1, #outputs
	while i <= n do
		local ch = outputs:sub(i, i)
		if ch == " " then
			break
		end
		if ch == "$" and i < n then
			local escaped = outputs:sub(i + 1, i + 1)
			if escaped == " " or escaped == ":" or escaped == "$" then
				out[#out + 1] = escaped
				i = i + 2
			else
				out[#out + 1] = ch
				i = i + 1
			end
		else
			out[#out + 1] = ch
			i = i + 1
		end
	end
	return table.concat(out)
end

--- Split a linker command line into argv, respecting single/double quotes and
--- backslash escapes (CMake quotes paths containing spaces in link.txt).
---@param line string
---@return string[]
local function split_command(line)
	local args, current = {}, {}
	local quote = nil
	local i, n = 1, #line
	while i <= n do
		local ch = line:sub(i, i)
		if quote then
			if ch == quote then
				quote = nil
			elseif ch == "\\" and i < n then
				i = i + 1
				current[#current + 1] = line:sub(i, i)
			else
				current[#current + 1] = ch
			end
		elseif ch == "'" or ch == '"' then
			quote = ch
		elseif ch == "\\" and i < n then
			i = i + 1
			current[#current + 1] = line:sub(i, i)
		elseif ch:match("%s") then
			if #current > 0 then
				args[#args + 1] = table.concat(current)
				current = {}
			end
		else
			current[#current + 1] = ch
		end
		i = i + 1
	end
	if #current > 0 then
		args[#args + 1] = table.concat(current)
	end
	return args
end

--- Paths of executable targets declared by the generated build system.
--- Ninja edges use `...EXECUTABLE_LINKER...`; Makefiles use link.txt with -o.
---@param build_dir string
---@return string[] declared sorted absolute paths
---@return string|nil reason when no target metadata is available
function M.find_target_executables(build_dir)
	local root = vim.fs.normalize(build_dir)
	local declared, seen = {}, {}
	local u = uv()

	-- Match find_executables: targets under CMakeFiles, _deps, Testing, etc.
	-- are build scaffolding or fetched dependencies, not user-facing targets.
	local function in_skipped_output(path)
		local rel = path
		local prefix = root .. "/"
		if rel:sub(1, #prefix) == prefix then
			rel = rel:sub(#prefix + 1)
		end
		for segment in rel:gmatch("[^/]+") do
			if segment == "CMakeFiles" or TARGET_SCAN_SKIP_DIRS[segment] then
				return true
			end
		end
		return false
	end

	local function add(path, base)
		if not path or path == "" then
			return
		end
		if path:sub(1, 1) ~= "/" then
			path = (base or root) .. "/" .. path
		end
		path = vim.fs.normalize(path)
		local name = vim.fn.fnamemodify(path, ":t")
		if name == "" or is_library(name) or in_skipped_output(path) or seen[path] then
			return
		end
		seen[path] = true
		declared[#declared + 1] = path
	end

	local function scan_ninja(path)
		for _, line in ipairs(vim.fn.readfile(path)) do
			local outputs, rule = line:match("^build%s+(.-):%s+(%S+)")
			if outputs and rule and rule:find("EXECUTABLE_LINKER", 1, true) then
				add(first_ninja_output(outputs))
			end
		end
	end

	local function scan_link_txt(path)
		-- Makefile link commands run in the target's binary dir, so a relative
		-- -o is relative to <bindir>/CMakeFiles/<target>.dir/link.txt's bindir.
		local bindir = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(path)))
		for _, line in ipairs(vim.fn.readfile(path)) do
			local args = split_command(line)
			for i = 1, #args - 1 do
				if args[i] == "-o" then
					add(args[i + 1], bindir)
				elseif args[i]:match("^%-o.+") then
					add(args[i]:sub(3), bindir)
				end
			end
		end
	end

	-- link.txt lives at <bindir>/CMakeFiles/<target>.dir/link.txt. Walk the
	-- build tree without a depth limit, but never follow anything else inside
	-- CMakeFiles: only *.dir entries can own a link.txt. Dependency and test
	-- scaffolding directories are skipped entirely.
	local visited = {}
	local function walk(dir)
		local norm = vim.fs.normalize(dir)
		if visited[norm] then
			return
		end
		visited[norm] = true

		local fd = u.fs_scandir(dir)
		if not fd then
			return
		end
		while true do
			local name, kind = u.fs_scandir_next(fd)
			if not name then
				break
			end
			local path = dir .. "/" .. name
			if kind == "directory" then
				if name == "CMakeFiles" then
					local dirs = u.fs_scandir(path)
					if dirs then
						while true do
							local child, child_kind = u.fs_scandir_next(dirs)
							if not child then
								break
							end
							if child_kind == "directory" and child:sub(-4) == ".dir" then
								local link = path .. "/" .. child .. "/link.txt"
								if vim.fn.filereadable(link) == 1 then
									scan_link_txt(link)
								end
							end
						end
					end
				elseif not TARGET_SCAN_SKIP_DIRS[name] then
					walk(path)
				end
			elseif kind == "file" and name:sub(-6) == ".ninja" then
				scan_ninja(path)
			end
		end
	end

	walk(root)
	table.sort(declared)
	if #declared == 0 then
		return declared, "no Ninja or CMake link.txt target metadata found in " .. root
	end
	return declared, nil
end

--- Resolve executable candidates for run/debug after a successful build.
--- Declared target paths are accepted even when they are older than the build
--- (unchanged sibling targets are legitimate). Without target metadata, only
--- artifacts modified after the build started are accepted; anything else is
--- reported as unverifiable instead of being executed.
---@param build_dir string
---@param last? table build result (defaults to M.last)
---@return table { candidates, verified, target_aware, skipped, reason? }
function M.resolve_executables(build_dir, last)
	last = last or M.last
	if not last or not last.ok then
		return {
			candidates = {},
			verified = false,
			target_aware = false,
			skipped = 0,
			reason = "the last build did not succeed",
		}
	end

	local declared = M.find_target_executables(build_dir)
	local declared_set
	if #declared > 0 then
		declared_set = {}
		for _, path in ipairs(declared) do
			declared_set[path] = true
		end
	end

	local by_path = {}
	for _, exe in ipairs(M.find_executables(build_dir)) do
		by_path[vim.fs.normalize(exe.path)] = exe
	end
	-- Declared targets may sit outside the scanned depths or outside the build
	-- tree (CMAKE_RUNTIME_OUTPUT_DIRECTORY); they are still verified.
	for _, path in ipairs(declared) do
		if not by_path[path] and vim.fn.executable(path) == 1 then
			by_path[path] = {
				name = vim.fn.fnamemodify(path, ":t"),
				path = path,
				mtime = file_mtime(path) or 0,
			}
		end
	end

	local candidates, skipped = {}, 0
	for _, exe in pairs(by_path) do
		local declared_match = declared_set ~= nil and declared_set[vim.fs.normalize(exe.path)] == true
		local touched = last.started ~= nil and exe.mtime >= last.started
		-- With generator metadata, only declared targets are legitimate: a
		-- freshly touched helper script is not part of the build's outputs.
		if declared_match or (declared_set == nil and touched) then
			exe.verified = true
			exe.declared = declared_match
			exe.unchanged = last.started ~= nil and exe.mtime < last.started
			candidates[#candidates + 1] = exe
		else
			skipped = skipped + 1
		end
	end
	table.sort(candidates, function(a, b)
		if a.mtime ~= b.mtime then
			return a.mtime > b.mtime
		end
		return a.path < b.path
	end)

	if #candidates == 0 then
		local reason
		if declared_set then
			reason = "build succeeded but none of its declared executable targets exist in " .. build_dir
		else
			reason = "cannot verify which executable belongs to this build "
				.. "(no target metadata, and no artifact was modified after the build started)"
		end
		return {
			candidates = {},
			verified = false,
			target_aware = declared_set ~= nil,
			skipped = skipped,
			reason = reason,
		}
	end

	local reason
	if not declared_set and skipped > 0 then
		reason = string.format(
			"target metadata unavailable — ignored %d executable(s) not modified by this build",
			skipped
		)
	end
	return {
		candidates = candidates,
		verified = true,
		target_aware = declared_set ~= nil,
		skipped = skipped,
		reason = reason,
	}
end

--- True only when `build_dir` is a direct `build` or `build-<kind>` child of `root`.
---@param root string
---@param build_dir string
---@return boolean
local function is_direct_kind_dir(root, build_dir)
	local real_root = vim.uv.fs_realpath(root)
	local real_dir = vim.uv.fs_realpath(build_dir)
	if not real_root or not real_dir then
		return false
	end
	real_root = vim.fs.normalize(real_root)
	real_dir = vim.fs.normalize(real_dir)
	if vim.fs.dirname(real_dir) ~= real_root then
		return false
	end
	if vim.fs.dirname(vim.fs.normalize(build_dir)) ~= vim.fs.normalize(root) then
		return false
	end
	local name = vim.fs.basename(real_dir)
	return name == "build" or name:match("^build%-[%w_%-]+$") ~= nil
end

--- Independent clean-safety checks (root, realpath containment + cache,
--- direct-kind rule). Run before confirmation and again right before delete.
---@param root string
---@param build_dir string
---@param opts table
---@return boolean ok, string|nil err
local function validate_clean_target(root, build_dir, opts)
	local safe, reason = M.validate_clean_root(root)
	if not safe then
		return false, "refusing to clean: " .. reason
	end
	if not M.validate_clean_dir(root, build_dir, { require_cache = true }) then
		return false,
			"refusing to clean: " .. build_dir .. " is not a safe CMake build directory under " .. root
	end
	if not opts.preset_dir and not is_direct_kind_dir(root, build_dir) then
		return false,
			"refusing to clean: " .. build_dir .. " is not a direct build/build-<kind> dir under " .. root
	end
	return true, nil
end

local function validate_clean_preflight(opts, build_dir, phase)
	local ok, err = preflight_build_dir(opts, build_dir, phase)
	if not ok then
		return false, "refusing to clean: " .. tostring(err)
	end
	return true, nil
end

--- Clean a CMake project's build dir (validated + confirmed, never arbitrary).
---@param root string
---@param on_done? fun(ok: boolean)
---@param opts? table { force?: boolean, build_dir?: string, preset_dir?: boolean,
---   validate_build_dir?: fun(build_dir: string, phase: string): boolean, string|nil }
---   force = skip the confirmation prompt (tests/scripts); build_dir defaults to
---   <root>/build; preset_dir allows a CMake preset binaryDir that is not a
---   direct build/build-<kind> dir (still contained in root and cached).
function M.cmake_clean(root, on_done, opts)
	on_done = on_done or function() end
	opts = opts or {}
	local build_dir = opts.build_dir or (root .. "/build")

	local token = begin_operation("clean")
	if not token then
		on_done(false)
		return
	end
	local function finish(ok)
		end_operation(token)
		on_done(ok)
	end

	local safe, reason = M.validate_clean_root(root)
	if not safe then
		notify("refusing to clean: " .. reason, vim.log.levels.ERROR)
		finish(false)
		return
	end
	if vim.fn.isdirectory(build_dir) == 0 then
		notify("nothing to clean (" .. build_dir .. " does not exist)")
		finish(true)
		return
	end
	local target_ok, target_err = validate_clean_target(root, build_dir, opts)
	if not target_ok then
		notify(target_err, vim.log.levels.ERROR)
		finish(false)
		return
	end
	local preflight_ok, preflight_err = validate_clean_preflight(opts, build_dir, "clean")
	if not preflight_ok then
		notify(preflight_err, vim.log.levels.ERROR)
		finish(false)
		return
	end

	if not opts.force then
		if #vim.api.nvim_list_uis() == 0 then
			notify("no UI available to confirm — clean skipped (" .. build_dir .. ")", vim.log.levels.WARN)
			finish(false)
			return
		end
		local choice = vim.fn.confirm("Delete CMake build directory?\n" .. build_dir, "&Yes\n&No", 2)
		if choice ~= 1 then
			finish(false)
			return
		end
	end

	-- Final revalidation immediately before deletion: rerun both the profile
	-- build-tree preflight and every independent clean-safety check, even when
	-- --force skipped the prompt. Runs after confirmation so changes during the
	-- prompt (symlink swaps, cache removal, tree collision) abort the delete.
	local final_preflight_ok, final_preflight_err = validate_clean_preflight(opts, build_dir, "clean")
	local final_target_ok, final_target_err = validate_clean_target(root, build_dir, opts)
	if not final_preflight_ok or not final_target_ok then
		notify(
			(final_preflight_ok and final_target_err) or final_preflight_err,
			vim.log.levels.ERROR
		)
		finish(false)
		return
	end

	local rc = vim.fn.delete(build_dir, "rf")
	if rc ~= 0 then
		notify("failed to clean " .. build_dir .. " (delete returned " .. rc .. ")", vim.log.levels.ERROR)
		finish(false)
		return
	end
	notify("cleaned " .. build_dir)
	finish(true)
end

--- Clean the single-file build cache for one source file.
---@param source string
---@param on_done? fun(ok: boolean)
function M.clean_single(source, on_done)
	on_done = on_done or function() end

	local token = begin_operation("clean")
	if not token then
		on_done(false)
		return
	end
	local function finish(ok)
		end_operation(token)
		on_done(ok)
	end

	local dir = M.cache_dir(source)
	local expected_prefix = vim.fs.normalize(vim.fn.stdpath("cache") .. "/levix/cpp/")
	if vim.fs.normalize(dir):sub(1, #expected_prefix) ~= expected_prefix then
		notify("refusing to clean outside the LeVIX cache", vim.log.levels.ERROR)
		finish(false)
		return
	end
	local rc = vim.fn.delete(dir, "rf")
	if rc ~= 0 then
		notify("failed to clean " .. dir .. " (delete returned " .. rc .. ")", vim.log.levels.ERROR)
		finish(false)
		return
	end
	notify("cleaned " .. dir)
	finish(true)
end

return M
