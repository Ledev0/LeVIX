-- Oil as a persistent left sidebar: <leader>o toggles it, <CR> opens the
-- selected file in the editor window while keeping the explorer visible.
local function open_in_editor(oil_win)
	return function(buf)
		local target = vim.fn.win_getid(vim.fn.winnr("#"))
		if target == 0 or target == oil_win or not vim.api.nvim_win_is_valid(target) then
			vim.cmd("vsplit")
			target = vim.api.nvim_get_current_win()
		end
		vim.api.nvim_win_set_buf(target, buf)
		vim.api.nvim_set_current_win(target)
	end
end

return {
	"stevearc/oil.nvim",
	event = "VeryLazy",
	dependencies = { "nvim-tree/nvim-web-devicons" },
	config = function()
		require("oil").setup({
			default_file_explorer = true,
			columns = {
				"icon",
			},
			view_options = {
				show_hidden = true,
			},
			keymaps = {
				["<CR>"] = {
					callback = function()
						local oil = require("oil")
						local entry = oil.get_cursor_entry()
						if not entry then
							return
						end
						if entry.type == "directory" then
							oil.select()
							return
						end
						oil.select({ handle_buffer_callback = open_in_editor(vim.api.nvim_get_current_win()) })
					end,
					desc = "Open file in the editor",
				},
				["<C-v>"] = { "actions.select", opts = { vertical = true }, desc = "Open in vertical split" },
				["<C-s>"] = { "actions.select", opts = { horizontal = true }, desc = "Open in horizontal split" },
			},
		})
	end,
}
