local H = require("tests.helpers")
local api = vim.api
local conflict = require("rift.conflict")

local function git(dir, cmd)
  return H.sh(dir, "git " .. cmd)
end

local function jj(dir, cmd)
  return H.sh(dir, "jj --no-pager --color=never " .. cmd .. " 2>/dev/null")
end

local APP = "local M = {}\nfunction M.run()\n  return %s\nend\nreturn M\n"
local UTIL = "return { a = %s }\n"

--- A git repo stopped on a merge conflict in src/app.lua: main says 3, feature says 2.
local function git_merge_conflict()
  local dir = H.git_repo()
  git(dir, "checkout -q -- . && git clean -qfd && git checkout -q main")
  H.write(dir, "src/app.lua", APP:format("3"))
  git(dir, "commit -qam main-3")
  H.sh(dir, "git merge -q feature >/dev/null 2>&1 || true")
  return dir
end

local function result(v)
  return api.nvim_buf_get_lines(api.nvim_win_get_buf(v.wins.right), 0, -1, false)
end

local function in_result(v)
  api.nvim_set_current_win(v.wins.right)
end

local cases = {
  {
    "parse: git, diff3 and both jj marker styles",
    function()
      local cs = conflict.parse({ "a", "<<<<<<< HEAD", "x", "||||||| base", "o", "=======", "y", ">>>>>>> feat", "z" })
      H.eq(1, #cs)
      H.eq({ 2, 8, "git" }, { cs[1].start, cs[1].stop, cs[1].style })
      H.eq({ "HEAD", "feat" }, { cs[1].sides[1].label, cs[1].sides[2].label })
      H.eq({ "o" }, cs[1].base)
      local lines = { "a", "<<<<<<< Conflict 1 of 1", "%%%%%%% Changes from base to side #1", "-b", "+B1", "+++++++ Contents of side #2", "B2", ">>>>>>> Conflict 1 of 1 ends", "c" }
      cs = conflict.parse(lines)
      H.eq({ "B1" }, cs[1].sides[1].lines)
      H.eq({ "B2" }, cs[1].sides[2].lines)
      H.eq({ "side #1", "side #2" }, { cs[1].sides[1].label, cs[1].sides[2].label })
      H.eq({ "a", "B1", "c" }, conflict.resolve_all(lines, cs, "ours"))
      H.eq({ "a", "B1", "B2", "c" }, conflict.resolve_all(lines, cs, "both"))
      H.eq({ "a", "c" }, conflict.resolve_all(lines, cs, "none"))
      cs = conflict.parse({ "<<<<<<< Conflict 1 of 1", "+++++++ Contents of side #1", "s1", "------- Contents of base", "b", "+++++++ Contents of side #2", "s2", ">>>>>>> Conflict 1 of 1 ends" })
      H.eq({ "s1" }, cs[1].sides[1].lines)
      H.eq({ "s2" }, cs[1].sides[2].lines)
      H.eq({ "b" }, cs[1].base)
      -- Newer jj names the commits instead of "side #N"; the diff's "to:" line names it.
      cs = conflict.parse({
        "<<<<<<< conflict 1 of 1",
        '%%%%%%% diff from: qtpltswp 9823776e "init" (parents of rebased revision)',
        '\\\\\\\\\\\\\\        to: mrtutmsk 2a4cec13 "main-3" (rebase destination)',
        "-return 1",
        "+return 3",
        '+++++++ ptmuyvqs a0ac0412 "f1" (rebased revision)',
        "return 2",
        ">>>>>>> conflict 1 of 1 ends",
      })
      H.eq({ 'mrtutmsk "main-3"', 'ptmuyvqs "f1"' }, { cs[1].sides[1].label, cs[1].sides[2].label })
      H.eq({ "return 3" }, cs[1].sides[1].lines)
      H.eq({ "return 2" }, cs[1].sides[2].lines)
      -- Longer markers, and lines that only look like markers inside them.
      cs = conflict.parse({ "<<<<<<<<<<< x", "======= not a marker", "===========", "y", ">>>>>>>>>>> z", "<<<<<<< unclosed" })
      H.eq(1, #cs)
      H.eq({ "======= not a marker" }, cs[1].sides[1].lines)
    end,
  },
  {
    "git merge: three panes; ct takes theirs, gr marks it resolved",
    function()
      local dir = git_merge_conflict()
      local v = H.status(dir)
      H.contains(H.panel_lines(v), "Conflicts 1")
      H.eq(1, v.files[1].conflicts)
      H.ok(v.wins.theirs and api.nvim_win_is_valid(v.wins.theirs), "the theirs pane is open")
      H.contains(H.buf_text(v.wins.left), "return 3")
      H.not_contains(H.buf_text(v.wins.left), "<<<<<<<")
      H.contains(H.buf_text(v.wins.theirs), "return 2")
      H.contains(table.concat(result(v), "\n"), "<<<<<<< HEAD")
      H.contains(vim.wo[v.wins.left].winbar, "ours")
      H.contains(vim.wo[v.wins.theirs].winbar, "theirs")
      H.contains(vim.wo[v.wins.right].winbar, "1 conflict")
      H.ok(api.nvim_win_get_cursor(v.wins.right)[1] == 3, "the cursor starts on the conflict")
      local marks = api.nvim_buf_get_extmarks(api.nvim_win_get_buf(v.wins.right), conflict.ns, 0, -1, { details = true })
      H.eq(true, #marks > 0)
      -- The keys on the conflict use the same words as the hint bar and the help.
      local hint = {}
      for _, m in ipairs(marks) do
        for _, chunk in ipairs(m[4].virt_text or {}) do
          hint[#hint + 1] = chunk[1]
        end
      end
      H.contains(table.concat(hint), "neither")
      H.not_contains(table.concat(hint), "none")
      in_result(v)
      H.keys("ct")
      H.eq(vim.split(APP:format("2"), "\n", { trimempty = true }), result(v))
      H.contains(vim.wo[v.wins.right].winbar, "resolved · gr")
      H.eq(H.buf_text(v.wins.left), H.buf_text(v.wins.right))
      H.keys("gr")
      H.contains(H.notes, "resolved app.lua · no conflicts left, c commits the merge")
      H.eq(APP:format("2"), H.read(dir, "src/app.lua"))
      H.eq("", git(dir, "diff --name-only --diff-filter=U"))
      H.not_contains(H.panel_lines(v), "Conflicts")
      H.ok(not v.wins.theirs, "back to two panes")
    end,
  },
  {
    "the panel has conflict keys only while a file is conflicted, so c never waits",
    function()
      local status = require("rift.status")
      local function map(v, lhs)
        return api.nvim_buf_call(v.panel_buf, function()
          return vim.fn.maparg(lhs, "n", false, true)
        end)
      end
      local function groups(v)
        local out = {}
        for _, g in ipairs(status.help_groups(v)) do
          out[g[1]] = g[2]
        end
        return out
      end
      local v = H.status(H.git_repo())
      H.eq(1, map(v, "c").nowait, "c commits at once")
      H.eq(vim.empty_dict(), map(v, "co"))
      H.eq(vim.empty_dict(), map(v, "]x"))
      H.eq(nil, groups(v).Conflicts)
      H.not_contains(groups(v).Commits, "finish")
      H.not_contains(groups(v).Commits, "abort")
      H.eq("", map(v, "L").rhs:gsub("<Nop>", "")) -- 2 is the graph; L can't switch the panel's buffer
      vim.cmd("RiftClose")

      v = H.status(git_merge_conflict())
      H.eq(0, map(v, "c").nowait, "c waits for co / ct / cb / c0")
      H.eq("rift: ours", map(v, "co").desc)
      H.ok(groups(v).Conflicts, "help lists the conflict keys")
      H.not_contains(groups(v).Commits, "finish") -- C / A are for rebases and edits, not merges
    end,
  },
  {
    "git: co, ]x and gr work from the panel too, without leaving it",
    function()
      local dir = git_merge_conflict()
      local v = H.status(dir)
      api.nvim_set_current_win(v.wins.panel)
      H.keys("co")
      H.eq(v.wins.panel, api.nvim_get_current_win())
      H.eq(vim.split(APP:format("3"), "\n", { trimempty = true }), result(v))
      H.goto_row(v, "app.lua")
      H.keys("gr")
      H.eq("", git(dir, "diff --name-only --diff-filter=U"))
      H.eq(APP:format("3"), H.read(dir, "src/app.lua"))
    end,
  },
  {
    "git merge: ]x goes on to the next conflicted file; gr counts what's left",
    function()
      local dir = H.git_repo()
      git(dir, "checkout -q -- . && git clean -qfd")
      H.write(dir, "src/util.lua", UTIL:format("9"))
      git(dir, "commit -qam f4 && git checkout -q main")
      H.write(dir, "src/app.lua", APP:format("3"))
      H.write(dir, "src/util.lua", UTIL:format("3"))
      git(dir, "commit -qam main-3")
      H.sh(dir, "git merge -q feature >/dev/null 2>&1 || true")
      local v = H.status(dir)
      H.contains(H.panel_lines(v), "Conflicts 2")
      H.contains(vim.wo[v.wins.right].winbar, "app.lua")
      in_result(v)
      H.keys("]x")
      H.contains(vim.wo[v.wins.right].winbar, "util.lua")
      H.keys("[x")
      H.contains(vim.wo[v.wins.right].winbar, "app.lua")
      in_result(v)
      H.keys("cb")
      H.contains(table.concat(result(v), "\n"), "return 3\n  return 2")
      H.keys("gr")
      H.contains(H.notes, "resolved app.lua · 1 to go")
      H.contains(H.panel_lines(v), "Conflicts 1")
      H.contains(vim.wo[v.wins.right].winbar, "util.lua")
      in_result(v)
      local asked = H.answer(false, function()
        H.keys("gr")
      end)
      H.contains(asked[1], "util.lua still has 1 conflict")
      H.contains(git(dir, "diff --name-only --diff-filter=U"), "src/util.lua")
    end,
  },
  {
    "git rebase: gr on the last conflicted file continues the rebase",
    function()
      local dir = H.git_repo()
      git(dir, "checkout -q -- . && git clean -qfd && git checkout -q main")
      H.write(dir, "src/app.lua", APP:format("3"))
      git(dir, "commit -qam main-3 && git checkout -q feature")
      H.sh(dir, "git -c core.editor=true rebase main >/dev/null 2>&1 || true")
      local v = H.status(dir)
      H.contains(H.panel_lines(v), "rebase stopped")
      in_result(v)
      H.keys("ct")
      H.keys("gr")
      H.settle()
      H.contains(H.notes, "continuing the rebase")
      H.not_contains(git(dir, "status"), "rebase in progress")
      H.eq("f3\nf2\nf1\nmain-3", git(dir, "log --format=%s -4"))
      H.eq(APP:format("2"), git(dir, "show HEAD~2:src/app.lua") .. "\n")
    end,
  },
  {
    "git: ]x and [x move between conflicts in a file; s in the panel marks it resolved",
    function()
      local dir = git_merge_conflict()
      H.write(dir, "src/app.lua", table.concat({
        "<<<<<<< HEAD",
        "one",
        "=======",
        "uno",
        ">>>>>>> feature",
        "between",
        "<<<<<<< HEAD",
        "two",
        "=======",
        "dos",
        ">>>>>>> feature",
        "",
      }, "\n"))
      local v = H.status(dir)
      H.eq(2, v.files[1].conflicts)
      in_result(v)
      H.eq(1, api.nvim_win_get_cursor(v.wins.right)[1])
      H.keys("]x")
      H.eq(7, api.nvim_win_get_cursor(v.wins.right)[1])
      H.keys("[x")
      H.eq(1, api.nvim_win_get_cursor(v.wins.right)[1])
      H.keys("c0")
      -- Taking a side moves on to the next conflict.
      H.eq(2, api.nvim_win_get_cursor(v.wins.right)[1])
      H.eq({ "between", "<<<<<<< HEAD", "two", "=======", "dos", ">>>>>>> feature" }, result(v))
      H.keys("ct")
      H.eq({ "between", "dos" }, result(v))
      vim.cmd("silent write")
      H.goto_row(v, "app.lua")
      H.keys("s")
      H.eq("", git(dir, "diff --name-only --diff-filter=U"))
      H.contains(git(dir, "diff --cached src/app.lua"), "+dos")
    end,
  },
  {
    "jj: a conflicted @ opens in three panes; ct resolves, gr checks it",
    function()
      local dir = H.jj_repo()
      -- f1 changed app.lua to `return 2`; make main say 3 and rebase onto it.
      jj(dir, "new main")
      H.write(dir, "src/app.lua", APP:format("3"))
      jj(dir, "commit -m main-3")
      jj(dir, "bookmark set main -r @-")
      jj(dir, "rebase -s 'description(substring:\"f1\")' -d main")
      jj(dir, "new feature")
      H.contains(jj(dir, "resolve --list"), "src/app.lua")
      local v = H.status(dir)
      H.contains(H.panel_lines(v), "@ has conflicts")
      H.contains(H.panel_lines(v), "Conflicts 1")
      -- jj before 0.3x labels the sides "side #N"; newer jj names the commits.
      local left, theirs = vim.wo[v.wins.left].winbar, vim.wo[v.wins.theirs].winbar
      H.contains(left, left:find("side #1", 1, true) and "side #1" or '"main-3"')
      -- (the feature commit whose rebase conflicted: a change id and its description)
      H.contains(theirs, theirs:find("side #2", 1, true) and "side #2" or ' "f')
      H.contains(H.buf_text(v.wins.left), "return 3")
      H.contains(H.buf_text(v.wins.theirs), "return 2")
      in_result(v)
      H.keys("ct")
      H.keys("gr")
      H.contains(H.notes, "resolved app.lua · no conflicts left in @")
      H.eq("", jj(dir, "resolve --list || true"))
      H.eq(APP:format("2"), H.read(dir, "src/app.lua"))
      H.not_contains(H.panel_lines(v), "Conflicts")
    end,
  },
  {
    "jj: X in the log resolves a conflicted commit in a new change on top",
    function()
      local dir = H.jj_repo()
      jj(dir, "new main")
      H.write(dir, "src/app.lua", APP:format("3"))
      jj(dir, "commit -m main-3")
      jj(dir, "bookmark set main -r @-")
      jj(dir, "rebase -s 'description(substring:\"f1\")' -d main")
      local l = H.open_log(dir)
      H.log_goto(l, "f1")
      H.keys("X")
      H.settle()
      local v = H.view()
      H.ok(v and v.mode == "status", "the status view opened")
      H.contains(H.panel_lines(v), "Conflicts 1")
      H.contains(jj(dir, "log --no-graph -r @- -T description"), "f1")
      in_result(v)
      H.keys("co")
      H.keys("gr")
      H.eq("", jj(dir, "resolve --list || true"))
      H.contains(H.panel_lines(v), "@- has conflicts")
    end,
  },
}

return cases
