-- LeVIX C++ module tests (headless, dependency-free)
-- Run: nvim --headless -u tests/minimal_init.lua -l tests/cpp/test_cpp.lua
-- Uses temporary directories only; never touches real user projects.

local project = require("core.levix.cpp.project")
local build = require("core.levix.cpp.build")
local clangd = require("core.levix.cpp.clangd")
local cpp = require("core.levix.cpp")

-- silence notifies unless explicitly debugging
local real_notify = vim.notify
vim.notify = function() end

local T = { passed = 0, failed = 0, skipped = 0, total = 0, names = {}, failures = {} }
local temp_dirs = {}
local SKIP = {}

local function test(name, fn)
	if T.names[name] then
		T.failed = T.failed + 1
		T.failures[#T.failures + 1] = "duplicate test name: " .. name
		print("FAIL duplicate test name: " .. name)
		return
	end
	T.names[name] = true
	T.total = T.total + 1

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

local function skip(name, reason)
	print("skip " .. name .. " (" .. reason .. ")")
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
	dir = vim.fs.normalize(dir)
	temp_dirs[#temp_dirs + 1] = dir
	return dir
end

local function writefile(path, lines)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile(lines, path)
end

local function make_executable(path)
	vim.fn.mkdir(vim.fs.dirname(path), "p")
	vim.fn.writefile({ "" }, path)
	vim.fn.setfperm(path, "rwxr-xr-x")
end

local function set_mtime(path, seconds)
	local ok = vim.uv.fs_utime(path, seconds, seconds)
	truthy(ok, "failed to set mtime for " .. path)
end

--- Replace build.run_cmd for one test, always restoring it afterwards.
local function with_run_cmd(stub, fn)
	local real = build.run_cmd
	build.run_cmd = stub
	local ok, err = pcall(fn)
	build.run_cmd = real
	build.building = false
	if not ok then
		error(err, 0)
	end
end

local function find_exe(candidates, name)
	for _, exe in ipairs(candidates) do
		if exe.name == name then
			return exe
		end
	end
	return nil
end

--- Close output floats only; the main window must survive.
local function cleanup_windows()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		local ok, cfg = pcall(vim.api.nvim_win_get_config, win)
		if ok and cfg.relative ~= "" then
			pcall(vim.api.nvim_win_close, win, true)
		end
	end
end

--- Wait for an async build to settle, never silently passing a timeout.
local function wait_for(predicate, timeout, label)
	local ok = vim.wait(timeout, predicate, 50)
	truthy(ok, (label or "async operation") .. " timed out")
end

-- ── detection ──────────────────────────────────────────────────────────────

test("detects single-file project", function()
	local dir = tmpdir("single")
	local src = dir .. "/main.cpp"
	writefile(src, { "int main() { return 0; }" })
	local p = project.detect({ path = src })
	truthy(p, "detection returned nil")
	eq(p.kind, "single")
	eq(p.root, dir)
	eq(p.source, src)
end)

test("detects CMake project root from nested source", function()
	local dir = tmpdir("cmake")
	writefile(dir .. "/CMakeLists.txt", { "project(demo CXX)", "add_executable(app src/main.cpp)" })
	local src = dir .. "/src/main.cpp"
	writefile(src, { "int main() { return 0; }" })
	local p = project.detect({ path = src })
	truthy(p, "detection returned nil")
	eq(p.kind, "cmake")
	eq(p.root, dir)
	eq(p.build_dir, dir .. "/build")
end)

test("detects CMake project when source sits next to CMakeLists.txt", function()
	local dir = tmpdir("cmake-flat")
	writefile(dir .. "/CMakeLists.txt", { "project(demo CXX)", "add_executable(app main.cpp)" })
	local src = dir .. "/main.cpp"
	writefile(src, { "int main() { return 0; }" })
	local p = project.detect({ path = src })
	eq(p.kind, "cmake")
	eq(p.root, dir)
end)

test("prefers nearest CMakeLists when nested projects exist", function()
	local outer = tmpdir("cmake-outer")
	writefile(outer .. "/CMakeLists.txt", { "project(outer CXX)" })
	local inner = outer .. "/inner"
	vim.fn.mkdir(inner, "p")
	writefile(inner .. "/CMakeLists.txt", { "project(inner CXX)" })
	local src = inner .. "/app.cpp"
	writefile(src, { "int main() { return 0; }" })
	eq(project.detect({ path = src }).root, inner)
end)

test("rejects non-C++ buffers", function()
	local dir = tmpdir("other")
	local src = dir .. "/notes.txt"
	writefile(src, { "hi" })
	eq(project.detect({ path = src }), nil)
end)

test("rejects headers as buildable sources", function()
	local dir = tmpdir("headers")
	for _, name in ipairs({ "a.h", "b.hpp" }) do
		local src = dir .. "/" .. name
		writefile(src, { "#pragma once" })
		eq(project.detect({ path = src }), nil, name .. " must not be buildable")
	end
end)

test("extension matching is case-insensitive", function()
	local dir = tmpdir("case")
	local src = dir .. "/MAIN.CPP"
	writefile(src, { "int main() { return 0; }" })
	eq(project.detect({ path = src }).kind, "single")
end)

-- ── paths with spaces ──────────────────────────────────────────────────────

test("handles paths containing spaces", function()
	local dir = tmpdir("spaces")
	local spaced = dir .. "/my proj"
	vim.fn.mkdir(spaced, "p")
	local src = spaced .. "/my file.cpp"
	writefile(src, { "int main() { return 0; }" })

	local p = project.detect({ path = src })
	eq(p.kind, "single")
	eq(p.root, spaced)

	local output = spaced .. "/out dir/bin name"
	local cmd = build.single_file_cmd({ compiler = "/usr/bin/g++", source = src, output = output })
	eq(cmd[6], src, "source must be one argv element")
	eq(cmd[7], "-o")
	eq(cmd[8], output, "output must be one argv element")
end)

-- ── command construction ───────────────────────────────────────────────────

test("single-file C++ compiler flags", function()
	local cmd = build.single_file_cmd({ compiler = "g++", source = "/x/a.cpp", output = "/cache/a" })
	eq(cmd[1], "g++")
	for _, flag in ipairs({ "-g", "-Wall", "-Wextra", "-std=c++20" }) do
		truthy(vim.tbl_contains(cmd, flag), "missing flag " .. flag)
	end
	eq(cmd[#cmd - 1], "-o")
	eq(cmd[#cmd], "/cache/a")
end)

test("C sources use C driver and C standard", function()
	local cmd = build.single_file_cmd({ compiler = "gcc", source = "/x/a.c", output = "/cache/a", ext = "c" })
	truthy(vim.tbl_contains(cmd, "-std=c17"), "missing -std=c17")
	eq(vim.tbl_contains(cmd, "-std=c++20"), false, "C source must not get -std=c++20")
end)

test("cache dir lives outside the source tree", function()
	local dir = tmpdir("cache")
	local src = dir .. "/main.cpp"
	writefile(src, { "int main() { return 0; }" })
	local cache = build.cache_dir(src)
	local std_cache = vim.fs.normalize(vim.fn.stdpath("cache"))
	eq(vim.fs.normalize(cache):sub(1, #std_cache), std_cache)
	truthy(cache:sub(1, #dir) ~= dir, "cache must not be inside the project dir")
	vim.fn.delete(cache, "rf")
end)

-- ── missing compiler / spawn failures ──────────────────────────────────────

test("missing compiler resolves to nil", function()
	eq(build.find_compiler({ "definitely-not-a-real-compiler-xyz" }), nil)
	eq(build.find_compiler_for("c") ~= nil, vim.fn.executable("gcc") == 1 or vim.fn.executable("clang") == 1)
end)

test("run_cmd reports a missing executable instead of raising", function()
	local code = "unset"
	build.run_cmd({ "/definitely/not/a/real/binary-xyz" }, {}, function(c)
		code = c
	end)
	wait_for(function()
		return code ~= "unset"
	end, 5000, "missing executable callback")
	eq(code, -1)
end)

test("run_cmd reports an invalid cwd instead of raising", function()
	local code = "unset"
	build.run_cmd({ "true" }, { cwd = "/definitely/not/a/dir-xyz" }, function(c)
		code = c
	end)
	wait_for(function()
		return code ~= "unset"
	end, 5000, "invalid cwd callback")
	eq(code, -1)
end)

-- ── operation lifecycle ────────────────────────────────────────────────────

test("build rejects overlapping build, configure, and clean operations", function()
	local root = tmpdir("lock-root")
	writefile(root .. "/CMakeLists.txt", { "project(lock CXX)" })
	writefile(root .. "/build/CMakeCache.txt", { "# cache" })
	writefile(root .. "/build/compile_commands.json", { "[]" })
	local src = root .. "/main.cpp"
	writefile(src, { "int main(){return 0;}" })

	with_run_cmd(function()
		return 1 -- leave the job pending; no callback until the test releases it
	end, function()
		local pending
		build.run_cmd = function(_, _, cb)
			pending = cb
			return 1
		end

		local build_done
		build.cmake_build(root, function(ok)
			build_done = ok
		end, { silent_success = true })
		eq(build.building, true, "build must own the operation slot")
		truthy(pending, "build job was not started")

		local configure_done, configure_ok = false, "unset"
		build.cmake_configure(root, function(ok)
			configure_ok = ok
			configure_done = true
		end, { silent_success = true })
		eq(configure_done, true, "overlapping configure must be rejected synchronously")
		eq(configure_ok, false)
		eq(build.building, true, "rejected configure must not release the build's slot")

		local second_build_ok = "unset"
		build.cmake_build(root, function(ok)
			second_build_ok = ok
		end, { silent_success = true })
		eq(second_build_ok, false, "overlapping build must be rejected")

		local clean_ok = "unset"
		build.cmake_clean(root, function(ok)
			clean_ok = ok
		end, { force = true })
		eq(clean_ok, false, "clean must be rejected during a build")
		eq(vim.fn.isdirectory(root .. "/build"), 1, "build dir must survive rejected clean")

		local single_clean_ok = "unset"
		build.clean_single(src, function(ok)
			single_clean_ok = ok
		end)
		eq(single_clean_ok, false, "single-file clean must be rejected during a build")

		pending(0, {}, {})
		wait_for(function()
			return build_done ~= nil
		end, 5000, "released build")
		eq(build_done, true)
		eq(build.building, false, "owner must release the slot on success")
	end)
end)

test("internal configure runs under the parent build lock", function()
	local root = tmpdir("lock-internal")
	writefile(root .. "/CMakeLists.txt", { "project(lock CXX)" })

	local calls = {}
	with_run_cmd(function(cmd, _, cb)
		truthy(build.building, "operation slot must stay held during internal configure")
		calls[#calls + 1] = table.concat(cmd, " ")
		cb(0, {}, {})
		return 1
	end, function()
		local done, ok = false, "unset"
		build.cmake_build(root, function(result)
			ok = result
			done = true
		end, { silent_success = true })
		wait_for(function()
			return done
		end, 5000, "internal configure + build")

		eq(ok, true)
		eq(build.building, false, "parent build must release the slot")
		eq(#calls, 2, "configure then build")
		truthy(calls[1]:find("cmake -S", 1, true), "first command must configure")
		truthy(calls[2]:find("cmake --build", 1, true), "second command must build")
	end)
end)

test("operation slot is released after configure failure and spawn error", function()
	local root = tmpdir("lock-failure")
	writefile(root .. "/CMakeLists.txt", { "project(lock CXX)" })

	with_run_cmd(function(_, _, cb)
		cb(1, {}, { "configure failed" })
		return 1
	end, function()
		local done, ok = false, "unset"
		build.cmake_configure(root, function(result)
			ok = result
			done = true
		end, { silent_success = true })
		wait_for(function()
			return done
		end, 5000, "failed configure")
		eq(ok, false)
		eq(build.building, false, "configure failure must release the slot")
	end)

	local done, ok = false, "unset"
	build.cmake_build("/definitely/not/a/real/project-root-xyz", function(result)
		ok = result
		done = true
	end, { silent_success = true })
	wait_for(function()
		return done
	end, 5000, "spawn-error build")
	cleanup_windows()
	eq(ok, false)
	eq(build.building, false, "spawn error must release the slot")
end)

test("cancelled clean releases the operation slot", function()
	local root = tmpdir("lock-clean-cancel")
	writefile(root .. "/CMakeLists.txt", { "project(lock CXX)" })
	writefile(root .. "/build/CMakeCache.txt", { "# cache" })
	writefile(root .. "/build/junk.txt", { "x" })

	if #vim.api.nvim_list_uis() ~= 0 then
		skip("cancelled clean releases the operation slot", "interactive UI would prompt")
		return
	end

	local done, ok = false, "unset"
	build.cmake_clean(root, function(result)
		ok = result
		done = true
	end)
	wait_for(function()
		return done
	end, 5000, "cancelled clean")
	eq(ok, false)
	eq(build.building, false, "cancelled clean must release the slot")
	eq(vim.fn.isdirectory(root .. "/build"), 1, "cancelled clean must not delete anything")
end)

test("single-file spawn error releases the operation slot", function()
	local dir = tmpdir("lock-single-spawn")
	local src = dir .. "/main.cpp"
	writefile(src, { "int main(){return 0;}" })

	local real_find = build.find_compiler_for
	build.find_compiler_for = function()
		return "/definitely/not/a/real/compiler-xyz"
	end
	local done, binary = false, "unset"
	build.build_single(src, function(result)
		binary = result
		done = true
	end, { silent_success = true })
	build.find_compiler_for = real_find
	wait_for(function()
		return done
	end, 5000, "single-file spawn error")
	cleanup_windows()
	eq(binary, nil)
	eq(build.building, false, "spawn error must release the slot")
end)

-- ── failed build + stale binary prevention ─────────────────────────────────

test("failed build cannot run a stale binary", function()
	if not build.find_compiler() then
		skip("failed build cannot run a stale binary", "no C++ compiler installed")
		return
	end
	local dir = tmpdir("bad")
	local src = dir .. "/broken.cpp"
	writefile(src, { "int main( { this is not valid c++" })

	-- simulate a previous successful build
	build.last = { ok = true, binary = dir .. "/old_binary", started = 0 }

	local done = false
	build.build_single(src, function()
		done = true
	end)
	wait_for(function()
		return done
	end, 30000, "failed build")
	cleanup_windows()

	eq(build.last.ok, false)
	eq(build.last.binary, nil, "must not expose a binary after a failed build")
end)

test("failed build never reaches the run path", function()
	if not build.find_compiler() then
		skip("failed build never reaches the run path", "no C++ compiler installed")
		return
	end
	local dir = tmpdir("nostale")
	local src = dir .. "/broken.cpp"
	writefile(src, { "int main( { this is not valid c++" })

	local runner = require("core.levix.runner")
	local real_exec = runner.exec_cmd
	local executed = false
	runner.exec_cmd = function()
		executed = true
	end

	cleanup_windows()
	vim.cmd("edit " .. vim.fn.fnameescape(src))
	local before = build.last
	cpp.run()
	local settled = vim.wait(30000, function()
		return not build.building and build.last ~= nil and build.last ~= before
	end, 50)
	runner.exec_cmd = real_exec
	cleanup_windows()

	truthy(settled, "run path did not settle")
	eq(executed, false, "runner must not execute after a failed build")
	eq(build.last.ok, false)
end)

test("run executes the binary produced by this build", function()
	if not build.find_compiler() then
		skip("run executes the binary produced by this build", "no C++ compiler installed")
		return
	end
	local dir = tmpdir("run-ok")
	local src = dir .. "/ok.cpp"
	writefile(src, { "int main() { return 0; }" })

	local runner = require("core.levix.runner")
	local real_exec = runner.exec_cmd
	local got
	runner.exec_cmd = function(cmd)
		got = cmd
	end

	cleanup_windows()
	vim.cmd("edit " .. vim.fn.fnameescape(src))
	cpp.run()
	local settled = vim.wait(60000, function()
		return got ~= nil or (not build.building and build.last ~= nil and not build.last.ok)
	end, 50)
	runner.exec_cmd = real_exec
	cleanup_windows()

	truthy(settled, "build+run did not settle")
	truthy(got, "runner.exec_cmd was not called")
	eq(got, vim.fn.shellescape(build.last.binary))
end)

test("C single-file run uses the C driver and exact binary", function()
	if not build.find_compiler_for("c") then
		skip("C single-file run uses the C driver and exact binary", "no C compiler installed")
		return
	end
	local dir = tmpdir("run-c")
	local src = dir .. "/ok.c"
	writefile(src, { "#include <stdio.h>", "int main(void) { return 0; }" })

	local runner = require("core.levix.runner")
	local real_exec = runner.exec_cmd
	local got
	runner.exec_cmd = function(cmd)
		got = cmd
	end

	cleanup_windows()
	vim.cmd("edit " .. vim.fn.fnameescape(src))
	cpp.run()
	local settled = vim.wait(60000, function()
		return got ~= nil or (not build.building and build.last ~= nil and not build.last.ok)
	end, 50)
	runner.exec_cmd = real_exec
	cleanup_windows()

	truthy(settled, "C build+run did not settle")
	truthy(got, "runner.exec_cmd was not called")
	eq(build.last.ok, true)
	eq(got, vim.fn.shellescape(build.last.binary))
	eq(vim.fn.fnamemodify(build.last.binary, ":t"), "ok")
end)

test("debug receives the exact single-file binary produced by the build", function()
	if not build.find_compiler() then
		skip("debug receives the exact single-file binary produced by the build", "no C++ compiler installed")
		return
	end
	local dir = tmpdir("debug-single")
	local src = dir .. "/dbg.cpp"
	writefile(src, { "int main() { return 0; }" })

	local debug = require("core.levix.cpp.debug")
	local real_launch = debug.launch
	local got_binary, got_cwd
	debug.launch = function(binary, cwd)
		got_binary = binary
		got_cwd = cwd
		return true
	end

	cleanup_windows()
	vim.cmd("edit " .. vim.fn.fnameescape(src))
	cpp.debug()
	local settled = vim.wait(60000, function()
		return got_binary ~= nil or (not build.building and build.last ~= nil and not build.last.ok)
	end, 50)
	debug.launch = real_launch
	cleanup_windows()

	truthy(settled, "build+debug did not settle")
	truthy(got_binary, "debug.launch was not called")
	eq(got_binary, build.last.binary)
	eq(got_cwd, dir)
	truthy(got_binary:find(build.cache_dir(src), 1, true) == 1, "debug must use the cache binary")
end)

-- ── executable selection / provenance ──────────────────────────────────────

test("ninja target metadata verifies unchanged and newly linked siblings", function()
	local dir = tmpdir("targets-ninja")
	local old_bin = dir .. "/sibling"
	local new_bin = dir .. "/app"
	make_executable(old_bin)
	make_executable(new_bin)
	set_mtime(old_bin, 1000)
	set_mtime(new_bin, 2000)
	writefile(dir .. "/build.ninja", {
		"rule CXX_EXECUTABLE_LINKER__app_Debug",
		"  command = c++ -o app main.o",
		"build app: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
		"build sibling: CXX_EXECUTABLE_LINKER__sibling_Debug CMakeFiles/sibling.dir/sibling.cpp.o",
		"build libfoo.so: CXX_SHARED_LIBRARY_LINKER__foo_Debug CMakeFiles/foo.dir/foo.cpp.o",
	})

	local declared = build.find_target_executables(dir)
	eq(#declared, 2, "only executable linker edges are declared")
	truthy(vim.tbl_contains(declared, vim.fs.normalize(new_bin)))
	truthy(vim.tbl_contains(declared, vim.fs.normalize(old_bin)))

	local selection = build.resolve_executables(dir, { ok = true, started = 1500 })
	eq(selection.verified, true)
	eq(selection.target_aware, true)
	eq(#selection.candidates, 2)

	local old = find_exe(selection.candidates, "sibling")
	local new = find_exe(selection.candidates, "app")
	truthy(old and new, "both targets must be offered")
	eq(old.verified, true)
	eq(new.verified, true)
	eq(old.unchanged, true, "unchanged sibling stays selectable")
	eq(new.unchanged, false, "newly linked target is marked changed")
end)

test("makefile link.txt target metadata is parsed", function()
	local dir = tmpdir("targets-make")
	local bin = dir .. "/tool"
	make_executable(bin)
	set_mtime(bin, 1000)
	writefile(dir .. "/CMakeFiles/tool.dir/link.txt", {
		'/usr/bin/c++ -g CMakeFiles/tool.dir/main.cpp.o -o "tool"',
	})
	local declared, reason = build.find_target_executables(dir)
	eq(reason, nil)
	eq(#declared, 1)
	eq(declared[1], vim.fs.normalize(bin))

	local selection = build.resolve_executables(dir, { ok = true, started = 5000 })
	eq(#selection.candidates, 1)
	eq(selection.target_aware, true)
	eq(selection.candidates[1].unchanged, true)
end)

test("failed build never offers executable candidates", function()
	local dir = tmpdir("targets-failed")
	make_executable(dir .. "/app")
	writefile(dir .. "/build.ninja", {
		"build app: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
	})

	local selection = build.resolve_executables(dir, { ok = false, started = 0 })
	eq(#selection.candidates, 0)
	eq(selection.verified, false)
	truthy(selection.reason, "failure must be explained")
end)

test("unverifiable artifacts are refused without target metadata", function()
	local dir = tmpdir("targets-unverified")
	local bin = dir .. "/leftover"
	make_executable(bin)
	set_mtime(bin, 1000)

	local selection = build.resolve_executables(dir, { ok = true, started = 2000 })
	eq(#selection.candidates, 0, "older artifact must not be auto-selected")
	eq(selection.verified, false)
	eq(selection.target_aware, false)
	truthy(selection.reason:find("cannot verify", 1, true))

	-- A file actually modified after build start is verifiable even without
	-- generator metadata (mtime is the only evidence available).
	set_mtime(bin, 3000)
	local touched = build.resolve_executables(dir, { ok = true, started = 2000 })
	eq(#touched.candidates, 1)
	eq(touched.verified, true)
	eq(touched.candidates[1].path, vim.fs.normalize(bin))
	eq(touched.target_aware, false)
end)

test("untouched non-target artifacts are excluded from selection", function()
	local dir = tmpdir("targets-mixed")
	local target = dir .. "/app"
	local leftover = dir .. "/leftover"
	make_executable(target)
	make_executable(leftover)
	set_mtime(target, 1000)
	set_mtime(leftover, 900)
	writefile(dir .. "/build.ninja", {
		"build app: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
	})

	local selection = build.resolve_executables(dir, { ok = true, started = 2000 })
	eq(#selection.candidates, 1, "only the declared target is offered")
	eq(selection.candidates[1].name, "app")
	eq(selection.skipped, 1)
end)

test("touched non-target executables are excluded when target metadata exists", function()
	local dir = tmpdir("targets-touched-helper")
	local app = dir .. "/app"
	local helper = dir .. "/gen_helper.sh"
	make_executable(app)
	make_executable(helper)
	set_mtime(app, 1000)
	set_mtime(helper, 3000)
	writefile(dir .. "/build.ninja", {
		"build app: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
	})

	local selection = build.resolve_executables(dir, { ok = true, started = 2000 })
	eq(selection.target_aware, true)
	eq(#selection.candidates, 1, "only the declared target may be offered")
	eq(selection.candidates[1].name, "app")
	eq(find_exe(selection.candidates, "gen_helper.sh"), nil, "touched helper must not be selectable")
	eq(selection.skipped, 1, "touched helper must be counted as skipped")
end)

-- ── output float geometry ──────────────────────────────────────────────────

test("output geometry always fits inside editor dimensions", function()
	local cases = {
		{ columns = 200, lines = 60, count = 100 },
		{ columns = 80, lines = 24, count = 5 },
		{ columns = 50, lines = 10, count = 100 },
		{ columns = 12, lines = 5, count = 20 },
		{ columns = 12, lines = 3, count = 20 },
		{ columns = 1, lines = 1, count = 1 },
	}
	for _, case in ipairs(cases) do
		local geo = build.output_geometry(case.columns, case.lines, case.count)
		local total_width = geo.width + geo.border
		local total_height = geo.height + geo.border
		local label = string.format("%dx%d/%d", case.columns, case.lines, case.count)
		truthy(geo.width >= 1, label .. ": width must be positive")
		truthy(geo.height >= 1, label .. ": height must be positive")
		truthy(total_width <= case.columns, label .. ": width exceeds editor")
		truthy(total_height <= case.lines, label .. ": height exceeds editor")
		truthy(geo.row >= 0 and geo.row + total_height <= case.lines, label .. ": row out of bounds")
		truthy(geo.col >= 0 and geo.col + total_width <= case.columns, label .. ": col out of bounds")
	end

	local large = build.output_geometry(200, 60, 100)
	eq(large.width, 120, "style cap must stay")
	eq(large.height, 30, "style cap must stay")
	eq(large.border, 2, "normal screens keep the rounded border")

	local tiny = build.output_geometry(12, 3, 20)
	eq(tiny.border, 0, "tiny screens fall back to borderless")
	eq(tiny.width, 12)
	eq(tiny.height, 3)
end)

test("show_output float stays within the real editor size", function()
	local columns, lines = vim.o.columns, vim.o.lines
	local win = build.show_output("Bounds", { "a", "b" })
	local cfg = vim.api.nvim_win_get_config(win)
	local border = (type(cfg.border) == "table" and #cfg.border > 0) and 2 or 0
	truthy(cfg.width + border <= columns, "float width exceeds editor")
	truthy(cfg.height + border <= lines, "float height exceeds editor")
	truthy(cfg.row >= 0 and cfg.col >= 0, "float origin must stay on screen")
	truthy(cfg.row + cfg.height + border <= lines, "float bottom exceeds editor")
	truthy(cfg.col + cfg.width + border <= columns, "float right edge exceeds editor")
	vim.api.nvim_win_close(win, true)

	-- 12x3 is the smallest headless editor Neovim accepts; exercise the
	-- borderless fallback with a real window as well.
	vim.o.columns, vim.o.lines = 12, 3
	local tiny_win = build.show_output("Tiny", { "one", "two" })
	local tiny = vim.api.nvim_win_get_config(tiny_win)
	local tiny_border = (type(tiny.border) == "table" and #tiny.border > 0) and 2 or 0
	truthy(tiny.width + tiny_border <= 12, "tiny float width exceeds editor")
	truthy(tiny.height + tiny_border <= 3, "tiny float height exceeds editor")
	eq(tiny_border, 0, "tiny editor must use the borderless fallback")
	vim.api.nvim_win_close(tiny_win, true)
	vim.o.columns, vim.o.lines = columns, lines
end)

-- ── diagnostics / quickfix ─────────────────────────────────────────────────

test("diagnostics parse into quickfix items", function()
	local items = build.parse_diagnostics({
		"/p/src/a.cpp:3:5: error: boom",
		"/p/src/a.cpp:7: warning: meh",
		"/p/src/a.cpp:3:5: note: hint",
		"not a diagnostic",
	})
	eq(#items, 3)
	eq(items[1].filename, "/p/src/a.cpp")
	eq(items[1].lnum, 3)
	eq(items[1].col, 5)
	eq(items[1].type, "E")
	eq(items[2].type, "W")
	eq(items[3].type, "N")
end)

test("diagnostics resolve relative filenames against the build cwd", function()
	local dir = tmpdir("diag")
	writefile(dir .. "/main.cpp", { "int main(){}" })
	local items = build.parse_diagnostics({ "main.cpp:1:1: error: nope" }, dir)
	eq(items[1].filename, dir .. "/main.cpp")
end)

test("linker diagnostics without severity become deduplicated errors", function()
	local dir = tmpdir("diag-link")
	writefile(dir .. "/main.cpp", { "int main(){}" })
	local line = "main.cpp:2:(.text+0x5): undefined reference to `missing()'"
	local items = build.parse_diagnostics({ line, line }, dir)
	eq(#items, 1, "repeated linker diagnostics must be deduplicated")
	eq(items[1].type, "E")
	eq(items[1].filename, dir .. "/main.cpp")
	eq(items[1].lnum, 2)
	eq(items[1].col, 1)
	truthy(items[1].text:find("undefined reference", 1, true))
end)

test("real failing link reports an undefined-reference error", function()
	if vim.fn.executable("cmake") == 0 then
		skip("real failing link reports an undefined-reference error", "cmake not installed")
		return
	end
	if not build.find_compiler() then
		skip("real failing link reports an undefined-reference error", "no C++ compiler installed")
		return
	end

	local dir = tmpdir("link-fail")
	writefile(dir .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_link_fail CXX)",
		"add_executable(app main.cpp)",
	})
	writefile(dir .. "/main.cpp", {
		"int missing_function();",
		"int main() { return missing_function(); }",
	})

	local real_set_quickfix = build.set_quickfix
	local captured
	build.set_quickfix = function(items)
		captured = items
		return #items
	end
	local started, start_err = pcall(build.cmake_build, dir, function() end, { silent_success = true })
	if not started then
		build.set_quickfix = real_set_quickfix
		build.building = false
		error(start_err, 0)
	end
	local waited, wait_err = pcall(wait_for, function()
		return not build.building and build.last and build.last.ok == false
	end, 120000, "failing link build")
	build.set_quickfix = real_set_quickfix
	if not waited then
		build.building = false
		error(wait_err, 0)
	end
	cleanup_windows()

	truthy(captured, "set_quickfix must receive the link diagnostics")
	local found
	for _, item in ipairs(captured) do
		if
			item.type == "E"
			and item.filename:match("main%.cpp$")
			and item.text:find("undefined reference", 1, true)
		then
			found = item
			break
		end
	end
	truthy(found, "real linker error must be captured as a type E quickfix item")
	truthy(found.lnum and found.lnum >= 1, "linker error must carry a line number")
end)

test("set_quickfix clears previous errors on success", function()
	build.set_quickfix({ { filename = "a.cpp", lnum = 1, col = 1, text = "x", type = "E" } })
	eq(#vim.fn.getqflist(), 1)
	build.set_quickfix({})
	eq(#vim.fn.getqflist(), 0)
end)

-- ── ambiguous CMake executables / discovery ────────────────────────────────

test("multiple executables are reported, never guessed", function()
	local dir = tmpdir("cmake-build")
	make_executable(dir .. "/tool_a")
	make_executable(dir .. "/tool_b")
	writefile(dir .. "/CMakeCache.txt", { "# cache" })

	eq(#build.find_executables(dir), 2, "both executables must be reported for selection")
end)

test("single executable resolves cleanly", function()
	local dir = tmpdir("cmake-one")
	make_executable(dir .. "/app")
	eq(#build.find_executables(dir), 1)
end)

test("executable discovery ignores libraries and fetched deps", function()
	local dir = tmpdir("exe-filter")
	make_executable(dir .. "/app")
	make_executable(dir .. "/libfoo.so.1")
	make_executable(dir .. "/_deps/googletest-build/test")
	writefile(dir .. "/libbar.a", { "" })
	writefile(dir .. "/main.o", { "" })
	writefile(dir .. "/build.ninja", {
		"build app: CXX_EXECUTABLE_LINKER__app_Debug CMakeFiles/app.dir/main.cpp.o",
		"build _deps/googletest-build/test: CXX_EXECUTABLE_LINKER__test_Debug _deps/test.o",
	})
	local exes = build.find_executables(dir)
	eq(#exes, 1, "only the real target should be reported")
	eq(exes[1].name, "app")

	local selection = build.resolve_executables(dir, { ok = true, started = 0 })
	eq(#selection.candidates, 1, "fetched dependency executables must not be offered")
	eq(selection.candidates[1].name, "app")
end)

-- ── safe clean ─────────────────────────────────────────────────────────────

test("clean only targets <root>/build", function()
	local root = tmpdir("clean")
	writefile(root .. "/CMakeLists.txt", { "project(x CXX)" })
	truthy(build.validate_clean_dir(root, root .. "/build"))
	eq(build.validate_clean_dir(root, root .. "/buildx"), false)
	eq(build.validate_clean_dir(root, root), false)
	eq(build.validate_clean_dir(root, "/"), false)
	eq(build.validate_clean_dir(nil, root .. "/build"), false)

	truthy(build.validate_clean_root(root))
	local ok_root = build.validate_clean_root("/")
	eq(ok_root, false)
	eq(build.validate_clean_root(vim.fn.expand("~")), false)
	eq(build.validate_clean_root(root:gsub("/[^/]+$", "")), false, "parent without CMakeLists must be refused")
end)

test("cmake clean removes only <root>/build", function()
	local root = tmpdir("clean-root")
	writefile(root .. "/CMakeLists.txt", { "project(x CXX)" })
	writefile(root .. "/build/CMakeCache.txt", { "# cache" })
	writefile(root .. "/build/junk.txt", { "x" })
	writefile(root .. "/keep.txt", { "keep" })

	local done, ok = false, "unset"
	build.cmake_clean(root, function(result)
		ok = result
		done = true
	end, { force = true })
	wait_for(function()
		return done
	end, 5000, "cmake clean")

	eq(ok, true)
	eq(vim.fn.isdirectory(root .. "/build"), 0, "build dir must be removed")
	eq(vim.fn.filereadable(root .. "/keep.txt"), 1, "sibling files must survive")
	eq(build.building, false, "clean must release the operation slot")
end)

test("cmake clean requires CMakeCache.txt and releases the lock", function()
	local root = tmpdir("clean-no-cache")
	writefile(root .. "/CMakeLists.txt", { "project(x CXX)" })
	writefile(root .. "/build/junk.txt", { "x" })

	local done, ok = false, "unset"
	build.cmake_clean(root, function(result)
		ok = result
		done = true
	end, { force = true })
	wait_for(function()
		return done
	end, 5000, "clean without cache")

	eq(ok, false, "clean must refuse a build dir without CMakeCache.txt")
	eq(vim.fn.isdirectory(root .. "/build"), 1, "unvalidated build dir must be preserved")
	eq(build.building, false, "refused clean must release the operation slot")

	-- The next operation must acquire the slot and clean the now-validated dir.
	writefile(root .. "/build/CMakeCache.txt", { "# cache" })
	done, ok = false, "unset"
	build.cmake_clean(root, function(result)
		ok = result
		done = true
	end, { force = true })
	wait_for(function()
		return done
	end, 5000, "clean with cache")

	eq(ok, true)
	eq(vim.fn.isdirectory(root .. "/build"), 0, "validated build dir must be removed")
	eq(build.building, false, "successful clean must release the operation slot")

	-- A no-op clean still acquires the released slot.
	done, ok = false, "unset"
	build.cmake_clean(root, function(result)
		ok = result
		done = true
	end, { force = true })
	wait_for(function()
		return done
	end, 5000, "no-op clean")

	eq(ok, true, "a following clean must not report already running")
	eq(build.building, false)
end)

test("cmake clean refuses roots without CMakeLists.txt", function()
	local root = tmpdir("clean-bogus")
	writefile(root .. "/build/junk.txt", { "x" })

	local done, ok = false, "unset"
	build.cmake_clean(root, function(result)
		ok = result
		done = true
	end, { force = true })
	wait_for(function()
		return done
	end, 5000, "refused clean")

	eq(ok, false)
	eq(vim.fn.isdirectory(root .. "/build"), 1, "build dir must be preserved")
end)

test("clean_single removes only the cache dir", function()
	local dir = tmpdir("clean-single")
	local src = dir .. "/main.cpp"
	writefile(src, { "int main(){}" })
	local cache = build.cache_dir(src)
	writefile(cache .. "/binary", { "x" })

	local done, ok = false, "unset"
	build.clean_single(src, function(result)
		ok = result
		done = true
	end)
	wait_for(function()
		return done
	end, 5000, "clean_single")

	eq(ok, true)
	eq(vim.fn.isdirectory(cache), 0)
	eq(vim.fn.filereadable(src), 1, "source must survive")
	eq(build.building, false, "clean_single must release the operation slot")
end)

-- ── clangd ─────────────────────────────────────────────────────────────────

test("clangd cmd carries background-index and query-driver", function()
	if clangd.resolve_executable() == nil then
		skip("clangd cmd carries background-index and query-driver", "clangd not installed")
		return
	end
	local cmd = clangd.build_cmd(nil)
	truthy(cmd, "build_cmd returned nil with clangd present")
	truthy(vim.tbl_contains(cmd, "--background-index"))
	local has_driver = false
	for _, arg in ipairs(cmd) do
		if arg:match("^%-%-query%-driver=") then
			has_driver = true
		end
	end
	truthy(has_driver, "missing --query-driver")
end)

test("clangd uses the compile DB in the project build dir", function()
	local root = tmpdir("clangd-db")
	writefile(root .. "/build/compile_commands.json", { "[]" })
	eq(clangd.compile_commands_dir(root), vim.fs.normalize(root .. "/build"))
	eq(clangd.compile_commands_dir(nil), nil)
	eq(clangd.compile_commands_dir(root .. "/nope"), nil)
end)

-- ── CMake integration ──────────────────────────────────────────────────────

test("cmake configure + build + executable discovery", function()
	if vim.fn.executable("cmake") == 0 then
		skip("cmake configure + build + executable discovery", "cmake not installed")
		return
	end
	if not build.find_compiler() then
		skip("cmake configure + build + executable discovery", "no C++ compiler installed")
		return
	end
	local dir = tmpdir("cmake-it")
	writefile(dir .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_test CXX)",
		"add_executable(hello main.cpp)",
	})
	writefile(dir .. "/main.cpp", { "int main() { return 0; }" })

	local done, ok = false, "unset"
	build.cmake_build(dir, function(result)
		ok = result
		done = true
	end)
	wait_for(function()
		return done
	end, 120000, "cmake build")
	cleanup_windows()

	eq(ok, true, "cmake build should succeed")
	eq(build.last.ok, true)
	eq(build.building, false, "build guard must be released")

	local exes = build.find_executables(dir .. "/build")
	eq(#exes, 1, "exactly one executable expected")
	eq(exes[1].name, "hello")
	truthy(vim.fn.filereadable(dir .. "/build/compile_commands.json") == 1, "compile_commands.json missing")

	local selection = build.resolve_executables(dir .. "/build", build.last)
	eq(#selection.candidates, 1, "one verified executable expected")
	eq(selection.candidates[1].name, "hello")
	eq(selection.candidates[1].verified, true)
	eq(selection.target_aware, true, "CMake generator metadata must be used")
end)

test("cmake multi-target keeps an unchanged sibling and debugs the exact target", function()
	if vim.fn.executable("cmake") == 0 then
		skip("cmake multi-target keeps an unchanged sibling and debugs the exact target", "cmake not installed")
		return
	end
	if not build.find_compiler() then
		skip("cmake multi-target keeps an unchanged sibling and debugs the exact target", "no C++ compiler installed")
		return
	end
	local dir = tmpdir("cmake-multi")
	writefile(dir .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_multi CXX)",
		"add_executable(alpha alpha.cpp)",
		"add_executable(beta beta.cpp)",
	})
	local alpha_src = dir .. "/alpha.cpp"
	local beta_src = dir .. "/beta.cpp"
	writefile(alpha_src, { "int main() { return 0; }" })
	writefile(beta_src, { "int main() { return 0; }" })

	local function cmake_build()
		local done, ok = false, "unset"
		build.cmake_build(dir, function(result)
			ok = result
			done = true
		end, { silent_success = true })
		wait_for(function()
			return done
		end, 120000, "multi-target cmake build")
		eq(ok, true, "cmake build should succeed")
		eq(build.building, false, "build guard must be released")
	end

	cmake_build()
	local build_dir = dir .. "/build"
	local beta_bin = build_dir .. "/beta"
	truthy(vim.fn.executable(beta_bin) == 1, "beta target missing")

	-- Relink alpha only; beta must remain an older but still valid target.
	writefile(alpha_src, { "int main() { return 1; }" })
	cmake_build()

	local selection = build.resolve_executables(build_dir, build.last)
	eq(selection.target_aware, true)
	eq(#selection.candidates, 2, "both declared targets must remain selectable")
	local alpha = find_exe(selection.candidates, "alpha")
	local beta = find_exe(selection.candidates, "beta")
	truthy(alpha and beta, "both targets must be offered")
	eq(alpha.verified, true)
	eq(beta.verified, true)
	eq(beta.unchanged, true, "unchanged sibling must stay valid")
	eq(alpha.unchanged, false, "relinked target must be marked changed")

	local debug = require("core.levix.cpp.debug")
	local real_launch = debug.launch
	local real_select = vim.ui.select
	local got_binary, got_cwd
	debug.launch = function(binary, cwd)
		got_binary = binary
		got_cwd = cwd
		return true
	end
	vim.ui.select = function(items, _, on_choice)
		for _, item in ipairs(items) do
			if item.name == "alpha" then
				on_choice(item)
				return
			end
		end
		on_choice(nil)
	end

	cleanup_windows()
	vim.cmd("edit " .. vim.fn.fnameescape(alpha_src))
	cpp.debug()
	local settled = vim.wait(120000, function()
		return got_binary ~= nil or (not build.building and build.last ~= nil and not build.last.ok)
	end, 50)
	debug.launch = real_launch
	vim.ui.select = real_select
	cleanup_windows()

	truthy(settled, "build+debug did not settle")
	truthy(got_binary, "debug.launch was not called")
	eq(got_binary, vim.fs.normalize(alpha.path), "debugger must receive the picked target")
	eq(got_cwd, dir)
	eq(vim.fn.fnamemodify(got_binary, ":t"), "alpha")
end)

-- ── CMake generator target paths ───────────────────────────────────────────

local function cmake_subdirectory_project(name)
	local dir = tmpdir(name)
	writefile(dir .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_subdir CXX)",
		"add_executable(top main.cpp)",
		"add_subdirectory(src)",
	})
	writefile(dir .. "/main.cpp", { "int main() { return 0; }" })
	writefile(dir .. "/src/CMakeLists.txt", { "add_executable(sub sub.cpp)" })
	writefile(dir .. "/src/sub.cpp", { "int main() { return 0; }" })
	return dir
end

local function cmake_configure_generator(generator, dir)
	local output = vim.fn.system({
		"cmake",
		"-S",
		dir,
		"-B",
		dir .. "/build",
		"-G",
		generator,
		"-DCMAKE_BUILD_TYPE=Debug",
		"-DCMAKE_EXPORT_COMPILE_COMMANDS=ON",
	})
	eq(vim.v.shell_error, 0, "cmake configure failed: " .. tostring(output))
end

local function build_configured_cmake(dir, label)
	local done, ok = false, "unset"
	build.cmake_build(dir, function(result)
		ok = result
		done = true
	end, { silent_success = true })
	wait_for(function()
		return done
	end, 120000, label)
	cleanup_windows()
	eq(ok, true, label .. " should succeed")
	eq(build.building, false, "build guard must be released")
end

test("makefile subdirectory target resolves against its own binary dir", function()
	local name = "makefile subdirectory target resolves against its own binary dir"
	if vim.fn.executable("cmake") == 0 then
		skip(name, "cmake not installed")
		return
	end
	if vim.fn.executable("make") == 0 then
		skip(name, "make not installed")
		return
	end
	if not build.find_compiler() then
		skip(name, "no C++ compiler installed")
		return
	end

	local dir = cmake_subdirectory_project("cmake-make-sub")
	cmake_configure_generator("Unix Makefiles", dir)
	build_configured_cmake(dir, "makefile subdirectory build")

	local build_dir = dir .. "/build"
	local sub = build_dir .. "/src/sub"
	truthy(vim.fn.executable(build_dir .. "/top") == 1, "top target missing")
	truthy(vim.fn.executable(sub) == 1, "subdirectory target missing at " .. sub)

	local declared = build.find_target_executables(build_dir)
	truthy(vim.tbl_contains(declared, vim.fs.normalize(sub)), "link.txt must declare " .. sub)
	eq(
		vim.tbl_contains(declared, vim.fs.normalize(build_dir .. "/sub")),
		false,
		"link.txt must not declare the nonexistent build-root path"
	)

	set_mtime(sub, 1000)
	local selection = build.resolve_executables(build_dir, build.last)
	eq(selection.target_aware, true)
	local sub_exe = find_exe(selection.candidates, "sub")
	truthy(sub_exe, "unchanged subdirectory target must remain selectable")
	eq(sub_exe.path, vim.fs.normalize(sub))
	eq(sub_exe.unchanged, true, "subdirectory target must be marked unchanged")
end)

test("ninja subdirectory target stays relative to the build root", function()
	local name = "ninja subdirectory target stays relative to the build root"
	if vim.fn.executable("cmake") == 0 then
		skip(name, "cmake not installed")
		return
	end
	if vim.fn.executable("ninja") == 0 then
		skip(name, "ninja not installed")
		return
	end
	if not build.find_compiler() then
		skip(name, "no C++ compiler installed")
		return
	end

	local dir = cmake_subdirectory_project("cmake-ninja-sub")
	cmake_configure_generator("Ninja", dir)
	build_configured_cmake(dir, "ninja subdirectory build")

	local build_dir = dir .. "/build"
	local sub = build_dir .. "/src/sub"
	truthy(vim.fn.executable(sub) == 1, "subdirectory target missing at " .. sub)

	local declared = build.find_target_executables(build_dir)
	truthy(vim.tbl_contains(declared, vim.fs.normalize(sub)), "Ninja must declare " .. sub)
	eq(
		vim.tbl_contains(declared, vim.fs.normalize(build_dir .. "/sub")),
		false,
		"Ninja must not declare the nonexistent build-root path"
	)

	set_mtime(sub, 1000)
	local selection = build.resolve_executables(build_dir, build.last)
	eq(selection.target_aware, true)
	local sub_exe = find_exe(selection.candidates, "sub")
	truthy(sub_exe, "unchanged subdirectory target must remain selectable")
	eq(sub_exe.path, vim.fs.normalize(sub))
	eq(sub_exe.unchanged, true, "subdirectory target must be marked unchanged")
end)

test("makefile runtime output dir resolves top-level and subdirectory targets", function()
	local name = "makefile runtime output dir resolves top-level and subdirectory targets"
	if vim.fn.executable("cmake") == 0 then
		skip(name, "cmake not installed")
		return
	end
	if vim.fn.executable("make") == 0 then
		skip(name, "make not installed")
		return
	end
	if not build.find_compiler() then
		skip(name, "no C++ compiler installed")
		return
	end

	local dir = tmpdir("cmake-make-runtime-out")
	writefile(dir .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_runtime_out CXX)",
		"set(CMAKE_RUNTIME_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/bin)",
		"add_executable(top main.cpp)",
		"add_subdirectory(src)",
	})
	writefile(dir .. "/main.cpp", { "int main() { return 0; }" })
	writefile(dir .. "/src/CMakeLists.txt", { "add_executable(sub sub.cpp)" })
	writefile(dir .. "/src/sub.cpp", { "int main() { return 0; }" })

	cmake_configure_generator("Unix Makefiles", dir)
	build_configured_cmake(dir, "makefile runtime-output build")

	local build_dir = dir .. "/build"
	local top = vim.fs.normalize(build_dir .. "/bin/top")
	local sub = vim.fs.normalize(build_dir .. "/bin/sub")
	truthy(vim.fn.executable(top) == 1, "top target missing at " .. top)
	truthy(vim.fn.executable(sub) == 1, "subdirectory target missing at " .. sub)

	local declared = build.find_target_executables(build_dir)
	eq(#declared, 2, "exactly the two runtime-output targets must be declared")
	truthy(vim.tbl_contains(declared, top), "declared targets must contain " .. top)
	truthy(vim.tbl_contains(declared, sub), "declared targets must contain " .. sub)
	truthy(
		not vim.tbl_contains(declared, vim.fs.normalize(dir .. "/bin/sub")),
		"must not resolve outside the build dir"
	)
	for _, path in ipairs(declared) do
		eq(path:find("..", 1, true), nil, "declared paths must be normalized (no ..): " .. path)
	end

	-- No-op rebuild: both binaries predate this build and stay selectable.
	build_configured_cmake(dir, "makefile runtime-output no-op rebuild")
	local selection = build.resolve_executables(build_dir, build.last)
	eq(selection.target_aware, true)
	eq(selection.verified, true)
	eq(#selection.candidates, 2, "both unchanged runtime-output targets must be offered")
	local top_exe = find_exe(selection.candidates, "top")
	local sub_exe = find_exe(selection.candidates, "sub")
	truthy(top_exe and sub_exe, "top and sub must both be offered")
	eq(top_exe.path, top)
	eq(sub_exe.path, sub)
	eq(top_exe.unchanged, true, "top must be marked unchanged")
	eq(sub_exe.unchanged, true, "sub must be marked unchanged")
end)

local function cmake_nested_project(name, depth)
	local dir = tmpdir(name)
	writefile(dir .. "/CMakeLists.txt", {
		"cmake_minimum_required(VERSION 3.16)",
		"project(levix_nested CXX)",
		"add_executable(top main.cpp)",
		"add_subdirectory(level1)",
	})
	writefile(dir .. "/main.cpp", { "int main() { return 0; }" })

	local levels = {}
	for level = 1, depth do
		levels[#levels + 1] = "level" .. level
		local subdir = dir .. "/" .. table.concat(levels, "/")
		if level == depth then
			writefile(subdir .. "/CMakeLists.txt", { "add_executable(deep deep.cpp)" })
			writefile(subdir .. "/deep.cpp", { "int main() { return 0; }" })
		else
			writefile(subdir .. "/CMakeLists.txt", { "add_subdirectory(level" .. (level + 1) .. ")" })
		end
	end

	return {
		root = dir,
		top = vim.fs.normalize(dir .. "/build/top"),
		deep = vim.fs.normalize(dir .. "/build/" .. table.concat(levels, "/") .. "/deep"),
	}
end

test("nested CMake targets resolve at levels 2, 4 and 6 for both generators", function()
	local name = "nested CMake targets resolve at levels 2, 4 and 6 for both generators"
	for _, tool in ipairs({ "cmake", "ninja", "make" }) do
		if vim.fn.executable(tool) == 0 then
			skip(name, tool .. " not installed")
			return
		end
	end
	if not build.find_compiler() then
		skip(name, "no C++ compiler installed")
		return
	end

	for _, generator in ipairs({ "Ninja", "Unix Makefiles" }) do
		for _, depth in ipairs({ 2, 4, 6 }) do
			local label = string.format("%s depth %d", generator, depth)
			local project = cmake_nested_project("cmake-nested-" .. depth, depth)
			cmake_configure_generator(generator, project.root)
			build_configured_cmake(project.root, label .. " first build")

			local build_dir = project.root .. "/build"
			truthy(vim.fn.executable(project.top) == 1, label .. ": top target missing at " .. project.top)
			truthy(vim.fn.executable(project.deep) == 1, label .. ": deep target missing at " .. project.deep)

			local declared = build.find_target_executables(build_dir)
			truthy(vim.tbl_contains(declared, project.top), label .. ": top target not declared")
			truthy(vim.tbl_contains(declared, project.deep), label .. ": deep target not declared")

			local selection = build.resolve_executables(build_dir, build.last)
			eq(selection.target_aware, true, label)
			eq(#selection.candidates, 2, label .. ": both targets must be offered")
			local top = find_exe(selection.candidates, "top")
			local deep = find_exe(selection.candidates, "deep")
			truthy(top and deep, label .. ": top and deep must both be selectable")
			eq(top.path, project.top)
			eq(deep.path, project.deep)

			-- No-op rebuild: both binaries predate the build and stay selectable.
			build_configured_cmake(project.root, label .. " no-op rebuild")
			selection = build.resolve_executables(build_dir, build.last)
			eq(selection.target_aware, true, label .. " (no-op)")
			eq(#selection.candidates, 2, label .. ": both targets must survive a no-op rebuild")
			top = find_exe(selection.candidates, "top")
			deep = find_exe(selection.candidates, "deep")
			truthy(top and deep, label .. ": top and deep must both survive a no-op rebuild")
			eq(top.unchanged, true, label .. ": top must be marked unchanged")
			eq(deep.unchanged, true, label .. ": deep must be marked unchanged")
		end
	end
end)

-- ── summary ────────────────────────────────────────────────────────────────

cleanup_windows()
for _, dir in ipairs(temp_dirs) do
	vim.fn.delete(dir, "rf")
end

-- Harness accounting: every registered test must have exactly one outcome.
local accounted = T.passed + T.failed + T.skipped
if accounted ~= T.total then
	T.failures[#T.failures + 1] = string.format(
		"harness accounting: %d outcomes for %d registered tests (duplicate names or double-counted skips)",
		accounted,
		T.total
	)
	T.failed = T.failed + 1
end

print("")
print(string.format("LeVIX C++ tests: %d passed, %d failed, %d skipped", T.passed, T.failed, T.skipped))
for _, f in ipairs(T.failures) do
	print("  - " .. f)
end
vim.notify = real_notify
os.exit(T.failed == 0 and 0 or 1)
