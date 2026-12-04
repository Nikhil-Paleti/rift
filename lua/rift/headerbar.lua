-- The header bar: one fixed line across the top of a rift tab. It names the four
-- views with their keys (1 status, 2 graph, 3 branches or bookmarks, 4 stash or
-- op log), marks the one you're on, says what else you're in (a diff, a file's
-- history, a PR) and, at the right end, which repo this is.
--
-- It's a real window like the hint bar at the bottom (rift.hintbar), so it
-- never scrolls with the list, and focus never stays in it. Splits that open
-- full height on the left (the file panel coming back with <leader>b) call
-- to_top so it stays across the whole width.
local api = vim.api
local util = require("rift.util")

local M = {}

local bars = {} -- by tabpage

local function valid_win(win)
  return win and api.nvim_win_is_valid(win)
end

--- The header in statusline format. info is { adapter, on = "status"|"log"|
--- "branches"|"shelf"|nil, crumb = string|nil }; crumb is plain text.
function M.format(info, width)
  local a = info.adapter
  local items = {
    { "1", "status", "status" },
    { "2", "graph", "log" },
    { "3", a and a.kind == "jj" and "bookmarks" or "branches", "branches" },
    { "4", util.shelf_name(a), "shelf" },
  }
  local out = { " %#RiftBrandBold#rift%#RiftDim# " }
  for _, it in ipairs(items) do
    local hl = it[3] == info.on and "%#RiftTabActive#" or "%#RiftDim#"
    out[#out + 1] = " " .. hl .. " " .. it[1] .. " " .. it[2] .. " %#RiftDim#"
  end
  local left = table.concat(out) .. " "
  local crumb = info.crumb and info.crumb ~= "" and ("%#RiftWinbarSep#│ %#RiftWinbarRev#" .. util.sl_escape(info.crumb)) or ""
  local right = ""
  if a then
    right = "%#RiftDim#" .. a.kind .. " · %#RiftRev#" .. util.sl_escape(util.basename(a.root)) .. " "
  end
  -- Drop the right end, then the crumb, when the line is too narrow for them.
  local function w(s)
    local ok, res = pcall(api.nvim_eval_statusline, s, {})
    return ok and res.width or #s
  end
  if width then
    if w(left .. crumb .. right) + 2 > width then
      right = ""
    end
    if w(left .. crumb) + 1 > width then
      crumb = ""
    end
  end
  return left .. crumb .. "%=" .. right
end

function M.update(tab)
  local bar = bars[tab or api.nvim_get_current_tabpage()]
  if not (bar and valid_win(bar.win) and bar.buf and api.nvim_buf_is_valid(bar.buf)) then
    return
  end
  local ok, info = pcall(bar.info)
  if not ok or not info then
    return
  end
  local width = api.nvim_win_get_width(bar.win)
  require("rift.hintbar").paint(bar.buf, bar.win, M.format(info, width))
end

function M.open(tab)
  tab = tab or api.nvim_get_current_tabpage()
  local bar = bars[tab]
  if not bar or valid_win(bar.win) or not api.nvim_tabpage_is_valid(tab) then
    return
  end
  if not (bar.buf and api.nvim_buf_is_valid(bar.buf)) then
    bar.buf = api.nvim_create_buf(false, true)
    vim.bo[bar.buf].bufhidden = "hide"
    vim.bo[bar.buf].swapfile = false
    pcall(api.nvim_buf_set_name, bar.buf, "rift://header/" .. tab)
    vim.bo[bar.buf].modifiable = false
  end
  local cur = api.nvim_get_current_win()
  bar.moving = true
  bar.win = api.nvim_open_win(bar.buf, false, { split = "above", win = -1, height = 1 })
  require("rift.hintbar").bar_options(bar.win)
  api.nvim_win_set_height(bar.win, 1)
  if valid_win(cur) then
    api.nvim_set_current_win(cur)
  end
  bar.moving = false
  M.update(tab)
end

--- Put the header back across the very top, after a full-height split opened
--- beside it.
function M.to_top(tab)
  tab = tab or api.nvim_get_current_tabpage()
  local bar = bars[tab]
  if not bar then
    return
  end
  if valid_win(bar.win) then
    bar.moving = true
    pcall(api.nvim_win_close, bar.win, true)
    bar.moving = false
  end
  bar.win = nil
  M.open(tab)
end

--- Give rift tab `tab` a header. info() returns { adapter, on, crumb } (see
--- M.format); it's asked again on every update.
function M.attach(tab, info)
  local bar = { tab = tab, info = info }
  bars[tab] = bar
  local group = api.nvim_create_augroup("rift_headerbar_" .. tab, { clear = true })
  bar.group = group
  api.nvim_create_autocmd("WinEnter", {
    group = group,
    callback = function()
      if api.nvim_get_current_tabpage() ~= tab or bar.moving then
        return
      end
      if api.nvim_get_current_win() == bar.win then
        vim.schedule(function()
          if api.nvim_get_current_win() == bar.win then
            vim.cmd("wincmd p")
          end
        end)
      end
    end,
  })
  api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      M.update(tab)
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      if tonumber(ev.match) == bar.win then
        bar.win = nil
      end
    end,
  })
  api.nvim_create_autocmd("TabClosed", {
    group = group,
    callback = function()
      if not api.nvim_tabpage_is_valid(tab) then
        M.detach(tab)
      end
    end,
  })
  M.open(tab)
  return bar
end

function M.detach(tab)
  local bar = bars[tab]
  if not bar then
    return
  end
  bars[tab] = nil
  pcall(api.nvim_del_augroup_by_id, bar.group)
  if bar.buf and api.nvim_buf_is_valid(bar.buf) then
    pcall(api.nvim_buf_delete, bar.buf, { force = true })
  end
end

--- The header's window and text, for tests.
function M.win(tab)
  local bar = bars[tab or api.nvim_get_current_tabpage()]
  return bar and bar.win
end

function M.text(tab)
  local bar = bars[tab or api.nvim_get_current_tabpage()]
  if not (bar and bar.buf and api.nvim_buf_is_valid(bar.buf)) then
    return ""
  end
  return table.concat(api.nvim_buf_get_lines(bar.buf, 0, -1, false), "\n")
end

return M
