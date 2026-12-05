-- Window and buffer setup shared by rift's tabs: the diff view, the graph and the
-- list screens (branches, stash / op log).
local api = vim.api

local M = {}

--- Set window-local options, skipping any this Neovim doesn't know.
function M.set_wo(win, opts)
  for k, v in pairs(opts) do
    pcall(api.nvim_set_option_value, k, v, { win = win, scope = "local" })
  end
end

--- A read-only scratch buffer named `name` with filetype `ft`.
function M.scratch(name, ft)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = ft
  pcall(api.nvim_buf_set_name, buf, name)
  return buf
end

--- Options for the list and side panes of the graph and the screens.
M.LIST_OPTS = {
  number = false,
  relativenumber = false,
  signcolumn = "no",
  foldcolumn = "0",
  statuscolumn = "",
  wrap = false,
  spell = false,
  list = false,
  winhighlight = "Normal:RiftNormal,EndOfBuffer:RiftNormal,WinBar:RiftNormal,WinBarNC:RiftNormal",
}

--- Line numbers for the graph's and the branches' lists, as in code buffers: the
--- real number on the cursor line, relative ones above and below, so 7j lands on
--- the row marked 7.
M.NUMBER_OPTS = { number = true, relativenumber = true }

--- Columns `win` has for text: its width less the line numbers and any other gutter.
function M.text_width(win)
  if not (win and api.nvim_win_is_valid(win)) then
    return 80
  end
  local info = vim.fn.getwininfo(win)[1]
  return info.width - info.textoff
end

--- Delete `buf`, the empty buffer a new tab starts with, unless it has a name or
--- unsaved changes.
function M.drop_empty(buf)
  if api.nvim_buf_is_valid(buf) and api.nvim_buf_get_name(buf) == "" and not vim.bo[buf].modified then
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
end

return M
