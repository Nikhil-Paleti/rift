local H = require("tests.helpers")
local api = vim.api

local function git(dir, cmd)
  return H.sh(dir, "git " .. cmd)
end

local function jj(dir, cmd)
  return H.sh(dir, "jj --no-pager --color=never " .. cmd .. " 2>/dev/null")
end

-- The jj commands run while fn runs (global flags dropped). A command that may
-- snapshot the working copy (no --ignore-working-copy) starts with "snap ".
local function jj_calls(fn)
  local calls, real = {}, vim.system
  vim.system = function(cmd, ...)
    if cmd[1] == "jj" then
      local args, skip, snap = {}, false, true
      for i = 2, #cmd do
        local x = cmd[i]
        if x == "-R" then
          skip = true
        elseif skip then
          skip = false
        elseif x == "--ignore-working-copy" then
          snap = false
        elseif x ~= "--no-pager" and not x:match("^%-%-color=") then
          args[#args + 1] = x
        end
      end
      calls[#calls + 1] = (snap and "snap " or "") .. table.concat(args, " ")
    end
    return real(cmd, ...)
  end
  local ok, err = pcall(function()
    fn()
    H.settle()
  end)
  vim.system = real
  assert(ok, err)
  return calls
end

local function matching(calls, pat)
  return vim.tbl_filter(function(c)
    return c:match(pat) ~= nil
  end, calls)
end

local cases = {
  {
    "git: the graph starts at the merge base and lands on HEAD",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      local lines = H.log_lines(l)
      H.contains(lines, "⎇ feature  3 commits since origin/main")
      H.contains(lines, "@ ")
      H.contains(lines, "init  merge base")
      H.contains(lines, "origin/feature")
      H.not_contains(lines, "main-2")
      local c = l:commit_at()
      H.eq("f3", c.subject)
      H.contains(H.preview_lines(l), "A src/new.lua")
      H.contains(vim.wo[l.win].winbar, "since origin/main")
    end,
  },
  {
    "git: the graph numbers its lines like a code buffer and fits rows beside the numbers",
    function()
      local dir = H.git_repo()
      git(dir, "commit -q --allow-empty -m " .. string.rep("a-long-subject-", 12) .. "end")
      local l = H.open_log(dir, "--all")
      local ui = require("rift.win")
      H.eq(true, vim.wo[l.win].number)
      H.eq(true, vim.wo[l.win].relativenumber)
      H.ok(ui.text_width(l.win) < vim.api.nvim_win_get_width(l.win), "the numbers take columns")
      H.eq(ui.text_width(l.win), l.text_w)
      -- No row's right-aligned date runs over its text.
      local ns = require("rift.panel").ns
      for i, line in ipairs(H.log_lines(l)) do
        for _, m in ipairs(vim.api.nvim_buf_get_extmarks(l.buf, ns, { i - 1, 0 }, { i - 1, -1 }, { details = true })) do
          local vt = m[4].virt_text
          if vt and m[4].virt_text_pos == "right_align" then
            local right = 0
            for _, ch in ipairs(vt) do
              right = right + vim.fn.strdisplaywidth(ch[1])
            end
            H.ok(vim.fn.strdisplaywidth(line) + right < l.text_w, "date overlaps line " .. i .. ": " .. line)
          end
        end
      end
      -- The numbers narrow when the list shrinks past 1000 lines: the rows are laid out
      -- again for the wider text.
      vim.bo[l.buf].modifiable = true
      vim.api.nvim_buf_set_lines(l.buf, 0, -1, false, vim.fn["repeat"]({ "" }, 1200))
      vim.bo[l.buf].modifiable = false
      l:render()
      H.eq(ui.text_width(l.win), l.text_w)
    end,
  },
  {
    "git: the commit pane follows the cursor and shows the message and files",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      local p = H.preview_lines(l)
      H.contains(p, "f2")
      H.contains(p, "R docs/manual.md ← docs/guide.md")
      H.keys("J")
      H.eq("f1", l:commit_at().subject)
      H.keys("K")
      H.eq("f2", l:commit_at().subject)
    end,
  },
  {
    "git: W widens to all history and back",
    function()
      local l = H.open_log(H.git_repo())
      vim.api.nvim_set_current_win(l.win)
      H.keys("W")
      H.contains(H.log_lines(l), "all history")
      H.not_contains(H.log_lines(l), "merge base")
      H.keys("W")
      H.contains(H.log_lines(l), "3 commits since origin/main")
    end,
  },
  {
    "git: a range or revset narrows the log, W resets it",
    function()
      local l = H.open_log(H.git_repo(), "HEAD~1..HEAD")
      local lines = H.log_lines(l)
      H.contains(lines, "range HEAD~1..HEAD")
      H.contains(lines, "f3")
      -- f2 as a word: a short hash can hold "f2" too.
      for _, line in ipairs(type(lines) == "table" and lines or vim.split(lines, "\n")) do
        H.ok(not (" " .. line .. " "):find(" f2 ", 1, true), "f2 is outside the range: " .. line)
      end
      vim.api.nvim_set_current_win(l.win)
      H.keys("W")
      H.contains(H.log_lines(l), "since origin/main")
    end,
  },
  {
    "git: enter opens the commit's diff, ]r steps, q comes back to the log",
    function()
      local l = H.open_log(H.git_repo())
      local log_tab = l.tab
      H.log_goto(l, "f2")
      H.keys("<CR>")
      local v = H.view()
      H.ok(v, "diff view opened")
      H.eq({ "R docs/manual.md <- docs/guide.md" }, H.paths(v))
      api.nvim_set_current_win(v.wins.panel)
      H.keys("]r")
      H.eq({ "A src/new.lua" }, H.paths(v))
      H.keys("q")
      H.eq(log_tab, api.nvim_get_current_tabpage())
      H.ok(require("rift.log").get(), "log still open")
    end,
  },
  {
    "git: enter on a file in the commit pane opens the diff at that file",
    function()
      local dir = H.git_repo()
      H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 9\nend\nreturn M\n")
      H.write(dir, "src/extra.lua", "x\n")
      git(dir, "add -A && git commit -qm two-files")
      local l = H.open_log(dir)
      H.log_goto(l, "two-files")
      api.nvim_set_current_win(l.swin)
      for i, line in ipairs(H.preview_lines(l)) do
        if line:find("extra.lua", 1, true) then
          api.nvim_win_set_cursor(l.swin, { i, 0 })
        end
      end
      H.keys("<CR>")
      local v = H.view()
      H.eq("src/extra.lua", v.files[v.current].path)
    end,
  },
  {
    "git: e stops a rebase at the commit, C amends the changes and finishes",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f1")
      H.keys("e")
      H.settle()
      local lines = H.log_lines(l)
      H.contains(lines, "✎ editing")
      H.contains(lines, "f1")
      H.contains(lines, "C amend your changes and finish")
      -- The working tree is at f1 (your own edits were stashed away).
      H.eq("return { a = 1 }\n", H.read(dir, "src/util.lua"))
      H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 3\nend\nreturn M\n")
      vim.api.nvim_set_current_win(l.win)
      H.keys("C")
      H.settle()
      H.not_contains(H.log_lines(l), "editing")
      H.eq("f3", git(dir, "log -1 --format=%s"))
      H.eq("feature", git(dir, "symbolic-ref --short HEAD"))
      H.contains(git(dir, "show HEAD~2:src/app.lua"), "return 3")
      H.eq("f1", git(dir, "log -1 --format=%s HEAD~2"))
      -- Your uncommitted edits came back, untracked files were left alone.
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.eq("scratch\n", H.read(dir, "notes.txt"))
      H.contains(H.log_lines(l), "3 commits since origin/main")
    end,
  },
  {
    "git: A aborts the edit after asking",
    function()
      local dir = H.git_repo()
      local head = git(dir, "rev-parse HEAD")
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      H.keys("e")
      H.settle()
      H.contains(H.log_lines(l), "✎ editing")
      local asked = H.answer(true, function()
        H.keys("A")
        H.settle()
      end)
      H.eq(1, #asked)
      H.not_contains(H.log_lines(l), "editing")
      H.eq(head, git(dir, "rev-parse HEAD"))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
    end,
  },
  {
    "git: saying no to A keeps the edit going",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      H.keys("e")
      H.settle()
      H.answer(false, function()
        H.keys("A")
        H.settle()
      end)
      H.contains(H.log_lines(l), "✎ editing")
      H.answer(true, function()
        H.keys("A")
        H.settle()
      end)
    end,
  },
  {
    "git: e on HEAD or on the merge base explains instead of rebasing",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f3")
      H.keys("e")
      H.contains(table.concat(H.notes, "\n"), "is HEAD already")
      H.log_goto(l, "init")
      H.keys("e")
      H.contains(table.concat(H.notes, "\n"), "is the merge base")
      H.eq(nil, require("rift.ops").state(l.adapter))
    end,
  },
  {
    "git: the menu lists the commit's actions",
    function()
      local l = H.open_log(H.git_repo())
      local real = vim.ui.select
      local seen
      vim.ui.select = function(items, opts, cb)
        seen = vim.tbl_map(function(it)
          return opts.format_item(it)
        end, items)
        cb(nil)
      end
      H.keys(".")
      vim.ui.select = real
      H.ok(seen, "menu opened")
      H.contains(seen, "open its diff")
      H.contains(seen, "edit it")
      H.contains(seen, "copy commit id")
    end,
  },
  {
    "git: q closes the log and returns to the previous tab",
    function()
      local start = api.nvim_get_current_tabpage()
      local l = H.open_log(H.git_repo())
      api.nvim_set_current_win(l.win)
      H.keys("q")
      H.eq(nil, require("rift.log").get())
      H.eq(start, api.nvim_get_current_tabpage())
    end,
  },
  {
    "git: on trunk itself the log shows just the merge base",
    function()
      local dir = H.git_repo()
      git(dir, "stash -u -q && git checkout -q main")
      local l = H.open_log(dir)
      local lines = H.log_lines(l)
      H.contains(lines, "0 commits since origin/main")
      H.contains(lines, "main-2")
      H.contains(lines, "merge base")
    end,
  },
  {
    "git: history and pickers stay on the branch, with a way to widen",
    function()
      local dir = H.git_repo()
      vim.cmd("cd " .. dir)
      vim.cmd("RiftHistory src/app.lua")
      H.settle()
      local v = H.view()
      H.eq(1, #v.history.entries)
      H.contains(H.panel_lines(v), "1 commit since origin/main")
      api.nvim_set_current_win(v.wins.panel)
      H.keys("W")
      H.eq(2, #v.history.entries)
      H.keys("W")
      H.eq(1, #v.history.entries)
    end,
  },
}

if vim.fn.executable("jj") == 1 then
  vim.list_extend(cases, {
    {
      "jj: the graph starts at the fork point with trunk",
      function()
        local l = H.open_log(H.jj_repo())
        local lines = H.log_lines(l)
        H.not_contains(lines, "rift · jj")
        H.contains(require("rift.headerbar").text(), " 1 status   2 graph   3 bookmarks   4 op log ")
        H.contains(lines, "⎇ feature  4 commits since main")
        H.contains(lines, "init  merge base")
        H.contains(lines, "f3  feature")
        H.not_contains(lines, "main-2")
        H.ok(l:commit_at().wc, "cursor on @")
        H.contains(H.preview_lines(l), "M src/util.lua")
      end,
    },
    {
      "jj: the graph snapshots, finds the fork point and draws in one jj call",
      function()
        local dir = H.jj_repo()
        H.open_log(dir)
        H.write(dir, "src/util.lua", "return { a = 3 }\n")
        local calls = jj_calls(function()
          require("rift.log").get():refresh()
        end)
        local snaps = matching(calls, "^snap ")
        H.eq(1, #snaps, table.concat(calls, "\n"))
        H.ok(snaps[1]:match("ui%.graph%.style"), "the graph call is the one that snapshots: " .. snaps[1])
        H.eq(1, #matching(calls, "fork_point"), table.concat(calls, "\n"))
        local l = require("rift.log").get()
        H.contains(H.log_lines(l), "init  merge base")
        H.ok(l:commit_at().wc, "cursor on @")
        H.contains(H.preview_lines(l), "M src/util.lua")
      end,
    },
    {
      "jj: with no trunk the graph falls back to all of @'s history",
      function()
        local dir = H.jj_repo()
        jj(dir, "bookmark delete main")
        local l = H.open_log(dir)
        local lines = H.log_lines(l)
        H.contains(lines, "init")
        H.not_contains(lines, "merge base")
        H.ok(l:commit_at().wc, "cursor on @")
      end,
    },
    {
      "jj: the previews of your commits load with the graph, and moving through them runs no jj",
      function()
        local dir = H.jj_repo()
        H.write(dir, "notes.txt", "a\nb\n")
        local l = H.open_log(dir)
        local seen = {}
        local calls = jj_calls(function()
          for _ = 1, 4 do
            local c = l:commit_at()
            if c and not c.immutable then
              local lines = H.preview_lines(l)
              H.ok(lines[1]:find(c.short, 1, true), "the preview is of the commit under the cursor: " .. lines[1])
              H.ok(#lines > 3, "and it has loaded")
              seen[#seen + 1] = { id = c.id }
            end
            H.keys("j")
            l:preview_at_cursor() -- what CursorMoved does, after a short pause
            H.settle()
          end
        end)
        H.ok(#seen >= 2, "moved over at least two of your commits")
        H.eq({}, calls)
        -- The same as loading each preview on its own.
        local a = l.adapter
        for _, s in ipairs(seen) do
          local e = l.cache[s.id]
          H.eq(a:message(s.id), e.message)
          local files = a:changed_files(e.parent, s.id)
          local stats = a:stats(e.parent, s.id)
          for _, f in ipairs(files) do
            local st = stats[f.path] or {}
            f.added, f.removed, f.binary = st.added, st.removed, st.binary
          end
          H.eq(files, e.files)
        end
      end,
    },
    {
      "jj: e makes the commit @, edits land in it, C goes back",
      function()
        local dir = H.jj_repo()
        local l = H.open_log(dir)
        H.log_goto(l, "f1")
        H.keys("e")
        H.settle()
        H.eq("f1", jj(dir, "log --no-graph -r @ -T description"))
        local lines = H.log_lines(l)
        H.contains(lines, "✎ editing")
        H.contains(lines, "C done, back to")
        H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 3\nend\nreturn M\n")
        api.nvim_set_current_win(l.win)
        H.keys("C")
        H.settle()
        H.not_contains(H.log_lines(l), "editing")
        -- Back on the change you were on, with its edits; f1 has the new code.
        H.eq("", jj(dir, "log --no-graph -r @ -T description"))
        H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
        H.contains(jj(dir, "file show -r 'description(exact:\"f1\\n\")' src/app.lua"), "return 3")
        H.contains(H.read(dir, "src/app.lua"), "return 3")
      end,
    },
    {
      "jj: A undoes the edit and everything since, after asking",
      function()
        local dir = H.jj_repo()
        local before = jj(dir, "log --no-graph -r @ -T commit_id")
        local l = H.open_log(dir)
        H.log_goto(l, "f2")
        H.keys("e")
        H.settle()
        H.write(dir, "src/app.lua", "changed during the edit\n")
        local asked = H.answer(true, function()
          api.nvim_set_current_win(l.win)
          H.keys("A")
          H.settle()
        end)
        H.eq(1, #asked)
        H.eq(before, jj(dir, "log --no-graph -r @ -T commit_id"))
        H.contains(H.read(dir, "src/app.lua"), "return 2")
        H.not_contains(H.log_lines(l), "editing")
      end,
    },
    {
      "jj: leaving an edit by hand ends it, so A can't restore the old operation later",
      function()
        local dir = H.jj_repo()
        local l = H.open_log(dir)
        H.log_goto(l, "f1")
        H.keys("e")
        H.settle()
        H.contains(H.log_lines(l), "✎ editing")
        -- jj edit f3 by hand: f3 sits on top of f1 but was there before the edit.
        jj(dir, [[edit 'description(exact:"f3\n")']])
        require("rift.ops").refresh_all()
        H.settle()
        H.not_contains(H.log_lines(l), "editing")
        H.eq(0, vim.fn.filereadable(dir .. "/.jj/rift-edit.json"), "the edit record is gone")
        H.write(dir, "src/app.lua", "work after the edit\n")
        api.nvim_set_current_win(l.win)
        H.keys("A")
        H.settle()
        H.eq("f3", jj(dir, "log --no-graph -r @ -T 'description.first_line()'"))
        H.eq("work after the edit\n", H.read(dir, "src/app.lua"))
      end,
    },
    {
      "jj: a new change on top of the edited one keeps the edit, and C still goes back",
      function()
        local dir = H.jj_repo()
        local start = jj(dir, "log --no-graph -r @ -T change_id")
        local l = H.open_log(dir)
        H.log_goto(l, "f1")
        H.keys("e")
        H.settle()
        jj(dir, "new")
        require("rift.ops").refresh_all()
        H.settle()
        H.contains(H.log_lines(l), "✎ editing")
        api.nvim_set_current_win(l.win)
        H.keys("C")
        H.settle()
        H.eq(start, jj(dir, "log --no-graph -r @ -T change_id"), "back where it started")
      end,
    },
    {
      "jj: n starts a new change on top, u undoes it",
      function()
        local dir = H.jj_repo()
        local l = H.open_log(dir)
        H.log_goto(l, "f3")
        H.keys("n")
        H.settle()
        H.eq("f3", jj(dir, "log --no-graph -r @- -T description"))
        H.ok(l:commit_at().wc, "cursor follows the new @")
        api.nvim_set_current_win(l.win)
        H.keys("u")
        H.settle()
        H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      end,
    },
    {
      "jj: N inserts a new change after a commit, inside its chain",
      function()
        local dir = H.jj_repo()
        local l = H.open_log(dir)
        H.log_goto(l, "f1")
        H.keys("N")
        H.settle()
        H.eq("f1", jj(dir, "log --no-graph -r @- -T description"))
        H.eq("f2", jj(dir, "log --no-graph -r @+ -T description"), "f2 and up now sit on the new change")
        H.ok(l:commit_at().wc, "cursor follows the new @")
      end,
    },
    {
      "jj: p on a bookmark picks its whole branch in right after the commit under the cursor",
      function()
        local dir = H.jj_repo()
        -- other: two commits off main, not on trunk
        jj(dir, "new main -m o1")
        H.write(dir, "o.txt", "1\n")
        jj(dir, "new -m o2")
        H.write(dir, "o.txt", "2\n")
        jj(dir, "bookmark create other -r @")
        jj(dir, [[new 'description(exact:"f3\n")']])
        local l = H.open_log(dir)
        H.log_goto(l, "f1")
        local real = vim.ui.input
        vim.ui.input = function(_, cb)
          cb("other")
        end
        H.keys("p")
        vim.ui.input = real
        H.settle()
        -- f1 -> o1 -> o2 -> f2 -> f3 (copies of o1 and o2; the originals stay on other)
        H.eq("o2", jj(dir, [[log --no-graph -r 'description(exact:"f2\n")-' -T 'description.first_line()']]))
        H.eq("o1", jj(dir, [[log --no-graph -r 'description(exact:"f2\n")--' -T 'description.first_line()']]))
        H.eq("f1", jj(dir, [[log --no-graph -r 'description(exact:"f2\n")---' -T 'description.first_line()']]))
      end,
    },
    {
      "jj: p on a trunk commit refuses (it would rebase every branch on it)",
      function()
        local dir = H.jj_repo()
        H.bare_remote(dir, true)
        H.sh(dir, "git push -q origin main")
        local before = jj(dir, "op log -n 1 --no-graph -T id")
        local l = H.open_log(dir)
        H.log_goto(l, "init")
        H.ok(l:commit_at().immutable, "init is on trunk")
        local real = vim.ui.input
        vim.ui.input = function()
          error("asked for a commit to pick")
        end
        H.keys("p")
        vim.ui.input = real
        H.settle()
        H.contains(table.concat(H.notes, "\n"), "immutable")
        H.eq(before, jj(dir, "op log -n 1 --no-graph -T id"), "nothing changed")
      end,
    },
    {
      "jj: p with a bookmark whose commits are already after the target copies nothing",
      function()
        local dir = H.jj_repo()
        local l = H.open_log(dir)
        H.log_goto(l, "f1")
        local real = vim.ui.input
        vim.ui.input = function(_, cb)
          cb("feature")
        end
        H.keys("p")
        vim.ui.input = real
        H.settle()
        H.eq("1", jj(dir, [[log --no-graph -r 'description(exact:"f2\n")' -T '"x"' | wc -c | tr -d ' ']]))
        H.eq("f1", jj(dir, [[log --no-graph -r 'description(exact:"f2\n")-' -T 'description.first_line()']]))
        H.contains(table.concat(H.notes, "\n"), "has no commits")
      end,
    },
    {
      "jj: p on a full hash you don't have fetches it from the remote, then picks it in",
      function()
        local dir = H.jj_repo()
        local bare = H.bare_remote(dir, true)
        H.sh(dir, "git push -q origin main")
        local other = H.tmpdir("other")
        H.sh(other, "git clone -q " .. bare .. " c && cd c && git checkout -q -b theirs && echo fix > fix.txt && git add fix.txt && git commit -q -m their-fix && git push -q origin theirs")
        local hash = H.sh(other .. "/c", "git rev-parse HEAD")
        H.ok(not H.sh(dir, "jj log --no-graph -r " .. hash .. " -T commit_id 2>&1 || true"):match("^" .. hash), "not here yet")
        local l = H.open_log(dir)
        H.log_goto(l, "f1")
        local real = vim.ui.input
        vim.ui.input = function(_, cb)
          cb(hash)
        end
        H.keys("p")
        vim.ui.input = real
        H.settle()
        H.eq("their-fix", jj(dir, [[log --no-graph -r 'description(exact:"f2\n")-' -T 'description.first_line()']]))
        H.eq("", H.sh(dir, "git tag -l 'rift-pick-*'"), "the temporary tag is gone")
      end,
    },
    {
      "jj: enter on @ opens the working copy diff",
      function()
        local l = H.open_log(H.jj_repo())
        H.keys("<CR>")
        local v = H.view()
        H.eq({ "A notes.txt", "M src/util.lua" }, H.paths(v))
        H.contains(vim.wo[v.wins.right].winbar, "editable")
      end,
    },
  })
end

return cases
