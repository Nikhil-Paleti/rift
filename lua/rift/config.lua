local M = {}

---@class rift.Config
M.defaults = {
  -- Which tool to use when a repo has both .jj and .git: "auto" prefers jj.
  vcs = "auto", -- "auto" | "git" | "jj"
  -- "auto" uses the snacks.nvim picker when installed, else vim.ui.select.
  picker = "auto", -- "auto" | "snacks" | "select"
  panel = {
    position = "left", -- "left" | "right"
    width = 38,
    tree = true, -- false shows a flat list of paths
    compact_dirs = true, -- fold single-child folders into one row ("lua/rift")
  },
  -- Diff branch comparisons from the merge base, so you only see your own
  -- changes. Toggle per view with `m`.
  merge_base = true,
  git = {
    untracked = true, -- show untracked files when the right side is the working tree
  },
  -- Where the cursor goes when a file is selected in the panel: "panel" | "diff".
  focus = "panel",
  log_limit = 300, -- commits listed in the commit pickers
  history_limit = 500, -- commits listed in file history
  max_file_size = 4 * 1024 * 1024, -- bigger files show a placeholder instead of content
  icons = {
    -- nil: use mini.icons / nvim-web-devicons when installed
    files = nil,
    folder_open = nil,
    folder_closed = nil,
  },
  -- Keymaps: key -> action name, or false to disable a default.
  keymaps = {
    panel = {
      ["<CR>"] = "select",
      ["o"] = "select",
      ["l"] = "select",
      ["<2-LeftMouse>"] = "select",
      ["h"] = "collapse",
      ["zM"] = "collapse_all",
      ["zR"] = "expand_all",
      ["<Tab>"] = "next_file",
      ["<S-Tab>"] = "prev_file",
      ["]r"] = "next_commit",
      ["[r"] = "prev_commit",
      ["<BS>"] = "back",
      ["p"] = "pick",
      ["m"] = "toggle_merge_base",
      ["i"] = "toggle_tree",
      ["H"] = "history",
      ["O"] = "open_commit",
      ["R"] = "refresh",
      ["gf"] = "goto_file",
      ["y"] = "copy_path",
      ["q"] = "close",
      ["?"] = "help",
    },
    diff = {
      ["<Tab>"] = "next_file",
      ["<S-Tab>"] = "prev_file",
      ["]r"] = "next_commit",
      ["[r"] = "prev_commit",
      ["<leader>e"] = "focus_panel",
      ["<leader>b"] = "toggle_panel",
      ["<leader>p"] = "pick",
      ["g?"] = "help",
    },
    -- Only on read-only revision buffers (never on your real files).
    scratch = {
      ["q"] = "close",
    },
  },
}

---@type rift.Config
M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

return M
