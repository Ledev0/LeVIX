local M = {}

-- Validate JSON syntax (the caller reports failures once, after collecting them)
local function validate_json(content, filename)
	local ok, result = pcall(vim.fn.json_decode, content)
	if not ok then
		return false, string.format("invalid JSON in %s: %s", filename, result)
	end
	return true
end

-- Validate HTML structure
local function validate_html(content)
	if not string.match(content, "<!DOCTYPE") then
		vim.notify(
			"⚠️  Warning: index.html may not be valid HTML5 (missing <!DOCTYPE>)",
			vim.log.levels.WARN,
			{ title = "LeVIX New Web" }
		)
	end
	return true
end

-- Check if npm package is installed globally
local function check_npm_dependency(package_name, install_hint)
	if vim.fn.executable("npm") == 0 then
		return false, "npm not found in PATH"
	end

	local handle = io.popen("npm list -g " .. package_name .. " 2>/dev/null | grep -q " .. package_name)
	if not handle then
		return false, install_hint
	end
	local ok, _, code = handle:close()
	return code == 0, install_hint
end

-- Copy a template file from template_dir to the project directory.
-- Returns ok, error message; never notifies (the caller reports one error).
local function copy_template(template_dir, template_name, dest_path)
	local template_file = template_dir .. "/" .. template_name
	local dest_file = dest_path .. "/" .. template_name

	if vim.fn.filereadable(template_file) ~= 1 then
		return false, "template not found: " .. template_file
	end

	local read_ok, content = pcall(vim.fn.readfile, template_file)
	if not read_ok then
		return false, string.format("cannot read %s: %s", template_file, content)
	end

	local write_ok, write_err = pcall(vim.fn.writefile, content, dest_file)
	if not write_ok then
		return false, string.format("cannot write %s: %s", dest_file, write_err)
	end

	return true
end

-- Print a formatted summary of the created project
local function print_summary(project_name, project_path, project_type, npm_setup_needed, npm_command)
	local summary = {
		"",
		"════════════════════════════════════════════",
		"✨ " .. project_type .. " Project Created Successfully!",
		"════════════════════════════════════════════",
	}

	if npm_setup_needed then
		table.insert(summary, "⚠️  Additional setup required:")
		table.insert(summary, "   " .. npm_command)
		table.insert(summary, "")
	end

	table.insert(summary, "✍️  LeVIX features enabled in this project:")
	table.insert(summary, "   • Press <C-y>, for Emmet abbreviations")
	table.insert(summary, "   • <leader>cf to format file on save")
	table.insert(summary, "   • <leader>cl to lint file")
	table.insert(summary, "   • gd/gr/K for LSP navigation")
	table.insert(summary, "")
	table.insert(
		summary,
		"═══════════════════════════════════════════════════════════════════════════════"
	)
	table.insert(summary, "")

	for _, line in ipairs(summary) do
		print(line)
	end
end

-- Generic project scaffold from a template directory.
-- template_dir: absolute path to the template directory (e.g. stdpath("config") .. "/templates/frontend")
-- project_name: name of the new project directory
-- project_type: human-readable type label (e.g. "Frontend")
-- files_to_copy: list of filenames to copy from the template directory
-- returns boolean (success)
function M.new_from_template(template_dir, project_name, project_type, files_to_copy)
	if not project_name or project_name == "" then
		vim.notify("❌ Usage: :LeVIXNew<type> <project-name>", vim.log.levels.ERROR, {
			title = "LeVIX New " .. project_type,
		})
		return false
	end

	local cwd = vim.fn.getcwd()
	local project_path = cwd .. "/" .. project_name

	if vim.fn.isdirectory(project_path) == 1 then
		vim.notify(
			string.format("❌ Directory already exists: %s", project_path),
			vim.log.levels.ERROR,
			{ title = "LeVIX New " .. project_type }
		)
		return false
	end

	-- Preflight every template before touching the filesystem: a missing
	-- template must never create an empty/partial project directory.
	local missing = {}
	for _, file in ipairs(files_to_copy) do
		if vim.fn.filereadable(template_dir .. "/" .. file) ~= 1 then
			missing[#missing + 1] = file
		end
	end
	if #missing > 0 then
		vim.notify(
			string.format(
				"❌ Template check failed for %s: missing %s in %s",
				project_type,
				table.concat(missing, ", "),
				template_dir
			),
			vim.log.levels.ERROR,
			{ title = "LeVIX New " .. project_type }
		)
		return false
	end

	print(string.format(" [LeVIX] Creating %s project: %s", project_type, project_name))

	-- Only remove the directory on failure when this call created it.
	local created = vim.fn.isdirectory(project_path) == 0
	local mkdir_ok, mkdir_err = pcall(vim.fn.mkdir, project_path, "p")
	if not mkdir_ok then
		vim.notify(
			string.format("❌ Cannot create %s: %s", project_path, mkdir_err),
			vim.log.levels.ERROR,
			{ title = "LeVIX New " .. project_type }
		)
		return false
	end
	print(string.format(" [LeVIX] Created directory: %s", project_path))

	for _, file in ipairs(files_to_copy) do
		local copied, copy_err = copy_template(template_dir, file, project_path)
		if not copied then
			if created then
				vim.fn.delete(project_path, "rf")
			end
			vim.notify(
				string.format("❌ Failed to scaffold %s: %s", project_name, copy_err),
				vim.log.levels.ERROR,
				{ title = "LeVIX New " .. project_type }
			)
			return false
		end
	end

	-- Validate JSON files and starter paths, reporting one clear error.
	local problems = {}
	local json_files = { ".prettierrc.json", ".eslintrc.json", ".stylelintrc.json", "package.json" }
	for _, file in ipairs(json_files) do
		local file_path = project_path .. "/" .. file
		if vim.fn.filereadable(file_path) == 1 then
			local content = table.concat(vim.fn.readfile(file_path), "\n")
			local valid, err = validate_json(content, file)
			if not valid then
				problems[#problems + 1] = err
			end
		end
	end

	-- Validate HTML if index.html was copied
	local html_path = project_path .. "/index.html"
	if vim.fn.filereadable(html_path) == 1 then
		local html_content = table.concat(vim.fn.readfile(html_path), "\n")
		validate_html(html_content)
	end

	-- Validate starter files exist
	for _, file in ipairs(files_to_copy) do
		if vim.fn.filereadable(project_path .. "/" .. file) == 0 then
			problems[#problems + 1] = "file not created: " .. file
		end
	end

	if #problems > 0 then
		if created then
			vim.fn.delete(project_path, "rf")
		end
		vim.notify(
			"❌ Project validation failed:\n" .. table.concat(problems, "\n"),
			vim.log.levels.ERROR,
			{ title = "LeVIX New " .. project_type }
		)
		return false
	end

	-- Check stylelint-config-standard only for frontend projects
	local npm_needed = false
	local npm_command = ""
	if project_type == "Frontend" then
		local stylelint_ok, stylelint_hint =
			check_npm_dependency("stylelint-config-standard", "npm install -g stylelint-config-standard")
		if not stylelint_ok then
			npm_needed = true
			npm_command = "npm install -g stylelint-config-standard"
			vim.notify("⚠️  " .. stylelint_hint, vim.log.levels.WARN, { title = "LeVIX New " .. project_type .. " - Optional" })
		end
	end

	-- chdir, not vim.cmd("cd " .. path): project name is user input and must
	-- never be interpreted as command syntax.
	vim.fn.chdir(project_path)

	-- Open the project beside the editor: index.html in the edit pane and the
	-- project root in the Oil sidebar. Buffer assignment (instead of :edit)
	-- never discards an unsaved buffer that was open before scaffolding.
	local editor_win = vim.api.nvim_get_current_win()
	local oil_win = require("core.levix.oil").open(project_path)
	local index_path = project_path .. "/index.html"
	if editor_win ~= oil_win and vim.api.nvim_win_is_valid(editor_win) and vim.fn.filereadable(index_path) == 1 then
		local index = vim.fn.bufadd(index_path)
		vim.fn.bufload(index)
		vim.bo[index].buflisted = true
		vim.api.nvim_win_set_buf(editor_win, index)
		vim.api.nvim_set_current_win(editor_win)
	end

	print_summary(project_name, project_path, project_type, npm_needed, npm_command)
	return true
end

-- Scaffold a frontend project from templates/frontend/
function M.new_web_project(project_name)
	local template_dir = vim.fn.stdpath("config") .. "/templates/frontend"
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
	return M.new_from_template(template_dir, project_name, "Frontend", files)
end

return M
