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
    "jj: files and line counts from one call match the two separate calls",
    function()
      local Jj = require("rift.vcs.jj")
      local util = require("rift.util")
      local dir = H.jj_repo()
      H.sh(dir, "jj new 2>/dev/null")
      -- A rename, a binary, a delete, a mode change, names with spaces and diff-like text.
      H.sh(dir, "mv docs/manual.md docs/manual2.md")
      H.sh(dir, "printf '\\000\\001bin' > b.bin && printf 'x\\n' > 'with space.txt' && chmod +x src/app.lua")
      H.write(dir, "diff --git a", "+ plus\n- minus\ndiff --git a/x b/x\n")
      H.write(dir, "src/util.lua", "return { a = 2 }\nlocal b = 3\n")
      H.sh(dir, "rm README.md")
      local a = Jj.new(dir)
      local want, got, calls
      local done = false
      util.spawn(function()
        a:snapshot()
        local files = a:changed_files("@-", a.wc)
        local stats = a:stats("@-", a.wc)
        for _, f in ipairs(files) do
          local st = stats[f.path]
          if st then
            f.added, f.removed, f.binary = st.added, st.removed, st.binary
          end
        end
        want = files
        local real = vim.system
        calls = 0
        vim.system = function(cmd, ...)
          if cmd[1] == "jj" then
            calls = calls + 1
          end
          return real(cmd, ...)
        end
        local ok, err = pcall(function()
          local f2, ferr, wait_stats = a:changed_files_stats("@-", a.wc)
          assert(f2, ferr)
          local st2 = wait_stats()
          for _, f in ipairs(f2) do
            local st = st2[f.path]
            if st then
              f.added, f.removed, f.binary = st.added, st.removed, st.binary
            end
          end
          got = f2
        end)
        vim.system = real
        assert(ok, err)
        done = true
      end)
      vim.wait(10000, function()
        return done
      end)
      H.eq(true, done)
      H.eq(1, calls, "one jj call")
      H.eq(true, #want >= 6, "test setup: " .. vim.inspect(want))
      H.eq(want, got)
      -- An empty diff and a bad revision behave like the two calls did.
      local empty, bad
      done = false
      util.spawn(function()
        local e, _, ws = a:changed_files_stats("@-", "@-")
        empty = { e, ws() }
        local b, berr, bws = a:changed_files_stats("no-such-rev", "@")
        bad = { b, berr ~= nil and berr ~= "", bws() }
        done = true
      end)
      vim.wait(10000, function()
        return done
      end)
      H.eq({ {}, {} }, empty)
      H.eq({ nil, true, {} }, bad)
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
    "jj: a file at a commit is read with git in a colocated repo, the same as jj shows it",
    function()
      local Jj = require("rift.vcs.jj")
      local dir = H.jj_repo()
      H.write(dir, "run.sh", "echo hi\n")
      H.sh(dir, "chmod +x run.sh && ln -s README.md link && jj commit -m extra 2>/dev/null")
      local id = vim.trim(H.sh(dir, "jj log --no-graph -r @- -T commit_id 2>/dev/null"))
      local a = Jj.new(dir)
      local jj_calls, real = 0, vim.system
      vim.system = function(cmd, ...)
        if cmd[1] == "jj" then
          jj_calls = jj_calls + 1
        end
        return real(cmd, ...)
      end
      local got = {}
      local paths = { "README.md", "src/app.lua", "run.sh", "link", "nope.txt", "nodir/x.lua", "src/nope.lua" }
      local ok, err = pcall(function()
        for _, p in ipairs(paths) do
          got[p] = a:show(id, p) or false
        end
      end)
      vim.system = real
      assert(ok, err)
      H.eq(0, jj_calls, "no jj call for a plain read")
      for _, p in ipairs(paths) do
        local res = real({ "jj", "--ignore-working-copy", "-R", dir, "file", "show", "-r", id, "--", ('root-file:"%s"'):format(p) }, { text = true }):wait()
        H.eq(res.code == 0 and res.stdout or false, got[p], p)
      end
    end,
  },
  {
    "jj: a conflicted commit and a non-colocated repo still read through jj",
    function()
      local Jj = require("rift.vcs.jj")
      local dir = H.jj_repo()
      local base = vim.trim(H.sh(dir, "jj log --no-graph -r @- -T change_id 2>/dev/null"))
      H.write(dir, "README.md", "one\n")
      H.sh(dir, "jj commit -m one 2>/dev/null")
      local one = vim.trim(H.sh(dir, "jj log --no-graph -r @- -T change_id 2>/dev/null"))
      H.sh(dir, "jj new " .. base .. " 2>/dev/null")
      H.write(dir, "README.md", "two\n")
      H.sh(dir, "jj commit -m two 2>/dev/null")
      local two = vim.trim(H.sh(dir, "jj log --no-graph -r @- -T change_id 2>/dev/null"))
      H.sh(dir, "jj rebase -r " .. two .. " -o " .. one .. " 2>/dev/null")
      local id = vim.trim(H.sh(dir, "jj log --no-graph -r " .. two .. " -T commit_id 2>/dev/null"))
      local a = Jj.new(dir)
      H.eq(nil, (a:git_show(id, "README.md")))
      H.contains(vim.split(a:show(id, "README.md"), "\n"), "two")
      -- Not colocated: jj keeps git's files inside .jj, so git isn't asked.
      local plain = H.tmpdir("jjplain")
      H.sh(plain, "jj git init --no-colocate >/dev/null 2>&1")
      H.write(plain, "a.txt", "a\n")
      H.sh(plain, "jj commit -m a 2>/dev/null")
      local pid = vim.trim(H.sh(plain, "jj log --no-graph -r @- -T commit_id 2>/dev/null"))
      local b = Jj.new(plain)
      H.eq(false, b:colocated_git())
      H.eq("a\n", b:show(pid, "a.txt"))
    end,
  },
  {
    "jj: an action in status reloads the graph in another tab only when you go back to it",
    function()
      local dir = H.jj_repo()
      local l = H.open_log(dir)
      local count = 0
      local real = l.refresh
      l.refresh = function(self, ...)
        count = count + 1
        return real(self, ...)
      end
      vim.cmd("tabnew")
      local v = H.status(dir)
      H.ok(v.tab ~= l.tab, "status and the graph share a tab")
      H.keys("n")
      H.settle()
      H.eq(0, count, "the graph reloaded while hidden")
      api.nvim_set_current_tabpage(l.tab)
      H.settle()
      H.ok(count >= 1, "the graph didn't reload on coming back")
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
