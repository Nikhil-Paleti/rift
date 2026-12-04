local H = require("tests.helpers")
local api = vim.api

local function git(dir, cmd)
  return H.sh(dir, "git " .. cmd)
end

local function jj(dir, cmd)
  return H.sh(dir, "jj --no-pager --color=never " .. cmd .. " 2>/dev/null")
end

--- The `?` popup's text from the current window, then close it.
local function help_text()
  H.keys("?")
  local text = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  H.keys("q")
  return text
end

local cases = {
  {
    "git: the keys popups call view 4 the stash, never the op log",
    function()
      local dir = H.git_repo()
      local s = H.screen(dir, "shelf")
      local text = help_text()
      H.contains(text, " Stash")
      H.contains(text, "open the stash's diff")
      H.not_contains(text, "op log")
      H.not_contains(text, "Op log")
      local v = H.status(dir)
      api.nvim_set_current_win(v.wins.panel)
      text = help_text()
      H.contains(text, "4 ")
      H.contains(text, "stash")
      H.not_contains(text, "op log")
      H.ok(s, "shelf opened")
    end,
  },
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
      H.not_contains(lines, "1 status")
      local head = require("rift.headerbar").text()
      H.contains(head, " 1 status   2 graph   3 branches   4 stash ")
      H.contains(head, "git · ")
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
      H.contains(require("rift.headerbar").text(), "4 op log")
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
  {
    "jj: the keys popups call view 4 the op log, never the stash",
    function()
      local dir = H.jj_repo()
      H.screen(dir, "shelf")
      local text = help_text()
      H.contains(text, " Op log")
      H.contains(text, "restore the repo")
      H.not_contains(text, "Stash")
      H.not_contains(text, "stash")
      local v = H.status(dir)
      api.nvim_set_current_win(v.wins.panel)
      text = help_text()
      H.contains(text, "op log")
      H.not_contains(text, "stash (git)")
    end,
  },
}

return cases
