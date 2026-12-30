-- LeVIX C++ — build engine
-- Async job execution (argv tables only, never shell strings), single-file
-- builds via an external cache dir, CMake configure/build/clean, quickfix
-- population, executable discovery and target-aware run selection.
--
-- M.last is a compatibility mirror of the most recent settled build:
--   { ok, binary?, started?, project }
-- Production run/debug consume the finalized operation result instead. CMake
-- artifacts are verified against executable targets declared by the generated
-- build system (Ninja edges / CMake link.txt) before they are offered for
-- execution.

local M = {}

local events = require("core.levix.cpp.events")
local build_result = require("core.levix.cpp.build_result")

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

--- Join a raw path prefix and a child without normalizing either part.
---@param base string
---@param child string
---@return string
local function join_child(base, child)
	if base:sub(-1) == "/" then
		return base .. child
	end
	return base .. "/" .. child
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

local function clone_cache_variables(value)
	if value == nil then
		return nil
	end
	if type(value) ~= "table" then
		return value
	end
	return vim.deepcopy(value)
end

local function new_build_operation(token, fields)
	return {
		id = token.id,
		token = token,
		kind = "build",
		project_kind = fields.project_kind,
		root = fields.root,
		build_dir = fields.build_dir,
		source = fields.source,
		started = walltime(),
		config = fields.config,
		settled = false,
	}
end

local function legacy_last_from_result(result)
	if not result.ok then
		return { ok = false }
	end
	if result.project_kind == "single" then
		return {
			ok = true,
			binary = result.artifact,
			started = result.started,
			project = { kind = "single", source = result.source },
		}
	end
	return {
		ok = true,
		started = result.started,
		project = { kind = "cmake", root = result.root },
	}
end

local function safe_tostring(value)
	local ok, text = pcall(tostring, value)
	if ok then
		return text
	end
	return "<unprintable error>"
end

local function report_event_failure(event, err)
	pcall(function()
		vim.notify(
			"LeVIX: " .. event .. " event failed: " .. safe_tostring(err),
			vim.log.levels.ERROR,
			{ title = "LeVIX C++" }
		)
	end)
end

local function build_event_info(op, result)
	if op.project_kind == "single" then
		return {
			root = op.root,
			build_dir = op.build_dir,
			project_kind = "single",
			ok = result.ok,
			source = op.source,
			exit_code = op.exit_code,
		}
	end
	return {
		root = op.root,
		build_dir = op.build_dir,
		project_kind = "cmake",
		ok = result.ok,
		configure_preset = op.config.configure_preset,
		build_preset = op.config.build_preset,
		exit_code = op.exit_code,
	}
end

local function emit_built_protected(op, result)
	local called, err = pcall(function()
		events.built(build_event_info(op, result))
	end)
	if not called then
		report_event_failure("LeVIXCppBuilt", err)
	end
end

local function emit_configured_protected(info)
	local called, err = pcall(function()
		events.configured(info)
	end)
	if not called then
		report_event_failure("LeVIXCppConfigured", err)
	end
end

local function report_finalization_failure(failure)
	pcall(function()
		notify("build result finalization failed: " .. safe_tostring(failure), vim.log.levels.ERROR)
	end)
end

local function settle_build_operation(op, outcome, on_done)
	if op.settled then
		return
	end
	op.settled = true

	op.exit_code = outcome.exit_code
	op.artifact = outcome.artifact
	op.reason = outcome.reason
	op.metadata = outcome.metadata

	local spec = {
		ok = outcome.ok == true,
		project_kind = op.project_kind,
		root = op.root,
		build_dir = op.build_dir,
		source = op.source,
		started = op.started,
		exit_code = op.exit_code,
		artifact = op.artifact,
		resolution = "not_requested",
		reason = op.reason,
		metadata = op.metadata,
	}
	local called, result, err = pcall(build_result.finalize, spec)
	if not called or type(result) ~= "table" or err ~= nil then
		local failure
		if called then
			failure = err or "build_result.finalize returned no result"
		else
			failure = result
		end
		end_operation(op.token)
		report_finalization_failure(failure)
		local legacy_failure = nil
		if op.project_kind == "cmake" then
			legacy_failure = false
		end
		on_done(legacy_failure)
		return
	end

	op.result = result
	M.last = legacy_last_from_result(result)
	end_operation(op.token)
	emit_built_protected(op, result)
	local legacy_value
	if op.project_kind == "single" then
		legacy_value = result.ok and result.artifact or nil
	else
		legacy_value = result.ok == true
	end
	on_done(legacy_value, result)
end

-- ── single-file builds ──────────────────────────────────────────────────────

--- Build one source file. on_done(binary|nil, result?).
---@param source string
---@param on_done? fun(binary: string|nil, result?: table)
---@param opts? table { silent_success?: boolean } suppress the output float on success
function M.build_single(source, on_done, opts)
	on_done = on_done or function() end
	opts = opts or {}

	local token = begin_operation("build")
	if not token then
		on_done(nil)
		return
	end

	local cwd = vim.fn.fnamemodify(source, ":h")
	local dir = cache_dir_path(source)
	local op = new_build_operation(token, {
		project_kind = "single",
		root = cwd,
		build_dir = dir,
		source = source,
		config = { silent_success = not not opts.silent_success },
	})
	local function finish(outcome)
		settle_build_operation(op, outcome, on_done)
	end

	local ext = vim.fn.fnamemodify(source, ":e"):lower()
	local compiler = M.find_compiler_for(ext)
	if not compiler then
		notify("no compiler found for ." .. ext .. " (g++/clang++/gcc on PATH)", vim.log.levels.ERROR)
		finish({ ok = false, reason = "compiler not found for ." .. ext })
		return
	end

	vim.fn.mkdir(dir, "p")
	local output = dir .. "/" .. vim.fn.fnamemodify(source, ":t:r")
	local cmd = M.single_file_cmd({ compiler = compiler, source = source, output = output, ext = ext })

	M.run_cmd(cmd, { cwd = cwd }, function(code, out, err)
		if op.settled then
			return
		end
		local lines = {}
		vim.list_extend(lines, out)
		vim.list_extend(lines, err)
		local items = M.parse_diagnostics(lines, cwd)
		M.set_quickfix(items)

		if code == 0 and vim.fn.filereadable(output) == 1 then
			if not op.config.silent_success then
				M.show_output("LeVIX C++ Build", lines)
			end
			notify("build ok → " .. output)
			finish({ ok = true, artifact = output, exit_code = code })
		else
			M.show_output("LeVIX C++ Build", lines)
			local reason
			if code == -1 then
				reason = "build command failed to start"
			elseif code ~= 0 then
				reason = "build failed with exit code " .. tostring(code)
			else
				reason = "compiler produced no readable output"
			end
			notify(
				string.format(
					"build failed (exit %d)%s",
					code,
					#items > 0 and (" — " .. #items .. " diagnostic(s) in quickfix") or ""
				),
				vim.log.levels.ERROR
			)
			finish({ ok = false, exit_code = code, reason = reason })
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
	-- Lock-mode dispatch only: avoid metatable option reads before the lock.
	local is_internal = rawget(opts, "internal") == true

	local token
	if not is_internal then
		token = begin_operation("configure")
		if not token then
			on_done(false)
			return
		end
	end

	local requested_build_dir = opts.build_dir
	local build_dir = requested_build_dir and vim.fs.normalize(requested_build_dir) or (root .. "/build")
	local fresh = vim.fn.filereadable(build_dir .. "/CMakeCache.txt") == 0
	local config = {
		internal = is_internal,
		silent_success = not not opts.silent_success,
		configure_preset = opts.configure_preset,
		cache_variables = clone_cache_variables(opts.cache_variables),
		validate_build_dir = opts.validate_build_dir,
		owner_active = opts._owner_active,
	}
	local configure_settled = false
	local function owner_allows()
		if not config.owner_active then
			return true
		end
		local called, active = pcall(config.owner_active)
		return called and active and true or false
	end
	local function finish(ok)
		if configure_settled then
			return
		end
		configure_settled = true
		if not owner_allows() then
			return
		end
		if token then
			end_operation(token)
		end
		if ok then
			emit_configured_protected({
				root = root,
				build_dir = build_dir,
				configure_preset = config.configure_preset,
				internal = config.internal,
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
	if config.configure_preset then
		cmd = { "cmake", "--preset", config.configure_preset }
		vim.list_extend(cmd, { "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON" })
	else
		cmd = { "cmake", "-S", root, "-B", build_dir, "-DCMAKE_EXPORT_COMPILE_COMMANDS=ON" }
		if fresh and vim.fn.executable("ninja") == 1 then
			vim.list_extend(cmd, { "-G", "Ninja" })
		end
		-- Only pick a build type for fresh caches: never override user config.
		if fresh and not (config.cache_variables and config.cache_variables.CMAKE_BUILD_TYPE) then
			vim.list_extend(cmd, { "-DCMAKE_BUILD_TYPE=Debug" })
		end
	end
	if fresh and config.cache_variables then
		local keys = vim.tbl_keys(config.cache_variables)
		table.sort(keys)
		for _, key in ipairs(keys) do
			vim.list_extend(cmd, { "-D" .. key .. "=" .. tostring(config.cache_variables[key]) })
		end
	end

	local pf_ok, pf_err = preflight_build_dir(config, build_dir, "configure")
	if not pf_ok then
		notify("refusing to configure: " .. tostring(pf_err), vim.log.levels.ERROR)
		finish(false)
		return
	end

	M.run_cmd(cmd, { cwd = root }, function(code, out, err)
		if configure_settled then
			return
		end
		if not owner_allows() then
			configure_settled = true
			return
		end
		local lines = {}
		vim.list_extend(lines, out)
		vim.list_extend(lines, err)

		if code == 0 then
			if not config.silent_success then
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
---@param on_done? fun(ok: boolean, result?: table)
---@param opts? table { silent_success?: boolean, build_dir?: string,
---   build_preset?: string, configure_preset?: string, cache_variables?: table }
---   build_preset uses `cmake --build --preset`; configure_preset and
---   cache_variables are forwarded when an implicit configure is needed.
function M.cmake_build(root, on_done, opts)
	on_done = on_done or function() end
	opts = opts or {}

	local token = begin_operation("build")
	if not token then
		on_done(false)
		return
	end

	local requested_build_dir = opts.build_dir
	local build_dir = requested_build_dir and vim.fs.normalize(requested_build_dir) or (root .. "/build")
	local config = {
		silent_success = not not opts.silent_success,
		configure_preset = opts.configure_preset,
		build_preset = opts.build_preset,
		cache_variables = clone_cache_variables(opts.cache_variables),
		validate_build_dir = opts.validate_build_dir,
	}
	local op = new_build_operation(token, {
		project_kind = "cmake",
		root = root,
		build_dir = build_dir,
		source = nil,
		config = config,
	})
	local function finish(outcome)
		settle_build_operation(op, outcome, on_done)
	end

	local function do_build()
		if op.settled then
			return
		end
		if vim.fn.executable("cmake") ~= 1 then
			notify("cmake not found on PATH — install CMake or fix $PATH", vim.log.levels.ERROR)
			finish({ ok = false, reason = "cmake not found on PATH" })
			return
		end
		local cmd
		if op.config.build_preset then
			cmd = { "cmake", "--build", "--preset", op.config.build_preset, "--parallel" }
		else
			cmd = { "cmake", "--build", op.build_dir, "--parallel" }
		end
		local pf_ok, pf_err = preflight_build_dir(op.config, op.build_dir, "build")
		if not pf_ok then
			notify("refusing to build: " .. tostring(pf_err), vim.log.levels.ERROR)
			finish({ ok = false, reason = tostring(pf_err or "build directory validation failed") })
			return
		end
		M.run_cmd(cmd, { cwd = op.root }, function(code, out, err)
			if op.settled then
				return
			end
			local lines = {}
			vim.list_extend(lines, out)
			vim.list_extend(lines, err)
			local items = M.parse_diagnostics(lines, op.root)
			M.set_quickfix(items)

			if code == 0 then
				if not op.config.silent_success then
					M.show_output("LeVIX C++ Build", lines)
				end
				notify("cmake build ok")
				finish({ ok = true, exit_code = code })
			else
				M.show_output("LeVIX C++ Build", lines)
				local reason
				if code == -1 then
					reason = "build command failed to start"
				else
					reason = "build failed with exit code " .. tostring(code)
				end
				notify(
					string.format(
						"cmake build failed (exit %d)%s",
						code,
						#items > 0 and (" — " .. #items .. " diagnostic(s) in quickfix") or ""
					),
					vim.log.levels.ERROR
				)
				finish({ ok = false, exit_code = code, reason = reason })
			end
		end)
	end

	local cache = vim.fn.filereadable(op.build_dir .. "/CMakeCache.txt") == 1
	local compile_db = vim.fn.filereadable(op.build_dir .. "/compile_commands.json") == 1
	if not cache or not compile_db then
		local configure_consumed = false
		M.cmake_configure(root, function(ok)
			if configure_consumed then
				return
			end
			configure_consumed = true
			if op.settled then
				return
			end
			if ok then
				do_build()
			else
				finish({
					ok = false,
					reason = "implicit cmake configure failed",
					metadata = { phase = "configure" },
				})
			end
		end, {
			silent_success = op.config.silent_success,
			internal = true,
			build_dir = op.build_dir,
			configure_preset = op.config.configure_preset,
			cache_variables = clone_cache_variables(op.config.cache_variables),
			validate_build_dir = op.config.validate_build_dir,
			_owner_active = function()
				return not op.settled
			end,
		})
	else
		do_build()
	end
end

--- Walk the build dir for executable files (depth-limited, skips CMakeFiles,
--- fetched deps and test scaffolding; newest first).
--- Public compatibility mode normalizes paths; opts.raw_paths preserves them.
---@param build_dir string
---@param opts? { raw_paths?: boolean }
---@return table[] { name, path, mtime }
function M.find_executables(build_dir, opts)
	local raw = opts and opts.raw_paths == true
	local root = raw and build_dir or vim.fs.normalize(build_dir)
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
			local path = join_child(dir, name)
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

	walk(root, 1)
	table.sort(acc, function(a, b)
		if a.mtime ~= b.mtime then
			return a.mtime > b.mtime
		end
		return a.path < b.path
	end)
	return acc
end

--- Split the outputs/rule of a Ninja build edge, ignoring escaped colons.
---@param line string
---@return string|nil outputs, string|nil rule
local function split_ninja_build(line)
	local body = line:match("^build%s+(.*)$")
	if not body then
		return nil, nil
	end
	local i, n = 1, #body
	while i <= n do
		local ch = body:sub(i, i)
		if ch == "$" and i < n then
			i = i + 2
		elseif ch == ":" then
			local outputs = body:sub(1, i - 1)
			local rule = body:sub(i + 1):match("^%s+(%S+)")
			return outputs, rule
		else
			i = i + 1
		end
	end
	return nil, nil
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
--- Public compatibility mode normalizes paths; opts.raw_paths preserves them.
---@param build_dir string
---@param opts? { raw_paths?: boolean }
---@return string[] declared sorted absolute paths
---@return string|nil reason when no target metadata is available
function M.find_target_executables(build_dir, opts)
	local raw = opts and opts.raw_paths == true
	local root = raw and build_dir or vim.fs.normalize(build_dir)
	local declared, seen = {}, {}
	local u = uv()

	-- Match find_executables: targets under CMakeFiles, _deps, Testing, etc.
	-- are build scaffolding or fetched dependencies, not user-facing targets.
	local function in_skipped_output(path)
		local rel = path
		local prefix = root:sub(-1) == "/" and root or (root .. "/")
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
			path = join_child(base or root, path)
		end
		if not raw then
			path = vim.fs.normalize(path)
		end
		local name = vim.fn.fnamemodify(path, ":t")
		if name == "" or is_library(name) or in_skipped_output(path) or seen[path] then
			return
		end
		seen[path] = true
		declared[#declared + 1] = path
	end

	local function scan_ninja(path)
		for _, line in ipairs(vim.fn.readfile(path)) do
			local outputs, rule = split_ninja_build(line)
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
		local key = raw and dir or vim.fs.normalize(dir)
		if visited[key] then
			return
		end
		visited[key] = true

		local fd = u.fs_scandir(dir)
		if not fd then
			return
		end
		while true do
			local name, kind = u.fs_scandir_next(fd)
			if not name then
				break
			end
			local path = join_child(dir, name)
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
								local link = join_child(join_child(path, child), "link.txt")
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

--- Match a discovered candidate explicitly by exact raw path and/or exact
--- candidate name. A string selector is name-only shorthand. No path
--- normalization or basename fallback is applied. Duplicate matches are
--- reported as ambiguous and never resolved to the first candidate.
---@param candidates table[]|nil
---@param selector string|{ path?: string, name?: string }
---@return table { status: "matched"|"ambiguous"|"not_found"|"invalid", candidate?: table, matches: table[], reason?: string }
function M.match_candidate(candidates, selector)
	if type(candidates) ~= "table" then
		return { status = "invalid", matches = {}, reason = "candidates must be an array" }
	end
	local spec
	if type(selector) == "string" then
		spec = { name = selector }
	elseif type(selector) == "table" then
		spec = selector
	else
		return { status = "invalid", matches = {}, reason = "target selector must be a string or table" }
	end
	if spec.path == nil and spec.name == nil then
		return { status = "invalid", matches = {}, reason = "target selector requires a path or name" }
	end
	if spec.path ~= nil and (type(spec.path) ~= "string" or spec.path == "") then
		return { status = "invalid", matches = {}, reason = "target path must be a non-empty string" }
	end
	if spec.name ~= nil and (type(spec.name) ~= "string" or spec.name == "") then
		return { status = "invalid", matches = {}, reason = "target name must be a non-empty string" }
	end

	local matches = {}
	for _, candidate in ipairs(candidates) do
		if type(candidate) == "table" then
			local path_ok = spec.path == nil or candidate.path == spec.path
			local name_ok = spec.name == nil or candidate.name == spec.name
			if path_ok and name_ok then
				matches[#matches + 1] = candidate
			end
		end
	end

	if #matches == 0 then
		return { status = "not_found", matches = matches, reason = "no discovered candidate matches the target" }
	end
	if #matches > 1 then
		return {
			status = "ambiguous",
			matches = matches,
			reason = string.format("%d candidates match the target", #matches),
		}
	end
	return { status = "matched", candidate = matches[1], matches = matches }
end

local function discovery_result(reason)
	return {
		candidates = {},
		verified = false,
		target_aware = false,
		skipped = 0,
		reason = reason,
	}
end

local function discover_impl(build_dir, state, opts, normalize_paths)
	opts = type(opts) == "table" and opts or {}
	if type(build_dir) ~= "string" or build_dir == "" then
		return discovery_result("build directory is missing")
	end
	if type(state) ~= "table" or state.ok ~= true then
		return discovery_result("the last build did not succeed")
	end
	local started = state.started
	if type(started) ~= "number" or started ~= started or started == math.huge or started == -math.huge then
		started = nil
	end

	local query_dir = normalize_paths and vim.fs.normalize(build_dir) or build_dir
	local scan_opts = (not normalize_paths) and { raw_paths = true } or nil
	local declared = M.find_target_executables(query_dir, scan_opts)
	local declared_set
	if #declared > 0 then
		declared_set = {}
		for _, path in ipairs(declared) do
			declared_set[path] = true
		end
	end

	local by_path = {}
	for _, exe in ipairs(M.find_executables(query_dir, scan_opts)) do
		by_path[exe.path] = exe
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
		if vim.fn.executable(exe.path) ~= 1 then
			skipped = skipped + 1
		else
			local declared_match = declared_set ~= nil and declared_set[exe.path] == true
			local touched = started ~= nil and exe.mtime >= started
			-- With generator metadata, only declared targets are legitimate: a
			-- freshly touched helper script is not part of the build's outputs.
			if declared_match or (declared_set == nil and touched) then
				local candidate = {}
				for key, value in pairs(exe) do
					candidate[key] = value
				end
				candidate.verified = true
				candidate.declared = declared_match
				candidate.unchanged = started ~= nil and exe.mtime < started
				candidates[#candidates + 1] = candidate
			else
				skipped = skipped + 1
			end
		end
	end
	table.sort(candidates, function(a, b)
		if a.mtime ~= b.mtime then
			return a.mtime > b.mtime
		end
		return a.path < b.path
	end)

	local result
	if #candidates == 0 then
		local reason
		if declared_set then
			reason = "build succeeded but none of its declared executable targets exist in " .. build_dir
		else
			reason = "cannot verify which executable belongs to this build "
				.. "(no target metadata, and no artifact was modified after the build started)"
		end
		result = {
			candidates = {},
			verified = false,
			target_aware = declared_set ~= nil,
			skipped = skipped,
			reason = reason,
		}
	else
		local reason
		if not declared_set and skipped > 0 then
			reason = string.format(
				"target metadata unavailable — ignored %d executable(s) not modified by this build",
				skipped
			)
		end
		result = {
			candidates = candidates,
			verified = true,
			target_aware = declared_set ~= nil,
			skipped = skipped,
			reason = reason,
		}
	end
	if opts.target ~= nil then
		result.match = M.match_candidate(result.candidates, opts.target)
	end
	return result
end

--- Discover and verify executable candidates for an explicit build directory
--- and explicit build state. This is the authoritative candidate-discovery
--- path: it never reads M.last, scans the supplied directory only once, and
--- preserves raw build_dir/candidate paths without normalization or escaping.
--- Build state is `{ ok = boolean, started?: finite number }`; a missing or
--- unsuccessful state returns no candidates with an explanatory reason.
--- With no target metadata, only executable artifacts modified at/after
--- `started` are accepted. With target metadata, only declared targets are
--- accepted (including unchanged siblings).
--- `opts.target` (string name or `{ path?, name? }`) adds `result.match` from
--- match_candidate() without silently choosing among ambiguous candidates.
---@param build_dir string
---@param state table
---@param opts? { target?: string|{ path?: string, name?: string } }
---@return table { candidates: table[], verified: boolean, target_aware: boolean, skipped: integer, reason?: string, match?: table }
function M.discover_candidates(build_dir, state, opts)
	return discover_impl(build_dir, state, opts, false)
end

--- Resolve executable candidates for run/debug after a successful build.
--- Legacy compatibility wrapper: uses `last` or M.last, normalizes paths and
--- delegates to the single discovery/verification implementation above.
--- Declared target paths are accepted even when they are older than the build
--- (unchanged sibling targets are legitimate). Without target metadata, only
--- artifacts modified after the build started are accepted; anything else is
--- reported as unverifiable instead of being executed.
---@param build_dir string
---@param last? table build result (defaults to M.last)
---@return table { candidates, verified, target_aware, skipped, reason? }
function M.resolve_executables(build_dir, last)
	last = last or M.last
	return discover_impl(build_dir, last, nil, true)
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

	local token = begin_operation("clean")
	if not token then
		on_done(false)
		return
	end
	local config = {
		build_dir = opts.build_dir or (root .. "/build"),
		force = not not opts.force,
		preset_dir = opts.preset_dir,
		validate_build_dir = opts.validate_build_dir,
	}
	local build_dir = config.build_dir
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
	local target_ok, target_err = validate_clean_target(root, build_dir, config)
	if not target_ok then
		notify(target_err, vim.log.levels.ERROR)
		finish(false)
		return
	end
	local preflight_ok, preflight_err = validate_clean_preflight(config, build_dir, "clean")
	if not preflight_ok then
		notify(preflight_err, vim.log.levels.ERROR)
		finish(false)
		return
	end

	if not config.force then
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
	local final_preflight_ok, final_preflight_err = validate_clean_preflight(config, build_dir, "clean")
	local final_target_ok, final_target_err = validate_clean_target(root, build_dir, config)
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
