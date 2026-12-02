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

if vim.fn.executable("jj") ~= 1 then
  io.write("  skip  test_jj (jj not on PATH)\n")
  return {}
end

return {
  {
    "a colocated repo uses jj and shows @ against @-",
    function()
      local dir = H.jj_repo()
      local v = H.open(dir)
      H.eq("jj", v.adapter.kind)
      H.eq({ "A notes.txt", "M src/util.lua" }, H.paths(v))
      local lines = H.panel_lines(v)
      H.contains(lines, "rift · jj")
      H.contains(lines, "@- → @ working copy")
      H.eq(dir .. "/src/util.lua", api.nvim_buf_get_name(api.nvim_win_get_buf(v.wins.right)))
      H.contains(vim.wo[v.wins.right].winbar, "editable")
      H.eq("return { a = 1 }", H.buf_text(v.wins.left))
    end,
  },
  {
    "line counts arrive for jj",
    function()
      local v = H.open(H.jj_repo())
      for _, f in ipairs(v.files) do
        if f.path == "src/util.lua" then
          H.eq(1, f.added)
          H.eq(1, f.removed)
        end
      end
    end,
  },
  {
    "saving the working copy side refreshes",
    function()
      local dir = H.jj_repo()
      local v = H.open(dir)
      H.goto_row(v, "util.lua")
      H.keys("<CR>")
      api.nvim_set_current_win(v.wins.right)
      api.nvim_buf_set_lines(0, 0, -1, false, { "return { a = 1 }" })
      vim.cmd("silent write")
      vim.wait(400)
      H.settle()
      H.eq({ "A notes.txt" }, H.paths(v))
    end,
  },
  {
    "bookmark vs @ from the fork point, m toggles",
    function()
      local v = H.open(H.jj_repo(), "main...")
      H.eq({ "A notes.txt", "A src/new.lua", "M src/app.lua", "M src/util.lua", "R docs/manual.md <- docs/guide.md" }, H.paths(v))
      H.contains(H.panel_lines(v), "from merge base")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("m")
      H.contains(H.paths(v), "M README.md")
    end,
  },
  {
    "revsets work as revisions",
    function()
      local dir = H.jj_repo()
      local v = H.open(dir, "feature-..feature")
      H.eq({ "A src/new.lua" }, H.paths(v))
      H.contains(vim.wo[v.wins.right].winbar, "read-only")
      H.reset()
      v = H.open(dir, 'description(substring:"f1")')
      H.eq({ "A notes.txt", "A src/new.lua", "M src/util.lua", "R docs/manual.md <- docs/guide.md" }, H.paths(v))
    end,
  },
  {
    "a revset that matches several commits explains itself",
    function()
      local v = H.open(H.jj_repo(), "main|feature")
      H.ok(v.error, "error recorded")
      H.contains(H.panel_lines(v), "revisions")
    end,
  },
  {
    "]r steps through the branch, oldest first, then back to @",
    function()
      local v = H.open(H.jj_repo())
      api.nvim_set_current_win(v.wins.panel)
      H.keys("[r")
      H.eq("f3", v.spec.subject, "[r from @ goes to the newest committed change")
      H.keys("[r")
      H.eq("f2", v.spec.subject)
      H.eq({ "R docs/manual.md <- docs/guide.md" }, H.paths(v))
      H.keys("[r")
      H.eq("f1", v.spec.subject)
      H.keys("]r")
      H.keys("]r")
      H.keys("]r")
      H.eq("working", v.spec.kind)
    end,
  },
  {
    "file history in jj",
    function()
      local dir = H.jj_repo()
      vim.cmd("cd " .. dir)
      vim.cmd("edit src/app.lua")
      vim.cmd("RiftHistory")
      H.settle()
      local v = H.view()
      H.eq("history", v.mode)
      local lines = H.panel_lines(v)
      H.contains(lines, "f1")
      H.contains(lines, "1 commit since main")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("W")
      lines = H.panel_lines(v)
      H.contains(lines, "init")
      H.not_contains(lines, "main-2")
      H.contains(vim.wo[v.wins.right].winbar, "src/app.lua")
      H.eq("local M = {}\nfunction M.run()\n  return 1\nend\nreturn M", H.buf_text(v.wins.left))
    end,
  },
  {
    "jj: file history picks up an unsaved edit, and leaves @ out when it doesn't touch the file",
    function()
      local dir = H.jj_repo()
      vim.cmd("cd " .. dir)
      H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 9\nend\nreturn M\n")
      vim.cmd("edit src/app.lua")
      vim.cmd("RiftHistory")
      H.settle()
      local v = H.view()
      H.eq("history", v.mode)
      H.ok(v.history.entries[1].worktree, "@ comes first: " .. vim.inspect(v.history.entries[1]))
      H.eq(v.adapter.wc, v.history.entries[1].id)
      H.contains(H.panel_lines(v), "f1")
      H.contains(H.buf_text(v.wins.right), "return 9")
      vim.cmd("RiftClose")
      vim.cmd("edit docs/guide.md")
      vim.cmd("RiftHistory")
      H.settle()
      v = H.view()
      for _, e in ipairs(v.history.entries) do
        H.ok(not e.worktree, "@ doesn't touch docs/guide.md")
      end
    end,
  },
  {
    "jj: a range to @ resolves alongside the snapshot and still sees an unsaved edit",
    function()
      local dir = H.jj_repo()
      H.write(dir, "docs/guide.md", "changed\n")
      local v = H.open(dir, "@-..@")
      H.eq(nil, v.resolved.right, "@ stays the editable working copy")
      H.eq(v.adapter.wc, H.sh(dir, "jj log --no-graph --ignore-working-copy -r @ -T commit_id 2>/dev/null"))
      H.contains(H.panel_lines(v), "guide.md")
      v = H.open(dir, "@--..@-")
      H.ok(v.resolved.right ~= nil, "@- is a commit, not the working copy")
    end,
  },
  {
    "jj completion offers bookmarks",
    function()
      vim.cmd("cd " .. H.jj_repo())
      H.contains(require("rift").complete("fe"), "feature")
    end,
  },
  {
    "prefers git when told to",
    function()
      require("rift").setup({ vcs = "git" })
      local ok, err = pcall(function()
        local v = H.open(H.jj_repo())
        H.eq("git", v.adapter.kind)
      end)
      require("rift").setup({})
      assert(ok, err)
    end,
  },
  {
    "jj: every ? popup shows only jj's keys",
    function()
      local help = all_help(H.jj_repo())
      one_repo_only(help)
      H.contains(help.status, "squash into @-")
      H.contains(help.status, "new change on top of @")
      H.not_contains(help.status, "amend")
      H.not_contains(help.status, "unstage everything")
      H.not_contains(help.status, "stash your changes")
      H.contains(help.log, "describe this commit")
      H.contains(help.log, "new change on top")
      H.contains(help.log, "cherry-pick it under @")
      H.not_contains(help.log, "reword")
      H.contains(help.branches, "new bookmark at @")
      H.not_contains(help.branches, "checkout")
      H.not_contains(help.shelf, "stash")
    end,
  },
  {
    "jj: the commit editor opens and commits without separate snapshots",
    function()
      local dir = H.jj_repo()
      local v = H.status(dir)
      local util = require("rift.util")
      local real = util.system
      local snaps = {}
      util.system = function(cmd, ...)
        if cmd[1] == "jj" and not vim.tbl_contains(cmd, "--ignore-working-copy") then
          snaps[#snaps + 1] = table.concat(cmd, " ", 2)
        end
        return real(cmd, ...)
      end
      local ok, err = pcall(function()
        H.keys("c")
        H.settle()
        local ed = require("rift.editor").current
        H.ok(ed, "editor opened")
        H.eq(1, #snaps, "opening: " .. table.concat(snaps, " | "))
        snaps = {}
        api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "notes and util" })
        H.keys("<Esc><C-s>")
        H.settle()
        for _, c in ipairs(snaps) do
          H.ok(not c:match("%-T commit_id$"), "a separate snapshot ran: " .. c)
        end
        H.eq("notes and util", H.sh(dir, "jj log --no-graph -r @- -T 'description.first_line()' 2>/dev/null"))
      end)
      util.system = real
      assert(ok, err)
    end,
  },
}
