local H = require("tests.helpers")
local api = vim.api

--- The text of every view's ? popup in `dir` (status, log, branches, stash / op log).
local function all_help(dir)
  local out = {}
  local function grab(name)
    H.keys("?")
    out[name] = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    H.keys("q")
  end
  local v = H.status(dir)
  api.nvim_set_current_win(v.wins.panel)
  grab("status")
  local l = H.open_log(dir)
  api.nvim_set_current_win(l.win)
  grab("log")
  local s = H.screen(dir, "branches")
  api.nvim_set_current_win(s.win)
  grab("branches")
  s = H.screen(dir, "shelf")
  api.nvim_set_current_win(s.win)
  grab("shelf")
  return out
end

--- No popup names the other VCS's half of a key.
local function one_repo_only(help)
  for name, text in pairs(help) do
    for _, mixed in ipairs({ "(git)", "(jj)", "git:", "jj:" }) do
      H.not_contains(text, mixed, name .. " popup")
    end
  end
end

local function right_name(v)
  return api.nvim_buf_get_name(api.nvim_win_get_buf(v.wins.right))
end

return {
  {
    "each ? popup names its screen in the border, and a long one fits the screen",
    function()
      local dir = H.git_repo()
      local function title()
        H.keys("?")
        local cfg = api.nvim_win_get_config(0)
        local t = {}
        for _, chunk in ipairs(cfg.title or {}) do
          t[#t + 1] = chunk[1]
        end
        local height = api.nvim_win_get_height(0)
        H.keys("q")
        return table.concat(t), height
      end
      local v = H.status(dir)
      api.nvim_set_current_win(v.wins.panel)
      H.eq(" rift · status keys ", title())
      api.nvim_set_current_win(H.open_log(dir).win)
      H.eq(" rift · graph keys ", title())
      api.nvim_set_current_win(H.screen(dir, "branches").win)
      H.eq(" rift · branches keys ", title())
      api.nvim_set_current_win(H.screen(dir, "shelf").win)
      H.eq(" rift · stash keys ", title())
      local d = H.open(dir, "HEAD~1..HEAD")
      api.nvim_set_current_win(d.wins.panel)
      H.eq(" rift · diff keys ", title())
      -- On a short screen the popup stops above the bottom and scrolls.
      local lines = vim.o.lines
      vim.o.lines = 14
      local ok, err = pcall(function()
        local _, height = title()
        H.ok(height <= vim.o.lines - 6, "the popup fits the screen")
      end)
      vim.o.lines = lines
      assert(ok, err)
    end,
  },
  {
    "opens working tree changes with an editable right side",
    function()
      local dir = H.git_repo()
      local v = H.open(dir)
      H.eq("git", v.adapter.kind)
      H.eq({ "? notes.txt", "M src/util.lua" }, H.paths(v))
      local lines = H.panel_lines(v)
      H.contains(lines, "rift · git")
      H.contains(lines, "HEAD → working tree")
      H.contains(lines, "2 files")
      -- The first file is open in diff mode, right side is the real file.
      H.ok(vim.wo[v.wins.left].diff and vim.wo[v.wins.right].diff, "diff mode on both sides")
      H.eq(dir .. "/src/util.lua", right_name(v))
      H.contains(vim.wo[v.wins.right].winbar, "editable")
      H.ok(vim.bo[api.nvim_win_get_buf(v.wins.right)].modifiable, "right side editable")
      H.ok(not vim.bo[api.nvim_win_get_buf(v.wins.left)].modifiable, "left side read-only")
      H.eq("return { a = 1 }", H.buf_text(v.wins.left))
      H.eq(v.wins.panel, api.nvim_get_current_win(), "focus stays in the panel")
    end,
  },
  {
    "Tab moves through files and the untracked file shows as new",
    function()
      local v = H.open(H.git_repo())
      local first = v.files[v.current].path
      H.keys("<Tab>")
      local second = v.files[v.current].path
      H.ok(first ~= second, "moved to another file")
      H.keys("<S-Tab>")
      H.eq(first, v.files[v.current].path)
      H.goto_row(v, "notes.txt")
      H.keys("<CR>")
      H.eq("notes.txt", v.files[v.current].path)
      H.eq("", H.buf_text(v.wins.left))
      H.contains(vim.wo[v.wins.left].winbar, "new file")
    end,
  },
  {
    "saving the editable side refreshes the file list",
    function()
      local dir = H.git_repo()
      local v = H.open(dir)
      H.goto_row(v, "util.lua")
      H.keys("<CR>")
      api.nvim_set_current_win(v.wins.right)
      api.nvim_buf_set_lines(0, 0, -1, false, { "return { a = 1 }" })
      vim.cmd("silent write")
      vim.wait(400)
      H.settle()
      H.eq({ "? notes.txt" }, H.paths(v), "util.lua is no longer changed")
    end,
  },
  {
    "branch vs trunk starts at the merge base and m toggles",
    function()
      local dir = H.git_repo()
      local v = H.open(dir, "main...")
      H.eq({ "? notes.txt", "A src/new.lua", "M src/app.lua", "M src/util.lua", "R docs/manual.md <- docs/guide.md" }, H.paths(v))
      H.contains(H.panel_lines(v), "from merge base")
      H.contains(vim.wo[v.wins.left].winbar, "merge base")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("m")
      -- Direct diff also shows main's README change, reversed.
      H.contains(H.paths(v), "M README.md")
      H.keys("m")
      H.not_contains(H.paths(v), "M README.md")
    end,
  },
  {
    "two-dot ranges and a single revision",
    function()
      local dir = H.git_repo()
      local v = H.open(dir, "HEAD~1..HEAD")
      H.eq({ "A src/new.lua" }, H.paths(v))
      H.contains(vim.wo[v.wins.right].winbar, "read-only")
      H.reset()
      v = H.open(dir, "HEAD~2")
      H.eq({ "? notes.txt", "A src/new.lua", "M src/util.lua", "R docs/manual.md <- docs/guide.md" }, H.paths(v))
    end,
  },
  {
    "branch vs remote uses the upstream",
    function()
      local dir = H.git_repo()
      local v = H.open(dir, "@{upstream}...")
      H.eq({ "? notes.txt", "A src/new.lua", "M src/util.lua", "R docs/manual.md <- docs/guide.md" }, H.paths(v))
    end,
  },
  {
    "renames show the old path on the left",
    function()
      local dir = H.git_repo()
      local v = H.open(dir, "main...")
      H.goto_row(v, "manual.md")
      H.keys("<CR>")
      H.contains(vim.wo[v.wins.left].winbar, "docs/guide.md")
      H.contains(H.panel_lines(v), "← guide.md")
      H.eq("line 1\nline 2\nline 3\nline 4\nline 5", H.buf_text(v.wins.left))
    end,
  },
  {
    "]r and [r step through the commits of a range, ⌫ goes back",
    function()
      local dir = H.git_repo()
      local v = H.open(dir, "main...")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("]r")
      H.eq("commit", v.spec.kind)
      H.eq("f1", v.spec.subject, "]r starts at the oldest commit")
      H.eq({ "M src/app.lua" }, H.paths(v))
      H.contains(H.panel_lines(v), "commit 1 of 3")
      H.keys("]r")
      H.eq("f2", v.spec.subject)
      H.eq({ "R docs/manual.md <- docs/guide.md" }, H.paths(v))
      H.keys("]r")
      H.eq("f3", v.spec.subject)
      H.keys("[r")
      H.eq("f2", v.spec.subject)
      H.keys("<BS>")
      H.eq("range", v.spec.kind)
      H.eq(5, #v.files)
    end,
  },
  {
    "[r from working changes steps back from the newest branch commit",
    function()
      local v = H.open(H.git_repo())
      api.nvim_set_current_win(v.wins.panel)
      H.keys("[r")
      H.eq("f3", v.spec.subject)
      H.keys("]r")
      H.eq("working", v.spec.kind, "stepping past the newest returns to the working copy")
    end,
  },
  {
    "file history follows renames and opens commits",
    function()
      local dir = H.git_repo()
      vim.cmd("cd " .. dir)
      vim.cmd("edit docs/manual.md")
      vim.cmd("RiftHistory")
      H.settle()
      local v = H.view()
      H.eq("history", v.mode)
      local lines = H.panel_lines(v)
      H.contains(lines, "f2")
      H.contains(lines, "since origin/main")
      H.not_contains(lines, "init", "older than the merge base")
      api.nvim_set_current_win(v.wins.panel)
      H.contains(H.hints(), "[r older")
      H.contains(H.hints(), "]r newer")
      H.keys("W")
      H.eq({ "f2", "init" }, vim.tbl_map(function(e)
        return e.subject
      end, v.history.entries))
      H.keys("<CR>")
      H.settle()
      H.contains(vim.wo[v.wins.right].winbar, "docs/manual.md")
      H.goto_row(v, "init")
      H.keys("O")
      H.eq("commit", v.spec.kind)
      H.eq("init", v.spec.subject)
      H.eq(4, #v.files)
      H.keys("<BS>")
    end,
  },
  {
    "history marks uncommitted edits as the working tree",
    function()
      local dir = H.git_repo()
      vim.cmd("cd " .. dir)
      local v = H.open(dir)
      H.goto_row(v, "util.lua")
      H.keys("H")
      H.eq("history", v.mode)
      H.eq(true, v.history.entries[1].worktree)
      H.contains(vim.wo[v.wins.right].winbar, "editable")
      H.eq(1, #v.history.entries, "no commits on the branch touch util.lua")
      H.keys("W")
      H.keys("[r")
      H.eq(2, v.current)
      H.keys("<BS>")
      H.eq("files", v.mode)
      H.eq("src/util.lua", v.files[v.current].path, "back to the same file")
    end,
  },
  {
    "tree folds and the flat list",
    function()
      local v = H.open(H.git_repo(), "main...")
      H.goto_row(v, "src")
      H.keys("<CR>")
      H.ok(not H.find_line(v, "app.lua"), "src is folded")
      H.keys("<CR>")
      H.ok(H.find_line(v, "app.lua"), "src is open again")
      H.keys("zM")
      H.ok(not H.find_line(v, "app.lua"), "all folded")
      H.keys("zR")
      H.keys("i")
      H.ok(H.find_line(v, "src/app.lua"), "flat list shows full paths")
    end,
  },
  {
    "help popup lists the keys",
    function()
      local v = H.open(H.git_repo())
      api.nvim_set_current_win(v.wins.panel)
      H.keys("?")
      local win = api.nvim_get_current_win()
      H.eq("editor", api.nvim_win_get_config(win).relative)
      local text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
      H.contains(text, "]r")
      H.contains(text, "merge base")
      H.keys("q")
      H.ok(not api.nvim_win_is_valid(win), "help closed")
    end,
  },
  {
    "q closes the tab and restores mappings on real buffers",
    function()
      local dir = H.git_repo()
      vim.cmd("cd " .. dir)
      vim.cmd("edit src/util.lua")
      local buf = api.nvim_get_current_buf()
      vim.keymap.set("n", "<Tab>", "<cmd>let g:rift_tab_test = 1<cr>", { buffer = buf })
      local tabs = #api.nvim_list_tabpages()
      local v = H.open(dir)
      H.eq(tabs + 1, #api.nvim_list_tabpages())
      H.eq(buf, api.nvim_win_get_buf(v.wins.right), "the real buffer is reused")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("q")
      H.eq(tabs, #api.nvim_list_tabpages())
      H.eq(nil, H.view())
      H.eq("<cmd>let g:rift_tab_test = 1<cr>", vim.fn.maparg("<Tab>", "n", false, true).rhs)
      H.ok(api.nvim_buf_is_valid(buf), "the user's buffer survives")
    end,
  },
  {
    "gf edits the file in the previous tab",
    function()
      local dir = H.git_repo()
      vim.cmd("cd " .. dir)
      local first_tab = api.nvim_get_current_tabpage()
      local v = H.open(dir, "main...")
      H.goto_row(v, "app.lua")
      H.keys("gf")
      H.eq(first_tab, api.nvim_get_current_tabpage())
      H.eq(dir .. "/src/app.lua", api.nvim_buf_get_name(0))
    end,
  },
  {
    "bad revisions show an error in the panel",
    function()
      local v = H.open(H.git_repo(), "no-such-branch...")
      H.ok(v.error, "error recorded")
      H.contains(H.panel_lines(v), "no-such-branch")
    end,
  },
  {
    "an empty diff says so",
    function()
      local dir = H.git_repo()
      H.sh(dir, "git stash -u -q")
      local v = H.open(dir)
      H.eq({}, H.paths(v))
      H.contains(H.panel_lines(v), "No changes")
    end,
  },
  {
    "command completion offers branches",
    function()
      local dir = H.git_repo()
      vim.cmd("cd " .. dir)
      local items = require("rift").complete("ma")
      H.contains(items, "main")
      items = require("rift").complete("main...fe")
      H.contains(items, "main...feature")
    end,
  },
  {
    "<leader>b hides the panel from the panel too, and shows it again from the diff",
    function()
      local v = H.open(H.git_repo())
      api.nvim_set_current_win(v.wins.panel)
      H.keys("<leader>b")
      H.eq(nil, v.wins.panel, "panel hidden")
      H.eq(v.wins.right, api.nvim_get_current_win(), "cursor lands in the right diff window")
      H.ok(vim.wo[v.wins.left].diff and vim.wo[v.wins.right].diff, "diff still showing")
      H.keys("<leader>b")
      H.ok(v.wins.panel and api.nvim_win_is_valid(v.wins.panel), "panel back")
      H.eq(v.wins.right, api.nvim_get_current_win(), "cursor stays in the diff")
    end,
  },
  {
    "<leader>b keeps the panel when no file is open",
    function()
      local dir = H.tmpdir("clean")
      H.sh(dir, "git init -q -b main && git config commit.gpgsign false")
      H.write(dir, "README.md", "# clean\n")
      H.sh(dir, "git add -A && git commit -qm init")
      local v = H.status(dir)
      H.eq({}, v.files, "nothing changed")
      local panel = v.wins.panel
      api.nvim_set_current_win(panel)
      H.keys("<leader>b")
      H.eq(panel, v.wins.panel, "panel stays")
      H.ok(api.nvim_win_is_valid(panel), "panel window still open")
      H.eq(panel, api.nvim_get_current_win(), "cursor stays in the panel")
      H.contains(H.notes, "no file open, so the panel stays")
    end,
  },
  {
    "git: every ? popup shows only git's keys",
    function()
      local help = all_help(H.git_repo())
      one_repo_only(help)
      H.contains(help.status, "amend the last commit")
      H.contains(help.status, "unstage everything")
      H.not_contains(help.status, "squash into @-")
      H.not_contains(help.status, "new change on top")
      H.contains(help.log, "reword this commit")
      H.contains(help.log, "cherry-pick it onto HEAD")
      H.not_contains(help.log, "new change on top")
      H.not_contains(help.log, "split this change")
      H.contains(help.branches, "new branch from this one")
      H.not_contains(help.branches, "bookmark")
      H.not_contains(help.shelf, "op log")
    end,
  },
}
