-- Helpers shared by the status view's git and jj operations and its actions.
local api = vim.api
local util = require("rift.util")
local hunks = require("rift.hunks")

--- The selection's side and the two line lists of the current diff.
local function diff_sides(view, sel)
  local lbuf = api.nvim_win_get_buf(view.wins.left)
  local rbuf = api.nvim_win_get_buf(view.wins.right)
  return api.nvim_buf_get_lines(lbuf, 0, -1, false), api.nvim_buf_get_lines(rbuf, 0, -1, false), sel.win == view.wins.left and "left" or "right", rbuf
end

local function content(lines)
  return hunks._text(lines)
end

local function selected_file(view)
  local item = view:item_at_cursor()
  if api.nvim_get_current_win() == view.wins.panel and item then
    if item.kind == "file" then
      return view.files[item.idx], nil
    elseif item.kind == "section" then
      return nil, item.name
    end
  end
  return view.files[view.current or 0], nil
end

local function files_in(view, section)
  return vim.tbl_filter(function(f)
    return f.section == section
  end, view.files)
end

local function paths(list)
  return vim.tbl_map(function(f)
    return f.path
  end, list)
end

--- Files picked with V in the panel (sel.files) that `keep` accepts, or nil when the
--- selection isn't a file pick.
local function picked(sel, keep)
  if not (sel and sel.files) then
    return nil
  end
  local list = vim.tbl_filter(keep, sel.files)
  local skipped = #sel.files - #list
  if skipped > 0 and #list > 0 then
    util.notify(("skipped %d selected %s this doesn't apply to"):format(skipped, skipped == 1 and "file" or "files"))
  end
  return list
end

local function in_section(...)
  local want = {}
  for _, name in ipairs({ ... }) do
    want[name] = true
  end
  return function(f)
    return want[f.section] == true
  end
end

local function after(view)
  if view.marks_used then
    view.marks, view.marks_used = {}, nil
  end
  pcall(vim.cmd, "checktime")
  -- Required here, not at the top: rift.status requires this module.
  require("rift.status").load(view, { keep = true })
  -- A graph in another tab reloads when you switch to it (TabEnter), so only
  -- the one in this tab is worth reloading now.
  local here = vim.api.nvim_get_current_tabpage()
  for _, l in ipairs(require("rift.log").all()) do
    if l.tab == here then
      l:refresh()
    end
  end
end

local function write_real(_view, buf, lines)
  if not require("rift.view").writable(buf) then
    util.warn(vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":t") .. " is read-only here (open in another Neovim?): nothing changed")
    return false
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_buf_call(buf, function()
    vim.cmd("silent noautocmd write")
  end)
end

return {
  diff_sides = diff_sides,
  content = content,
  selected_file = selected_file,
  files_in = files_in,
  paths = paths,
  picked = picked,
  in_section = in_section,
  after = after,
  write_real = write_real,
}
