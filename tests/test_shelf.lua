local H = require("tests.helpers")
local api = vim.api

local function git(dir, cmd)
  return H.sh(dir, "git " .. cmd)
end

local function jj(dir, cmd)
  return H.sh(dir, "jj --no-pager --color=never " .. cmd .. " 2>/dev/null")
end

local cases = {
  {
    "git: z in the status view stashes everything, untracked files too",
    function()
      local dir = H.git_repo()
      local v = H.status(dir)
      api.nvim_set_current_win(v.wins.panel)
      local asked = H.input("half done", function()
        H.keys("z")
      end)
      H.contains(asked[1], "Stash your changes as")
      H.eq("", git(dir, "status --porcelain"))
      H.contains(git(dir, "stash list"), "half done")
      H.contains(H.panel_lines(v), "Stashes 1")
    end,
  },
  {
    "git: lists stashes with a diff; a applies, p pops, D drops",
    function()
      local dir = H.git_repo()
      git(dir, "stash push -q -u -m first")
      H.write(dir, "README.md", "# changed\n")
      git(dir, "stash push -q -m second")
      local s = H.screen(dir, "shelf")
      local lines = H.screen_lines(s)
      H.contains(lines, "1 status  2 log  3 branches  4 stash")
      H.contains(lines, "Stashes 2")
      H.contains(lines, "stash@{0}  second")
      H.contains(lines, "stash@{1}  first")
      H.eq("second", s:item_at().row.subject)
      H.contains(H.side_lines(s), "+# changed")
      H.screen_goto(s, "stash@{1}")
      H.contains(H.side_lines(s), "src/util.lua")
      H.contains(H.side_lines(s), "notes.txt")
      H.keys("a")
      H.contains(git(dir, "status --porcelain"), "src/util.lua")
      H.eq(2, #vim.split(git(dir, "stash list"), "\n"))
      git(dir, "checkout -q -- . && git clean -qfd")
      H.screen_goto(s, "stash@{1}")
      H.keys("p")
      H.contains(git(dir, "status --porcelain"), "notes.txt")
      H.eq("stash@{0}: On feature: second", git(dir, "stash list"))
      H.screen_goto(s, "stash@{0}")
      local asked = H.answer(true, function()
        H.keys("D")
      end)
      H.contains(asked[1], "Drop stash@{0} (second)?")
      H.eq("", git(dir, "stash list"))
      H.contains(H.screen_lines(s), "nothing stashed")
    end,
  },
  {
    "git: <CR> opens a stash in the compare view",
    function()
      local dir = H.git_repo()
      git(dir, "stash push -q -m only")
      local s = H.screen(dir, "shelf")
      H.screen_goto(s, "stash@{0}")
      H.keys("<CR>")
      local v = H.view()
      H.ok(v and v.mode == "files", "a compare view opened")
      H.eq({ "M src/util.lua" }, H.paths(v))
    end,
  },
  {
    "jj: 4 is the op log; r restores to an operation, u undoes it",
    function()
      local dir = H.jj_repo()
      jj(dir, "bookmark create scratch -r @-")
      local s = H.screen(dir, "shelf")
      local lines = H.screen_lines(s)
      H.contains(lines, "4 op log")
      H.contains(lines, "create bookmark")
      H.contains(lines, "current")
      H.ok(s:item_at().row.current, "the cursor starts on the current operation")
      H.contains(H.side_lines(s), "scratch")
      -- The operation just before the bookmark was made.
      local cur = api.nvim_win_get_cursor(s.win)[1]
      api.nvim_win_set_cursor(s.win, { cur + 1, 0 })
      s:on_cursor()
      H.settle()
      local asked = H.answer(true, function()
        H.keys("r")
      end)
      H.contains(asked[1], "Restore the repo")
      H.not_contains(jj(dir, "bookmark list"), "scratch")
      H.keys("u")
      H.contains(jj(dir, "bookmark list"), "scratch")
      H.keys("z")
      H.contains(H.notes, "jj needs no stash")
    end,
  },
}

return cases
