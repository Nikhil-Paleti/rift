-- The hint bar: one line across the bottom of a rift tab, just above Neovim's
-- statusline, with the keys for the window you're in. Every rift screen (status and
-- diffs, the graph, branches, the stash / op log) has one.
--
-- A window rift opens with keys of its own sets w:rift_hints (statusline
-- format, see M.format), and the bar shows those while you're in it.
--
-- It's a real window, not a float (a float would hide the last line of each pane),
-- and focus never stays in it. Splits that open at the bottom (the commit editor, a
-- PR comment) call to_bottom so it stays under them. While the output drawer is
-- hidden, the right end says what rift ran last (rift.drawer.ticker).
local api = vim.api

local M = {}

local bars = {} -- by tabpage
local NS = api.nvim_create_namespace("rift_hints")

--- Keys in statusline format: { { "s", "stage" }, ... } -> " %#RiftKey#s%#RiftDim# stage   ..."
function M.format(list)
  local out = {}
  for _, kv in ipairs(list) do
    if kv[2] then
      out[#out + 1] = "%#RiftKey#" .. kv[1] .. "%#RiftDim# " .. kv[2]
    else
      out[#out + 1] = kv[1] -- already formatted
    end
  end
  return " " .. table.concat(out, "   ")
end

local function valid_win(win)
  return win and api.nvim_win_is_valid(win)
end

function M.update(tab)
  local bar = bars[tab or api.nvim_get_current_tabpage()]
  if not (bar and valid_win(bar.win) and bar.buf and api.nvim_buf_is_valid(bar.buf)) then
    return
  end
  -- The window you're in: the last one WinEnter saw. Rift moves buffers around in
  -- other windows, which briefly makes them current.
  local focus = bar.focus
  if not valid_win(focus) then
    focus = api.nvim_get_current_win()
  end
  -- A window with keys of its own (the commit editor, the output drawer) says
  -- so in w:rift_hints; anything else gets the screen's keys.
  local ok, fmt
  local own = valid_win(focus) and vim.w[focus].rift_hints
  if type(own) == "string" then
    ok, fmt = true, own
  else
    ok, fmt = pcall(bar.hints, focus)
  end
  if not ok then
    return
  end
  -- What rift ran last goes at the right end, when it fits beside the keys.
  local width = api.nvim_win_get_width(bar.win)
  local tok, tick = pcall(require("rift.drawer").ticker, bar.tab, focus)
  if tok and tick then
    local kok, k = pcall(api.nvim_eval_statusline, fmt or "", { winid = bar.win, maxwidth = width })
    local tiok, t = pcall(api.nvim_eval_statusline, tick, { winid = bar.win, maxwidth = width })
    if kok and tiok and k.width + t.width + 4 <= width then
      fmt = (fmt or "") .. "%=" .. tick .. " "
    end
  end
  M.paint(bar.buf, bar.win, fmt or "")
end

--- Draw statusline-format text `fmt` as the one line of bar buffer `buf` shown
--- in `win`. Too wide, it's cut from the end, so the first keys (? first)
--- always show.
function M.paint(buf, win, fmt)
  local ok, res = pcall(api.nvim_eval_statusline, fmt .. "%<", {
    winid = win,
    highlights = true,
    maxwidth = api.nvim_win_get_width(win),
  })
  if not ok then
    return
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, { res.str })
  vim.bo[buf].modifiable = false
  api.nvim_buf_clear_namespace(buf, NS, 0, -1)
  local hls = res.highlights or {}
  for i, h in ipairs(hls) do
    local stop = hls[i + 1] and hls[i + 1].start or #res.str
    if h.group and h.group ~= "" and stop > h.start then
      pcall(api.nvim_buf_set_extmark, buf, NS, 0, h.start, { end_col = stop, hl_group = h.group })
    end
  end
end

--- Window options for a one-line bar (this one and rift.headerbar's).
function M.bar_options(win)
  for k, v in pairs({
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    statuscolumn = "",
    cursorline = false,
    wrap = false,
    spell = false,
    list = false,
    winbar = "",
    winfixheight = true,
    winhighlight = "Normal:RiftNormal,EndOfBuffer:RiftNormal",
  }) do
    pcall(api.nvim_set_option_value, k, v, { win = win, scope = "local" })
  end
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
    pcall(api.nvim_buf_set_name, bar.buf, "rift://hints/" .. tab)
    vim.bo[bar.buf].modifiable = false
  end
  local cur = api.nvim_get_current_win()
  bar.moving = true
  bar.win = api.nvim_open_win(bar.buf, false, { split = "below", win = -1, height = 1 })
  M.bar_options(bar.win)
  api.nvim_win_set_height(bar.win, 1)
  if valid_win(cur) then
    api.nvim_set_current_win(cur)
  end
  bar.moving = false
  M.update(tab)
end

--- Put the bar back at the very bottom, after a split opened below it.
function M.to_bottom(tab)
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

--- Give rift tab `tab` a hint bar. hints(focus_win) returns its keys in statusline
--- format (M.format builds that from a list).
function M.attach(tab, hints)
  local bar = { tab = tab, hints = hints }
  bars[tab] = bar
  local group = api.nvim_create_augroup("rift_hintbar_" .. tab, { clear = true })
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
        return
      end
      bar.focus = api.nvim_get_current_win()
      M.update(tab)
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
  bar.focus = api.nvim_get_current_win()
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

--- The bar's window and text, for tests.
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
