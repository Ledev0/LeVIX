-- LeVIX C++ — Build Result contract
--
-- Pure structural validation and finalization helpers for build outcomes.
-- This module owns only the result vocabulary and state invariants; build
-- execution, executable discovery and resolution orchestration stay outside.
--
-- Contract:
--   {
--     ok = boolean,                      -- build outcome only
--     project_kind = "single"|"cmake",
--     root = string,                     -- raw path, never normalized here
--     build_dir = string,                -- raw path, never normalized here
--     source = string?,                  -- optional raw source path
--     started = number?,                 -- finite wall-clock start time
--     exit_code = integer?,              -- nil when no process result (-1 on spawn failure)
--     artifact = string?,                -- optional raw output path
--     resolution = "not_requested"|"resolved"|"ambiguous"|"unresolved"|"cancelled",
--     executable = string?,              -- raw path; only for resolution == "resolved"
--     target = { path = string, ... }?,  -- selected target metadata; only for resolved
--     candidates = table[]?,             -- ordered target metadata array
--     reason = string?,                  -- optional non-empty explanation
--     metadata = table?,                 -- optional structured diagnostics/details
--   }
--
-- Paths are stored verbatim and compared exactly; callers must not escape or
-- normalize them in this contract. A resolved result is validated with the
-- caller-supplied `opts.is_executable(path)` predicate; this module never
-- probes the filesystem itself. Target/candidate metadata requires `path`; it
-- also recognizes optional `name`, `mtime`, `declared`, `unchanged` and
-- `verified` fields and preserves additional metadata keys.
--
-- State invariants:
--   * ok = true means the build completed successfully; it never implies a
--     resolved executable.
--   * Failed builds (ok = false) must use resolution = "not_requested" and
--     cannot carry executable, target or candidates.
--   * Build-only results use resolution = "not_requested" and carry no
--     executable, target or candidates.
--   * resolution = "resolved" requires ok = true, a non-empty executable
--     accepted by opts.is_executable, and (when present) target.path must
--     equal executable and executable must be one of candidates.
--   * resolution = "ambiguous" requires ok = true, at least two unique
--     candidates, and no executable or target (never silently pick one).
--   * resolution = "unresolved" requires ok = true, no executable/target/
--     candidates, and leaves artifact available for readable non-executable
--     or otherwise unusable outputs.
--   * resolution = "cancelled" requires ok = true, no executable/target, and
--     may preserve candidates for diagnostics.
--   * Optional fields are omitted when nil. Unknown top-level fields are
--     rejected. Finalization deep-copies the input, so later mutation of the
--     draft cannot affect the finalized result. Finalized results are
--     immutable by convention; callers must not mutate them after receipt.

local M = {}

M.project_kinds = { "single", "cmake" }
M.resolutions = { "not_requested", "resolved", "ambiguous", "unresolved", "cancelled" }

local PROJECT_KIND = { single = true, cmake = true }
local RESOLUTION = {
	not_requested = true,
	resolved = true,
	ambiguous = true,
	unresolved = true,
	cancelled = true,
}

local TOP_FIELDS = {
	"ok",
	"project_kind",
	"root",
	"build_dir",
	"source",
	"started",
	"exit_code",
	"artifact",
	"resolution",
	"executable",
	"target",
	"candidates",
	"reason",
	"metadata",
}
local TOP_FIELD_SET = {}
for _, field in ipairs(TOP_FIELDS) do
	TOP_FIELD_SET[field] = true
end

local function nonempty_string(value)
	return type(value) == "string" and value ~= ""
end

local function finite_number(value)
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function integer_number(value)
	return finite_number(value) and value % 1 == 0
end

local function validate_candidate(value, label)
	if type(value) ~= "table" then
		return false, label .. " must be a table"
	end
	if not nonempty_string(value.path) then
		return false, label .. ".path must be a non-empty string"
	end
	if value.name ~= nil and not nonempty_string(value.name) then
		return false, label .. ".name must be a non-empty string"
	end
	if value.mtime ~= nil and not finite_number(value.mtime) then
		return false, label .. ".mtime must be a finite number"
	end
	for _, flag in ipairs({ "declared", "unchanged", "verified" }) do
		if value[flag] ~= nil and type(value[flag]) ~= "boolean" then
			return false, label .. "." .. flag .. " must be a boolean"
		end
	end
	return true
end

local function validate_candidates(candidates)
	if type(candidates) ~= "table" then
		return false, "candidates must be an array"
	end
	local count, max = 0, 0
	for key in pairs(candidates) do
		if type(key) ~= "number" or key < 1 or key % 1 ~= 0 then
			return false, "candidates must be an array"
		end
		if key > max then
			max = key
		end
		count = count + 1
	end
	if count == 0 then
		return false, "candidates must not be empty"
	end
	if count ~= max then
		return false, "candidates must be a contiguous array"
	end

	local paths = {}
	for i = 1, max do
		local candidate = candidates[i]
		local ok, err = validate_candidate(candidate, "candidates[" .. i .. "]")
		if not ok then
			return false, err
		end
		if paths[candidate.path] then
			return false, "duplicate candidate path: " .. candidate.path
		end
		paths[candidate.path] = true
	end
	return true, { count = count, paths = paths }
end

--- Validate a complete Build Result without mutating it.
--- For resolution == "resolved", opts.is_executable(path) is required and must
--- return true for the executable path.
---@param result table
---@param opts? { is_executable?: fun(path: string): boolean }
---@return boolean ok
---@return string|nil err
function M.validate(result, opts)
	if type(result) ~= "table" then
		return false, "build result must be a table"
	end
	for key in pairs(result) do
		if not TOP_FIELD_SET[key] then
			return false, "unknown build result field: " .. tostring(key)
		end
	end

	if type(result.ok) ~= "boolean" then
		return false, "ok must be a boolean"
	end
	if not PROJECT_KIND[result.project_kind] then
		return false, 'project_kind must be "single" or "cmake"'
	end
	if not RESOLUTION[result.resolution] then
		return false, "invalid resolution: " .. tostring(result.resolution)
	end
	if not nonempty_string(result.root) then
		return false, "root must be a non-empty string"
	end
	if not nonempty_string(result.build_dir) then
		return false, "build_dir must be a non-empty string"
	end
	if result.source ~= nil and not nonempty_string(result.source) then
		return false, "source must be a non-empty string"
	end
	if result.started ~= nil and not finite_number(result.started) then
		return false, "started must be a finite number"
	end
	if result.exit_code ~= nil and not integer_number(result.exit_code) then
		return false, "exit_code must be an integer"
	end
	if result.artifact ~= nil and not nonempty_string(result.artifact) then
		return false, "artifact must be a non-empty string"
	end
	if result.reason ~= nil and not nonempty_string(result.reason) then
		return false, "reason must be a non-empty string"
	end
	if result.metadata ~= nil and type(result.metadata) ~= "table" then
		return false, "metadata must be a table"
	end
	if result.executable ~= nil and not nonempty_string(result.executable) then
		return false, "executable must be a non-empty string"
	end

	local resolution = result.resolution
	if not result.ok and resolution ~= "not_requested" then
		return false, 'failed builds must use resolution "not_requested"'
	end

	local candidate_info
	if result.candidates ~= nil then
		local ok, info = validate_candidates(result.candidates)
		if not ok then
			return false, info
		end
		candidate_info = info
	end

	if result.target ~= nil then
		local ok, err = validate_candidate(result.target, "target")
		if not ok then
			return false, err
		end
	end

	if resolution == "not_requested" then
		if result.executable ~= nil then
			return false, 'executable is not allowed when resolution is "not_requested"'
		end
		if result.target ~= nil then
			return false, 'target is not allowed when resolution is "not_requested"'
		end
		if result.candidates ~= nil then
			return false, 'candidates are not allowed when resolution is "not_requested"'
		end
		return true
	end

	if resolution == "resolved" then
		if result.executable == nil then
			return false, 'resolution "resolved" requires an executable'
		end
		if result.target ~= nil and result.target.path ~= result.executable then
			return false, "target.path must equal executable"
		end
		if candidate_info ~= nil and not candidate_info.paths[result.executable] then
			return false, "executable must be one of the candidates"
		end
		if type(opts) ~= "table" or type(opts.is_executable) ~= "function" then
			return false, 'resolution "resolved" requires opts.is_executable validation'
		end
		local called, accepted = pcall(opts.is_executable, result.executable)
		if not called then
			return false, "executable validation failed: " .. tostring(accepted)
		end
		if accepted ~= true then
			return false, "executable path is not validated: " .. result.executable
		end
		return true
	end

	if result.executable ~= nil then
		return false, 'executable is only allowed when resolution is "resolved"'
	end
	if result.target ~= nil then
		return false, 'target is only allowed when resolution is "resolved"'
	end

	if resolution == "ambiguous" then
		if candidate_info == nil then
			return false, 'resolution "ambiguous" requires candidates'
		end
		if candidate_info.count < 2 then
			return false, 'resolution "ambiguous" requires at least two candidates'
		end
		return true
	end

	if resolution == "unresolved" then
		if result.candidates ~= nil then
			return false, 'candidates are not allowed when resolution is "unresolved"'
		end
		return true
	end

	-- resolution == "cancelled": candidates may be preserved for diagnostics.
	return true
end

--- Validate and finalize a Build Result.
--- Returns a fresh deep copy with optional nil fields omitted. The input is
--- never mutated and the returned table does not alias nested input tables.
---@param spec table
---@param opts? { is_executable?: fun(path: string): boolean }
---@return table|nil result
---@return string|nil err
function M.finalize(spec, opts)
	local ok, err = M.validate(spec, opts)
	if not ok then
		return nil, err
	end
	local result = {}
	for _, field in ipairs(TOP_FIELDS) do
		local value = spec[field]
		if value ~= nil then
			result[field] = vim.deepcopy(value)
		end
	end
	return result
end

return M
