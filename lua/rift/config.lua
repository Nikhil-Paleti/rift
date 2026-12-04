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
  -- How far back logs, pickers, file history and commit stepping look.
  -- "branch": only the current branch since its merge base with trunk
  -- (jj: trunk()..@), which stays fast in a huge monorepo. "all": the whole
  -- history, up to log_limit. `W` widens a single view either way.
  scope = "branch", -- "branch" | "all"
  scope_fallback = 50, -- commits shown when there is no trunk to scope to
  log_limit = 300, -- most commits listed when widened to all history
  history_limit = 500, -- most commits in a widened file history
  max_file_size = 4 * 1024 * 1024, -- bigger files show a placeholder instead of content
  -- PR review (:RiftPR) and issues (:RiftIssues) through the GitHub CLI. The
  -- host comes from the repo's remote, so GitHub Enterprise repos use their own server.
  pr = {
    gh = "gh", -- the gh executable
    remote = nil, -- git remote to fetch PR commits from (default: the one gh's repo points at)
    limit = 50, -- most PRs or issues one list or search asks GitHub for (up to 100)
  },
  icons = {
    -- nil: use mini.icons / nvim-web-devicons when installed
    files = nil,
    folder_open = nil,
    folder_closed = nil,
  },
  -- Keymaps: key -> action name, or false to disable a default.
  keymaps = {
    panel = {
      ["!"] = "output", -- show or hide what rift ran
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
      ["W"] = "widen",
      ["1"] = "status",
      ["2"] = "log",
      ["3"] = "branches",
      ["4"] = "shelf",
      ["R"] = "refresh",
      ["gf"] = "goto_file",
      ["y"] = "copy_path",
      ["<leader>b"] = "toggle_panel",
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
      ["<leader>!"] = "output", -- these are your files, so Vim's ! filter stays
      ["?"] = "help", -- over Vim's backward search, only while rift is open
    },
    -- The status view (:Rift): these win over the panel keys there.
    status = {
      ["s"] = "stage", -- git: stage · jj: squash into @-
      ["u"] = "unstage", -- git: unstage · jj: undo
      ["x"] = "discard",
      ["S"] = "stage_all", -- git: stage all · jj: split into a new change
      ["U"] = "unstage_all",
      ["m"] = "move", -- jj: move into another change
      ["t"] = "mark", -- mark files; s / S / m / x then act on every marked one
      ["T"] = "unmark_all",
      ["c"] = "commit",
      ["a"] = "amend",
      ["d"] = "describe", -- jj: describe @ · git: reword HEAD
      ["n"] = "new",
      ["C"] = "finish",
      ["A"] = "abort",
      ["z"] = "stash", -- git: stash everything, untracked files too
      ["P"] = "push", -- push menu, with fetch and pull
      ["F"] = "fetch", -- fetch and pull menu
      -- Conflicts work from the panel too, on the conflict the result pane is on.
      ["co"] = "ours",
      ["ct"] = "theirs",
      ["cb"] = "both",
      ["c0"] = "none",
      ["]x"] = "next_conflict",
      ["[x"] = "prev_conflict",
      ["gr"] = "mark_resolved",
    },
    -- In the diff windows of the status view: "<mode> <lhs>". x = visual.
    status_diff = {
      ["x s"] = "stage",
      ["x u"] = "unstage",
      ["x x"] = "discard",
      ["x S"] = "split",
      ["x m"] = "move",
      ["n <leader>s"] = "stage",
      ["n <leader>u"] = "unstage",
      ["n <leader>x"] = "discard",
    },
    -- On a conflicted file in the status view (the result pane, your file).
    -- Outside a conflict these keys do what Vim does.
    conflict = {
      ["co"] = "ours",
      ["ct"] = "theirs",
      ["cb"] = "both",
      ["c0"] = "none",
      ["]x"] = "next_conflict",
      ["[x"] = "prev_conflict",
      ["gr"] = "mark_resolved",
    },
    -- The commit graph (:RiftLog).
    log = {
      ["!"] = "output",
      ["<CR>"] = "open",
      ["o"] = "open",
      ["<2-LeftMouse>"] = "open",
      ["1"] = "status",
      ["3"] = "branches",
      ["4"] = "shelf",
      ["F"] = "fetch",
      ["X"] = "resolve", -- jj: start a change on a conflicted commit to fix it
      ["e"] = "edit",
      ["d"] = "describe", -- reword (git) · describe (jj)
      ["w"] = "describe", -- the same, for reword habits; r stays rebase
      ["s"] = "squash",
      ["x"] = "drop",
      ["r"] = "rebase",
      ["c"] = "cherry_pick", -- git: onto HEAD · jj: jj duplicate under @
      ["S"] = "split",
      ["P"] = "plan",
      ["b"] = "bookmark",
      ["n"] = "new",
      ["N"] = "insert", -- jj: jj new --insert-after
      ["p"] = "pick_into", -- jj: jj duplicate <hash / bookmark> --insert-after this one
      ["C"] = "finish",
      ["A"] = "abort",
      ["u"] = "undo",
      ["."] = "menu",
      ["W"] = "widen",
      ["/"] = "revs",
      ["y"] = "copy",
      ["J"] = "next",
      ["K"] = "prev",
      ["R"] = "refresh",
      ["q"] = "close",
      ["?"] = "help",
    },
    -- The branches view (3 from any view, or :RiftBranches).
    branches = {
      ["<CR>"] = "checkout", -- git: switch · jj: new change on top
      ["<2-LeftMouse>"] = "checkout",
      ["e"] = "edit",
      ["n"] = "new",
      ["R"] = "rename",
      ["D"] = "delete",
      ["t"] = "track",
      ["P"] = "push",
      ["f"] = "fetch_one", -- just this branch (a local one: its remote branch)
      ["F"] = "fetch",
      ["d"] = "diff",
      ["c"] = "pick_from", -- the branch's commits you don't have, in the graph: c picks
      ["y"] = "copy",
      ["u"] = "undo",
      ["W"] = "widen", -- show all remote branches, or just yours again
      ["/"] = "search",
      ["<Esc>"] = "clear",
      ["<Tab>"] = "toggle",
      ["za"] = "toggle",
      ["O"] = "output",
      ["1"] = "status",
      ["2"] = "log",
      ["4"] = "shelf",
      ["<C-r>"] = "refresh",
      ["q"] = "close",
      ["?"] = "help",
    },
    -- View 4: stashes (git) or the operation log (jj). :RiftStash
    shelf = {
      ["!"] = "output",
      ["<CR>"] = "open",
      ["a"] = "apply",
      ["p"] = "pop",
      ["D"] = "drop",
      ["z"] = "stash",
      ["Z"] = "stash_staged",
      ["r"] = "restore",
      ["u"] = "undo",
      ["y"] = "copy",
      ["1"] = "status",
      ["2"] = "log",
      ["3"] = "branches",
      ["<C-r>"] = "refresh",
      ["R"] = "refresh",
      ["q"] = "close",
      ["?"] = "help",
    },
    -- A PR's panel (:RiftPR). These win over the panel keys there.
    pr = {
      ["]t"] = "next_thread",
      ["[t"] = "prev_thread",
      ["S"] = "submit",
      ["C"] = "conversation",
      ["gx"] = "browse",
      ["2"] = "graph", -- the graph of this PR's whole stack
    },
    -- The diff windows of a PR: "<mode> <lhs>", x = visual. ]c and [c stay
    -- Vim's next / previous hunk.
    pr_diff = {
      ["n c"] = "comment",
      ["x c"] = "comment",
      ["n r"] = "reply",
      ["n R"] = "resolve",
      ["n ]t"] = "next_thread",
      ["n [t"] = "prev_thread",
      ["n S"] = "submit",
      ["n C"] = "conversation",
    },
    -- In a PR's conversation window (C): the description, comments on the PR
    -- itself and review summaries.
    pr_conversation = {
      ["c"] = "comment",
      ["r"] = "reply", -- a new comment quoting the one under the cursor
      ["x"] = "state", -- close as completed / not planned, or reopen
      ["]]"] = "next",
      ["[["] = "prev",
      ["S"] = "submit",
      ["R"] = "refresh",
      ["gx"] = "browse",
      ["q"] = "close",
    },
    -- An issue's window (:RiftIssues): the description and its comments.
    issue = {
      ["c"] = "comment",
      ["r"] = "reply", -- a new comment quoting the one under the cursor
      ["x"] = "state", -- close as completed / not planned, or reopen
      ["]]"] = "next",
      ["[["] = "prev",
      ["R"] = "refresh",
      ["gx"] = "browse",
      ["?"] = "help",
      ["q"] = "close",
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
