local H = require("tests.helpers")
local api = vim.api

local function drawer_text()
  local d = require("rift.drawer").get()
  return d and table.concat(api.nvim_buf_get_lines(d.buf, 0, -1, false), "\n") or ""
end

return {
  {
    "! shows what rift ran under the status view, and the graph opens it the way you left it",
    function()
      local drawer = require("rift.drawer")
      local dir = H.git_repo()
      H.status(dir)
      H.ok(not drawer.is_open(), "the drawer starts closed")
      local from = api.nvim_get_current_win()
      H.keys("!")
      local d = drawer.get()
      H.ok(d and api.nvim_win_is_valid(d.win), "! opens the drawer")
      H.eq(from, api.nvim_get_current_win())
      H.contains(drawer_text(), "git ")
      H.ok(vim.wo[d.win].winbar:find("output", 1, true), "the drawer says what it is")
      -- It sits across the bottom, under the diffs, with the hint bar still last.
      local wins = api.nvim_tabpage_list_wins(0)
      local lowest
      for _, w in ipairs(wins) do
        if w ~= d.win and api.nvim_win_get_position(w)[1] > api.nvim_win_get_position(d.win)[1] then
          lowest = w
        end
      end
      H.ok(lowest and api.nvim_win_get_height(lowest) == 1, "only the hint bar is under the drawer")
      H.eq(vim.o.columns, api.nvim_win_get_width(d.win))
      H.keys("!")
      H.ok(not drawer.is_open(), "! again hides it")

      H.keys("!")
      H.open_log(dir)
      H.ok(drawer.is_open(), "the graph opens with the drawer, as you left it")
      H.contains(drawer_text(), "git ")
      H.keys("!")
      H.ok(not drawer.is_open(), "! hides it in the graph too")
    end,
  },
  {
    "the hint bar ends with the last command and the key for the rest, while the drawer is hidden",
    function()
      local columns = vim.o.columns
      vim.o.columns = 220
      local ok, err = pcall(function()
        local dir = H.git_repo()
        H.status(dir)
        vim.wait(1000, function()
          return H.hints():find("! output", 1, true) ~= nil
        end, 20)
        local text = H.hints()
        H.contains(text, "! output")
        H.contains(text, " git ")
        H.ok(text:find("[✓✗] git ") ~= nil, "the last command shows how it ended")
        H.keys("!")
        H.not_contains(H.hints(), "! output")
        H.keys("!")
        H.contains(H.hints(), "! output")
      end)
      vim.o.columns = columns
      assert(ok, err)
    end,
  },
  {
    "q in the drawer closes it and leaves the screen open",
    function()
      local drawer = require("rift.drawer")
      local dir = H.git_repo()
      local v = H.status(dir)
      H.keys("!")
      api.nvim_set_current_win(drawer.get().win)
      H.settle()
      H.contains(H.hints(), "<CR> full command")
      H.not_contains(H.hints(), "s stage")
      H.keys("q")
      H.ok(not drawer.is_open(), "q closed the drawer")
      H.ok(H.view() == v, "the status view is still open")
    end,
  },
  {
    "the header bar names the views across the top, marks yours, and says what a diff is",
    function()
      local header = require("rift.headerbar")
      local dir = H.git_repo()
      local v = H.status(dir)
      local win = header.win()
      H.ok(win and api.nvim_win_is_valid(win), "the status view has a header bar")
      -- Every other window of the tab sits under it (Neovim's tabline may be above).
      local function on_top(w)
        local top = api.nvim_win_get_position(w)
        for _, o in ipairs(api.nvim_tabpage_list_wins(0)) do
          if o ~= w and api.nvim_win_get_config(o).relative == "" and api.nvim_win_get_position(o)[1] <= top[1] then
            return false
          end
        end
        return top[2] == 0
      end
      H.ok(on_top(win), "the header is the top line")
      H.eq(1, api.nvim_win_get_height(win))
      H.eq(vim.o.columns, api.nvim_win_get_width(win))
      H.contains(header.text(), "rift")
      H.contains(header.text(), " 1 status   2 graph   3 branches   4 stash ")
      H.contains(header.text(), "git · ")
      H.not_contains(H.panel_lines(v), "1 status", "the panel no longer repeats it")
      -- The status view's pill is the active one.
      local marks = api.nvim_buf_get_extmarks(api.nvim_win_get_buf(win), -1, 0, -1, { details = true })
      local pill
      for _, m in ipairs(marks) do
        if m[4].hl_group == "RiftTabActive" then
          pill = api.nvim_buf_get_text(api.nvim_win_get_buf(win), 0, m[3], 0, m[4].end_col, {})[1]
        end
      end
      H.eq(" 1 status ", pill)
      -- Focus never stays in it.
      api.nvim_set_current_win(win)
      H.settle()
      H.ok(api.nvim_get_current_win() ~= win, "focus left the header bar")
      -- <leader>b hides the panel and brings it back; the header stays across the top.
      H.keys("<leader>b")
      H.keys("<leader>b")
      win = header.win()
      H.ok(on_top(win), "the header is still the top line")
      H.eq(vim.o.columns, api.nvim_win_get_width(win))
      -- A diff says which one it is, with no view marked.
      local d = H.open(dir, "HEAD~1..HEAD")
      H.ok(d ~= v)
      H.contains(header.text(), "│ HEAD~1 → HEAD")
    end,
  },
}
