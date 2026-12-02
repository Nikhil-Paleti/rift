local H = require("tests.helpers")
local api = vim.api

local function subjects(dir, range)
  return vim.split(H.sh(dir, "git log --format=%s " .. (range or "main..HEAD")), "\n")
end

local function jj_subjects(dir)
  return vim.split(H.sh(dir, "jj log --no-graph -r 'main..@-' -T 'description.first_line() ++ \"\\n\"' 2>/dev/null"), "\n")
end

local function with_select(pick, fn)
  local real = vim.ui.select
  vim.ui.select = function(items, opts, cb)
    for _, it in ipairs(items) do
      if opts.format_item(it):find(pick, 1, true) then
        return cb(it)
      end
    end
    error("no item matching " .. pick)
  end
  local ok, err = pcall(fn)
  vim.ui.select = real
  if not ok then
    error(err, 2)
  end
end

local function with_input(answer, fn)
  local real = vim.ui.input
  vim.ui.input = function(_, cb)
    cb(answer)
  end
  local ok, err = pcall(fn)
  vim.ui.input = real
  if not ok then
    error(err, 2)
  end
end

--- Answer vim.ui.input prompts with `answer`; returns the defaults they offered.
local function input_defaults(answer, fn)
  local real = vim.ui.input
  local defaults = {}
  vim.ui.input = function(opts, cb)
    defaults[#defaults + 1] = opts.default or ""
    cb(answer)
  end
  local ok, err = pcall(fn)
  vim.ui.input = real
  if not ok then
    error(err, 2)
  end
  return defaults
end

--- Replace the plan buffer's commit lines and apply it.
local function apply_plan(lines)
  local p = require("rift.plan").current
  H.ok(p, "plan opened")
  local all = api.nvim_buf_get_lines(p.buf, 0, -1, false)
  local comments = vim.tbl_filter(function(l)
    return l:match("^#") or l == ""
  end, all)
  api.nvim_buf_set_lines(p.buf, 0, -1, false, vim.list_extend(vim.deepcopy(lines), comments))
  api.nvim_set_current_win(p.win)
  vim.cmd("write")
  H.settle()
end

local function short(dir, subject, jj)
  if jj then
    return H.sh(dir, ("jj log --no-graph -r 'description(exact:\"%s\\n\")' -T 'change_id.shortest(8)' 2>/dev/null"):format(subject))
  end
  return H.sh(dir, ("git log --format=%%h --grep='^%s$' main..HEAD"):format(subject))
end

--- Select log rows `first`..`last` (subjects) in visual line mode and press `keys`.
local function visual(l, first, last, keys)
  local a, b = H.log_goto(l, first), H.log_goto(l, last)
  api.nvim_win_set_cursor(l.win, { math.min(a, b), 0 })
  H.keys("V" .. (math.abs(b - a) > 0 and (math.abs(b - a) .. "j") or "") .. keys)
end

local jj = vim.fn.executable("jj") == 1

return {
  -- git ----------------------------------------------------------------------------
  {
    "git: d rewords a commit below HEAD and keeps your working tree",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      H.keys("d")
      local ed = require("rift.editor").current
      H.ok(ed, "editor opened")
      H.eq("f2", api.nvim_buf_get_lines(ed.buf, 0, 1, false)[1])
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "f2: rename the guide" })
      H.keys("<Esc><C-s>")
      H.eq({ "f3", "f2: rename the guide", "f1" }, subjects(dir))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.eq("scratch\n", H.read(dir, "notes.txt"))
      H.contains(H.log_lines(l), "f2: rename the guide")
    end,
  },
  {
    "git: s squashes a commit into its parent, keeping the parent's message",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f3")
      H.keys("s")
      H.eq({ "f2", "f1" }, subjects(dir))
      H.eq("return 'new'", H.sh(dir, "git show HEAD:src/new.lua"))
    end,
  },
  {
    "git: s refuses to squash into the merge base",
    function()
      local dir = H.git_repo()
      local before = H.sh(dir, "git rev-parse HEAD")
      local l = H.open_log(dir)
      H.log_goto(l, "f1")
      H.keys("s")
      H.eq(before, H.sh(dir, "git rev-parse HEAD"))
      H.contains(table.concat(H.notes, "\n"), "on trunk")
    end,
  },
  {
    "git: x drops a commit after asking, and u undoes it",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      local asked = H.answer(true, function()
        H.keys("x")
      end)
      H.eq(1, #asked)
      H.eq({ "f3", "f1" }, subjects(dir))
      H.eq("line 1\nline 2\nline 3\nline 4\nline 5", H.sh(dir, "git show HEAD:docs/guide.md"))
      asked = H.answer(true, function()
        H.keys("u")
      end)
      H.contains(asked[1], "rebase")
      H.eq({ "f3", "f2", "f1" }, subjects(dir))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
    end,
  },
  {
    "git: r rebases the branch onto another ref",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f1")
      with_select("origin/main", function()
        H.keys("r")
      end)
      H.eq({ "f3", "f2", "f1" }, subjects(dir, "origin/main..HEAD"))
      H.eq(H.sh(dir, "git rev-parse origin/main"), H.sh(dir, "git merge-base HEAD origin/main"))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
    end,
  },
  {
    "git: b makes a branch at the commit",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      with_input("topic", function()
        H.keys("b")
      end)
      H.eq(H.sh(dir, "git rev-parse HEAD~1"), H.sh(dir, "git rev-parse topic"))
      H.eq("feature", H.sh(dir, "git branch --show-current"))
    end,
  },
  {
    "git: b on a commit above a branch offers that branch, and Enter moves it up",
    function()
      local dir = H.git_repo()
      H.sh(dir, "git branch -q topic HEAD~1 && git checkout -q --detach && git commit -q --allow-empty -m f4")
      local l = H.open_log(dir)
      H.log_goto(l, "f4")
      -- feature is nearer than topic.
      local defaults
      local asked = H.answer(true, function()
        defaults = input_defaults("feature", function()
          H.keys("b")
        end)
      end)
      H.eq({ "feature" }, defaults)
      H.eq(1, #asked, "moving an existing branch still asks")
      H.eq(H.sh(dir, "git rev-parse HEAD"), H.sh(dir, "git rev-parse feature"))
      -- Nothing below f1 is off trunk: the prompt starts empty.
      H.log_goto(l, "f1")
      H.eq({ "" }, input_defaults(nil, function()
        H.keys("b")
      end))
    end,
  },
  {
    "git: the plan reorders the branch in one rebase",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.keys("P")
      local p = require("rift.plan").current
      H.eq({ "f3", "f2", "f1" }, vim.tbl_map(function(c)
        return c.subject
      end, p.commits))
      -- The plan opens above the graph's hint bar, not under it.
      local lowest, row = nil, -1
      for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local r = vim.api.nvim_win_get_position(w)[1]
        if r > row then
          lowest, row = w, r
        end
      end
      H.eq(require("rift.hintbar").win(), lowest, "the bar is the lowest window")
      apply_plan({ "pick " .. short(dir, "f2"), "pick " .. short(dir, "f3"), "pick " .. short(dir, "f1") })
      H.eq({ "f2", "f3", "f1" }, subjects(dir))
      H.eq(nil, require("rift.plan").current)
      H.eq(1, #vim.split(H.sh(dir, "git reflog -n 1 --format=%gs feature"), "\n"))
      H.contains(H.sh(dir, "git reflog -n 1 --format=%gs feature"), "rebase")
    end,
  },
  {
    "git: the plan folds with fixup and drops a deleted line",
    function()
      local dir = H.git_repo()
      H.open_log(dir)
      H.keys("P")
      local asked = H.answer(true, function()
        apply_plan({ "fixup " .. short(dir, "f2"), "pick " .. short(dir, "f1") })
      end)
      H.contains(asked[1], short(dir, "f3"))
      H.eq({ "f1" }, subjects(dir))
      H.eq("line 1\nline 2\nline 3\nline 4\nline 5", H.sh(dir, "git show HEAD:docs/manual.md"))
      H.eq("", H.sh(dir, "git ls-tree --name-only HEAD src/new.lua"))
    end,
  },
  {
    "git: the plan rejects a fixup with nothing below it",
    function()
      local dir = H.git_repo()
      local before = H.sh(dir, "git rev-parse HEAD")
      H.open_log(dir)
      H.keys("P")
      apply_plan({ "pick " .. short(dir, "f3"), "pick " .. short(dir, "f2"), "fixup " .. short(dir, "f1") })
      H.ok(require("rift.plan").current, "plan stays open")
      H.eq(before, H.sh(dir, "git rev-parse HEAD"))
      H.contains(table.concat(H.notes, "\n"), "nothing below it")
    end,
  },
  {
    "git: plan reword takes a new subject from its line, and keeps the body",
    function()
      local dir = H.git_repo()
      H.sh(dir, "git commit -q --amend -m 'f3' -m 'the body'")
      H.open_log(dir)
      H.keys("P")
      apply_plan({ "pick " .. short(dir, "f3"), "reword " .. short(dir, "f2") .. " f2 renamed", "pick " .. short(dir, "f1") })
      H.eq({ "f3", "f2 renamed", "f1" }, subjects(dir))
      H.eq("f3\n\nthe body", H.sh(dir, "git log -1 --format=%B"))
    end,
  },
  {
    "git: plan reword with the subject unchanged opens the editor, then applies",
    function()
      local dir = H.git_repo()
      H.open_log(dir)
      H.keys("P")
      apply_plan({ "r " .. short(dir, "f3"), "pick " .. short(dir, "f2"), "pick " .. short(dir, "f1") })
      local ed = require("rift.editor").current
      H.ok(ed, "the message editor opened")
      H.eq({ "f3", "f2", "f1" }, subjects(dir))
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "f3 from the editor" })
      api.nvim_set_current_win(ed.win)
      H.keys("<Esc><C-s>")
      H.settle()
      H.eq({ "f3 from the editor", "f2", "f1" }, subjects(dir))
      H.eq(nil, require("rift.plan").current)
    end,
  },
  {
    "git: plan squash joins both messages; edit stops the rebase there",
    function()
      local dir = H.git_repo()
      H.open_log(dir)
      H.keys("P")
      apply_plan({ "squash " .. short(dir, "f3"), "pick " .. short(dir, "f2"), "edit " .. short(dir, "f1") })
      H.contains(table.concat(H.notes, "\n"), "to edit")
      H.contains(H.sh(dir, "git status"), "rebase in progress")
      H.keys("C")
      H.settle()
      H.not_contains(H.sh(dir, "git status"), "rebase in progress")
      H.eq({ "f2", "f1" }, subjects(dir))
      H.eq("f2\n\nf3", H.sh(dir, "git log -1 --format=%B"))
    end,
  },
  {
    "plan preview: shows the result as you edit",
    function()
      local dir = H.git_repo()
      H.open_log(dir)
      H.keys("P")
      local p = require("rift.plan").current
      H.ok(p.preview_win and api.nvim_win_is_valid(p.preview_win), "preview open")
      local function text()
        return table.concat(api.nvim_buf_get_lines(p.preview_buf, 0, -1, false), "\n")
      end
      H.contains(text(), "nothing to change yet")
      api.nvim_set_current_win(p.win)
      api.nvim_win_set_cursor(p.win, { 1, 0 })
      H.keys("gs")
      H.keys("j")
      H.keys("gr")
      local l2 = api.nvim_buf_get_lines(p.buf, 1, 2, false)[1]
      api.nvim_buf_set_lines(p.buf, 1, 2, false, { (l2:gsub("f2$", "f2 better")) })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = p.buf })
      H.contains(text(), "✎ f2 better  + f3")
      H.contains(text(), "one rebase")
      H.keys("gd")
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = p.buf })
      H.contains(text(), "f1  + f3")
      H.contains(text(), "f2 dropped")
      H.keys("j")
      H.keys("gs")
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = p.buf })
      H.contains(text(), " f1 is a squash with nothing below")
      H.keys("q")
      H.eq(nil, require("rift.plan").current)
      H.ok(not api.nvim_win_is_valid(p.preview_win), "preview closed with it")
    end,
  },
  {
    "git: w rewords like d, r stays rebase; P starts the plan on the graph's commit",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      H.keys("w")
      local ed = require("rift.editor").current
      H.ok(ed, "w opened the message editor")
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "f2 via w" })
      H.keys("<Esc><C-s>")
      H.settle()
      H.eq({ "f3", "f2 via w", "f1" }, subjects(dir))
      H.eq("rebase", require("rift.config").options.keymaps.log.r)
      api.nvim_set_current_win(l.win)
      H.log_goto(l, "f1")
      H.keys("P")
      local p = require("rift.plan").current
      H.contains(api.nvim_get_current_line(), "f1")
      H.eq(p.win, api.nvim_get_current_win())
    end,
  },
  {
    "git: c cherry-picks a commit from another branch onto HEAD, and u undoes it",
    function()
      local dir = H.git_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      local head = H.sh(dir, "git rev-parse HEAD")
      H.keys("c")
      H.eq(head, H.sh(dir, "git rev-parse HEAD"))
      H.contains(table.concat(H.notes, "\n"), "already on your branch")
      with_input("HEAD..main", function()
        H.keys("/")
      end)
      H.log_goto(l, "main-2")
      H.keys("c")
      H.eq({ "main-2", "f3", "f2", "f1" }, subjects(dir))
      H.eq("# demo\n\nmain moved on", H.sh(dir, "git show HEAD:README.md"))
      H.eq("feature", H.sh(dir, "git branch --show-current"))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.eq("scratch\n", H.read(dir, "notes.txt"))
      H.eq(nil, require("rift.ops").state(l.adapter))
      local asked = H.answer(true, function()
        H.keys("u")
      end)
      H.eq(1, #asked)
      H.eq({ "f3", "f2", "f1" }, subjects(dir))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
    end,
  },
  {
    "git: c stops on a conflict like a rebase; resolve, stage, C finishes",
    function()
      local dir = H.git_repo()
      -- On main, a commit that changes the line f1 changed on feature.
      H.sh(dir, "git stash -q -u && git checkout -q main")
      H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 3\nend\nreturn M\n")
      H.sh(dir, "git commit -qam main-3 && git checkout -q feature && git stash pop -q")
      local l = H.open_log(dir)
      with_input("HEAD..main", function()
        H.keys("/")
      end)
      H.log_goto(l, "main-3")
      H.keys("c")
      local st = require("rift.ops").state(l.adapter)
      H.ok(st, "the pick stopped")
      H.eq(1, st.conflicts)
      H.contains(table.concat(H.notes, "\n"), "cherry-pick stopped on 1 conflicted file")
      H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 3\nend\nreturn M\n")
      H.sh(dir, "git add src/app.lua")
      api.nvim_set_current_win(l.win)
      H.keys("C")
      H.eq(nil, require("rift.ops").state(l.adapter))
      H.eq({ "main-3", "f3", "f2", "f1" }, subjects(dir))
      H.contains(H.sh(dir, "git show HEAD:src/app.lua"), "return 3")
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
    end,
  },
  {
    "git: A aborts a conflicted cherry-pick and puts your work back",
    function()
      local dir = H.git_repo()
      H.sh(dir, "git stash -q -u && git checkout -q main")
      H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 3\nend\nreturn M\n")
      H.sh(dir, "git commit -qam main-3 && git checkout -q feature && git stash pop -q")
      local head = H.sh(dir, "git rev-parse HEAD")
      local l = H.open_log(dir)
      with_input("HEAD..main", function()
        H.keys("/")
      end)
      H.log_goto(l, "main-3")
      H.keys("c")
      H.ok(require("rift.ops").state(l.adapter), "the pick stopped")
      api.nvim_set_current_win(l.win)
      H.answer(true, function()
        H.keys("A")
      end)
      H.eq(nil, require("rift.ops").state(l.adapter))
      H.eq(head, H.sh(dir, "git rev-parse HEAD"))
      H.eq("feature", H.sh(dir, "git branch --show-current"))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
    end,
  },
  {
    "git: c on a commit whose change is already here picks nothing",
    function()
      local dir = H.git_repo()
      -- A commit on main that makes the same change f3 made.
      H.sh(dir, "git stash -q -u && git checkout -q main")
      H.write(dir, "src/new.lua", "return 'new'\n")
      H.sh(dir, "git add -A && git commit -qm same-as-f3 && git checkout -q feature && git stash pop -q")
      local head = H.sh(dir, "git rev-parse HEAD")
      local l = H.open_log(dir)
      with_input("HEAD..main", function()
        H.keys("/")
      end)
      H.log_goto(l, "same-as-f3")
      H.keys("c")
      H.eq(head, H.sh(dir, "git rev-parse HEAD"))
      H.eq(nil, require("rift.ops").state(l.adapter))
      H.contains(table.concat(H.notes, "\n"), "already applied")
    end,
  },
  {
    "git: p with a merge commit's hash says rift only picks plain commits",
    function()
      local dir = H.git_repo()
      H.sh(dir, "git stash -q -u && git checkout -q main && git checkout -q -b side")
      H.write(dir, "side.txt", "side\n")
      H.sh(dir, "git add -A && git commit -qm side && git checkout -q main && git merge -q --no-ff side -m merged")
      local merge = H.sh(dir, "git rev-parse HEAD")
      H.sh(dir, "git checkout -q feature && git stash pop -q")
      local head = H.sh(dir, "git rev-parse HEAD")
      local l = H.open_log(dir)
      H.log_goto(l, "f3")
      with_input(merge, function()
        H.keys("p")
      end)
      H.settle()
      H.eq(head, H.sh(dir, "git rev-parse HEAD"))
      H.eq(nil, require("rift.ops").state(l.adapter))
      H.contains(table.concat(H.notes, "\n"), "is a merge")
    end,
  },
  {
    "git: c on a visual selection picks several commits, oldest first, and u undoes them together",
    function()
      local dir = H.git_repo()
      H.sh(dir, "git stash -q -u && git checkout -q main")
      H.write(dir, "a.txt", "a\n")
      H.sh(dir, "git add a.txt && git commit -qm main-3")
      H.write(dir, "b.txt", "b\n")
      H.sh(dir, "git add b.txt && git commit -qm main-4 && git checkout -q feature && git stash pop -q")
      local l = H.open_log(dir)
      with_input("HEAD..main", function()
        H.keys("/")
      end)
      visual(l, "main-4", "main-3", "c")
      H.eq({ "main-4", "main-3", "f3", "f2", "f1" }, subjects(dir))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.contains(table.concat(H.notes, "\n"), "picked 2 commits")
      H.answer(true, function()
        H.keys("u")
      end)
      H.eq({ "f3", "f2", "f1" }, subjects(dir))
    end,
  },
  -- jj ----------------------------------------------------------------------------
  {
    "jj: d describes any change, s squashes, x abandons",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      H.keys("d")
      local ed = require("rift.editor").current
      api.nvim_buf_set_lines(ed.buf, 0, 1, false, { "f2 described" })
      H.keys("<Esc><C-s>")
      H.eq({ "f3", "f2 described", "f1" }, jj_subjects(dir))
      H.log_goto(l, "f3")
      H.keys("s")
      H.eq({ "f2 described", "f1" }, jj_subjects(dir))
      H.eq("return 'new'", H.sh(dir, "jj file show -r @- src/new.lua 2>/dev/null"))
      H.log_goto(l, "f1")
      H.answer(true, function()
        H.keys("x")
      end)
      H.eq({ "f2 described" }, jj_subjects(dir))
    end,
  },
  {
    "jj: the plan reorders, and u undoes all of it at once",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      local l = H.open_log(dir)
      H.keys("P")
      local p = require("rift.plan").current
      local wc = p.commits[1]
      H.ok(wc.wc, "@ is in the plan")
      apply_plan({
        "pick " .. wc.short,
        "pick " .. short(dir, "f1", true),
        "fixup " .. short(dir, "f2", true),
        "pick " .. short(dir, "f3", true),
      })
      H.eq({ "f1", "f3" }, jj_subjects(dir))
      H.eq("line 1\nline 2\nline 3\nline 4\nline 5", H.sh(dir, "jj file show -r @-- docs/manual.md 2>/dev/null"))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.keys("u")
      H.eq({ "f3", "f2", "f1" }, jj_subjects(dir))
    end,
  },
  {
    "jj: plan reword and squash describe and fold; edit makes it @",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      H.open_log(dir)
      H.keys("P")
      local p = require("rift.plan").current
      local wc = p.commits[1]
      apply_plan({
        "pick " .. wc.short,
        "squash " .. short(dir, "f3", true),
        "reword " .. short(dir, "f2", true) .. " f2 renamed",
        "edit " .. short(dir, "f1", true),
      })
      H.eq("f1", H.sh(dir, "jj log --no-graph -r @ -T description 2>/dev/null"))
      H.eq("f2 renamed\n\nf3", H.sh(dir, "jj log --no-graph -r 'description(substring:\"f2 renamed\")' -T description 2>/dev/null"))
      H.eq("return 'new'", H.sh(dir, "jj file show -r 'description(substring:\"f2 renamed\")' src/new.lua 2>/dev/null"))
    end,
  },
  {
    "jj: the plan allows one edit",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      H.open_log(dir)
      H.keys("P")
      local p = require("rift.plan").current
      apply_plan({ "pick " .. p.commits[1].short, "edit " .. short(dir, "f3", true), "pick " .. short(dir, "f2", true), "edit " .. short(dir, "f1", true) })
      H.ok(require("rift.plan").current, "plan stays open")
      H.contains(table.concat(H.notes, "\n"), "one change at a time")
    end,
  },
  {
    "jj: b sets a bookmark and r rebases onto main",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      with_input("topic", function()
        H.keys("b")
      end)
      H.eq("f2", H.sh(dir, "jj log --no-graph -r topic -T description 2>/dev/null"))
      H.log_goto(l, "f1")
      with_select("main", function()
        H.keys("r")
      end)
      H.eq("main-2", H.sh(dir, "jj log --no-graph -r 'description(exact:\"f1\\n\")-' -T description 2>/dev/null"))
    end,
  },
  {
    "jj: b on a change with no bookmark offers the nearest one below it, and Enter moves it up",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      H.sh(dir, "jj bookmark create early -r 'description(exact:\"f1\\n\")' 2>/dev/null")
      local l = H.open_log(dir)
      local at = H.sh(dir, "jj log --no-graph -r @ -T commit_id 2>/dev/null")
      H.log_goto(l, l.rows[1].commit.subject)
      H.eq(at, l:commit_at().id, "on @")
      -- feature (on f3, right below @) wins over early (on f1).
      H.eq({ "feature" }, input_defaults("feature", function()
        H.keys("b")
      end))
      H.eq(H.sh(dir, "jj log --no-graph -r @ -T change_id 2>/dev/null"), H.sh(dir, "jj log --no-graph -r feature -T change_id 2>/dev/null"))
      -- A change with its own bookmark still offers that one.
      H.log_goto(l, "f1")
      H.eq({ "early" }, input_defaults(nil, function()
        H.keys("b")
      end))
      -- Nothing off trunk below f1: the prompt starts empty.
      H.sh(dir, "jj bookmark delete early 2>/dev/null")
      l:refresh()
      H.settle()
      H.log_goto(l, "f1")
      H.eq({ "" }, input_defaults(nil, function()
        H.keys("b")
      end))
    end,
  },
  {
    "jj: S edits the change and opens the status view on it",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f3")
      H.keys("S")
      local v = H.view()
      H.ok(v and v.mode == "status", "status opened")
      H.eq("f3", H.sh(dir, "jj log --no-graph -r @ -T description 2>/dev/null"))
      H.contains(vim.tbl_map(function(f)
        return f.section .. " " .. f.path
      end, v.files), "wc src/new.lua")
    end,
  },
  {
    "jj: c duplicates a change under @, and u undoes it",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      local l = H.open_log(dir)
      H.log_goto(l, "f2")
      local op = H.sh(dir, "jj op log -n 1 --no-graph -T id 2>/dev/null")
      H.keys("c")
      H.eq(op, H.sh(dir, "jj op log -n 1 --no-graph -T id 2>/dev/null"))
      H.contains(table.concat(H.notes, "\n"), "already below @")
      with_input("main", function()
        H.keys("/")
      end)
      H.log_goto(l, "main-2")
      H.keys("c")
      H.eq("main-2", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.eq("f3", H.sh(dir, "jj log --no-graph -r @-- -T description 2>/dev/null"))
      H.eq("main-2", H.sh(dir, "jj log --no-graph -r main -T description 2>/dev/null"))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.eq("# demo\n\nmain moved on\n", H.read(dir, "README.md"))
      H.keys("u")
      H.eq("f3", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.eq("# demo\n", H.read(dir, "README.md"))
    end,
  },
  {
    "jj: c with a conflict says how to resolve it",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      -- On main, a change to the line f1 changed.
      local wc = H.sh(dir, "jj log --no-graph -r @ -T change_id 2>/dev/null")
      H.sh(dir, "jj new main 2>/dev/null")
      H.write(dir, "src/app.lua", "local M = {}\nfunction M.run()\n  return 3\nend\nreturn M\n")
      H.sh(dir, "jj commit -m main-3 2>/dev/null && jj abandon @ 2>/dev/null && jj edit " .. wc .. " 2>/dev/null")
      local l = H.open_log(dir)
      l.revs = "children(main)"
      l:refresh()
      H.settle()
      H.log_goto(l, "main-3")
      H.keys("c")
      H.eq("main-3", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.eq("true", H.sh(dir, "jj log --no-graph -r @- -T conflict 2>/dev/null"))
      H.contains(table.concat(H.notes, "\n"), "with conflicts")
    end,
  },
  {
    "jj: c on a visual selection stacks the copies under @, and u undoes them together",
    function()
      if not jj then
        return
      end
      local dir = H.jj_repo()
      local wc = H.sh(dir, "jj log --no-graph -r @ -T change_id 2>/dev/null")
      H.sh(dir, "jj new main 2>/dev/null")
      H.write(dir, "a.txt", "a\n")
      H.sh(dir, "jj commit -m main-3 2>/dev/null")
      H.write(dir, "b.txt", "b\n")
      H.sh(dir, "jj commit -m main-4 2>/dev/null && jj abandon @ 2>/dev/null && jj edit " .. wc .. " 2>/dev/null")
      local l = H.open_log(dir)
      l.revs = "main::"
      l:refresh()
      H.settle()
      visual(l, "main-4", "main-3", "c")
      H.eq("main-4", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.eq("main-3", H.sh(dir, "jj log --no-graph -r @-- -T description 2>/dev/null"))
      H.eq("f3", H.sh(dir, "jj log --no-graph -r @--- -T description 2>/dev/null"))
      H.eq("return { a = 2 }\n", H.read(dir, "src/util.lua"))
      H.keys("u")
      H.eq("f3", H.sh(dir, "jj log --no-graph -r @- -T description 2>/dev/null"))
      H.ok(not vim.uv.fs_stat(dir .. "/a.txt"), "a.txt gone again")
    end,
  },
}
