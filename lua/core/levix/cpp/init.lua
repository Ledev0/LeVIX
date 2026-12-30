-- LeVIX C++ — module entry point
-- Registers :LeVIXCpp* commands and buffer-local keymaps for C/C++ buffers.
-- Keymaps: <leader>bc configure, bb build, br run, bd debug, bx clean.

local M = {}

-- Optional integration hook installed by the cpp-overkill profile. When unset
-- (profile inactive) every command keeps its legacy <root>/build behavior.
local context_resolver

---@param resolver fun(project: table): table|nil
function M.set_context_resolver(resolver)
	context_resolver = resolver
end

local function resolve_project(project)
	if not context_resolver or not project or project.kind ~= "cmake" then
		return project
	end
	local ok, resolved = pcall(context_resolver, project)
	if ok and type(resolved) == "table" then
		return vim.tbl_extend("force", project, resolved)
	end
	return project
end

--- Internal: exposed for tests; commands use it through project_or_warn().
---@param project table
---@return table
function M.resolve_project(project)
	return resolve_project(project)
end

local function snapshot_project(project)
	local cache_variables = project.cache_variables
	if type(cache_variables) == "table" then
		cache_variables = vim.deepcopy(cache_variables)
	end
	return {
		kind = project.kind,
		root = project.root,
		source = project.source,
		build_dir = project.build_dir,
		target = project.target,
		configure_preset = project.configure_preset,
		build_preset = project.build_preset,
		cache_variables = cache_variables,
		preset_dir = project.preset_dir,
		validate_build_dir = project.validate_build_dir,
	}
end

local function notify(msg, level, title)
	vim.notify("LeVIX: " .. msg, level or vim.log.levels.INFO, { title = title or "LeVIX C++" })
end

--- Detect the project for the current buffer, notifying the user on failure.
---@return table|nil
local function project_or_warn()
	if vim.api.nvim_buf_get_name(0) == "" then
		notify("save the buffer first — C++ commands need a file on disk", vim.log.levels.WARN)
		return nil
	end
	local project = require("core.levix.cpp.project").detect()
	if project then
		project = resolve_project(project)
	else
		notify("not a buildable C/C++ source file (.c/.cpp/.cxx/.cc)", vim.log.levels.WARN)
	end
	return project
end

--- Path relative to the build dir, for picker labels.
---@param path string
---@param build_dir string
---@return string
local function relative_label(path, build_dir)
	local prefix = vim.fs.normalize(build_dir) .. "/"
	if path:sub(1, #prefix) == prefix then
		return path:sub(#prefix + 1)
	end
	return vim.fn.fnamemodify(path, ":t")
end

--- Ask the user to pick an executable verified by this build.
--- Candidates come from build.discover_candidates() using the finalized build
--- result: declared CMake targets (including unchanged siblings) and artifacts
--- actually modified by the build. Unverifiable artifacts are refused with an
--- explicit reason.
---@param flow table private command flow snapshot
---@param result table finalized operation result
---@param on_pick fun(exe: table)
local function resolve_exe(flow, result, on_pick)
	local build = require("core.levix.cpp.build")
	local build_dir = result.build_dir
	local selection = build.discover_candidates(build_dir, { ok = result.ok == true, started = result.started })

	if #selection.candidates == 0 then
		notify(selection.reason or ("no verified executable found in " .. build_dir), vim.log.levels.ERROR)
		return
	end
	if selection.reason and not selection.target_aware then
		notify(selection.reason, vim.log.levels.WARN)
	end

	local exes = selection.candidates
	if flow.target then
		for _, exe in ipairs(exes) do
			if exe.name == flow.target then
				on_pick(exe)
				return
			end
		end
		notify("selected target " .. flow.target .. " is not in this build — pick another", vim.log.levels.WARN)
	end
	if #exes == 1 then
		on_pick(exes[1])
		return
	end

	vim.ui.select(exes, {
		prompt = "LeVIX: multiple executables — pick one",
		format_item = function(exe)
			local label = relative_label(exe.path, build_dir)
			if exe.unchanged then
				label = label .. "  [unchanged]"
			end
			return label
		end,
	}, function(choice)
		if choice then
			on_pick(choice)
		end
	end)
end

--- Run an executable in the shared LeVIX run float.
---@param exe table { name, path }
---@param cwd string
local function run_exe(exe, cwd)
	require("core.levix.runner").exec_cmd(vim.fn.shellescape(exe.path), cwd)
end

--- CMake options contributed by the active cpp-overkill context (profile).
---@param project table
---@return table
local function cmake_opts(project)
	return {
		build_dir = project.build_dir,
		configure_preset = project.configure_preset,
		build_preset = project.build_preset,
		cache_variables = project.cache_variables,
		preset_dir = project.preset_dir,
		validate_build_dir = project.validate_build_dir,
	}
end

--- Build the current project and hand the executable to `on_exe`.
---@param flow table private command flow snapshot
---@param on_exe fun(exe: table)
local function build_then(flow, on_exe)
	local build = require("core.levix.cpp.build")

	if flow.kind == "cmake" then
		local opts = cmake_opts(flow)
		opts.silent_success = true
		build.cmake_build(flow.root, function(ok, result)
			if ok ~= true or type(result) ~= "table" or result.ok ~= true then
				return
			end
			resolve_exe(flow, result, on_exe)
		end, opts)
	else
		build.build_single(flow.source, function(binary, result)
			if binary == nil or type(result) ~= "table" or result.ok ~= true or result.artifact == nil then
				return
			end
			local artifact = result.artifact
			on_exe({ name = vim.fn.fnamemodify(artifact, ":t"), path = artifact })
		end, { silent_success = true })
	end
end

-- ── commands ────────────────────────────────────────────────────────────────

function M.configure()
	local project = project_or_warn()
	if not project then
		return
	end
	if project.kind ~= "cmake" then
		notify("no CMakeLists.txt found — configure applies to CMake projects only", vim.log.levels.WARN)
		return
	end
	local flow = snapshot_project(project)
	require("core.levix.cpp.build").cmake_configure(flow.root, nil, cmake_opts(flow))
end

function M.build()
	local project = project_or_warn()
	if not project then
		return
	end
	local flow = snapshot_project(project)
	local build = require("core.levix.cpp.build")
	if flow.kind == "cmake" then
		build.cmake_build(flow.root, nil, cmake_opts(flow))
	else
		build.build_single(flow.source)
	end
end

function M.run()
	local project = project_or_warn()
	if not project then
		return
	end
	local flow = snapshot_project(project)
	build_then(flow, function(exe)
		run_exe(exe, flow.root)
	end)
end

function M.debug()
	local project = project_or_warn()
	if not project then
		return
	end
	local flow = snapshot_project(project)
	build_then(flow, function(exe)
		require("core.levix.cpp.debug").launch(exe.path, flow.root)
	end)
end

function M.clean()
	local project = project_or_warn()
	if not project then
		return
	end
	local flow = snapshot_project(project)
	local build = require("core.levix.cpp.build")
	if flow.kind == "cmake" then
		local opts = cmake_opts(flow)
		build.cmake_clean(flow.root, nil, {
			build_dir = opts.build_dir,
			preset_dir = opts.preset_dir,
			validate_build_dir = opts.validate_build_dir,
		})
	else
		build.clean_single(flow.source)
	end
end

-- ── setup ───────────────────────────────────────────────────────────────────

function M.setup()
	vim.api.nvim_create_user_command("LeVIXCppConfigure", M.configure, { desc = "C++: Configure CMake project" })
	vim.api.nvim_create_user_command("LeVIXCppBuild", M.build, { desc = "C++: Build current project" })
	vim.api.nvim_create_user_command("LeVIXCppRun", M.run, { desc = "C++: Build and run" })
	vim.api.nvim_create_user_command("LeVIXCppDebug", M.debug, { desc = "C++: Build and debug the produced binary" })
	vim.api.nvim_create_user_command("LeVIXCppClean", M.clean, { desc = "C++: Clean build artifacts" })

	local group = vim.api.nvim_create_augroup("LeVIXCpp", { clear = true })
	vim.api.nvim_create_autocmd("FileType", {
		group = group,
		pattern = { "c", "cpp" },
		callback = function(args)
			local function map(lhs, rhs, desc)
				vim.keymap.set("n", lhs, rhs, { buffer = args.buf, desc = desc })
			end
			map("<leader>bc", "<cmd>LeVIXCppConfigure<CR>", "C++: Configure")
			map("<leader>bb", "<cmd>LeVIXCppBuild<CR>", "C++: Build")
			map("<leader>br", "<cmd>LeVIXCppRun<CR>", "C++: Build & Run")
			map("<leader>bd", "<cmd>LeVIXCppDebug<CR>", "C++: Build & Debug")
			map("<leader>bx", "<cmd>LeVIXCppClean<CR>", "C++: Clean")
		end,
	})
end

return M
