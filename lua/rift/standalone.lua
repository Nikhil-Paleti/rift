-- When the `rift` shell command opened Neovim: drop the empty first tab, and
-- quit once the last rift tab closes and nothing else is open.
local api = vim.api

local M = {}

local function empty(buf)
  return api.nvim_buf_get_name(buf) == ""
    and not vim.bo[buf].modified
    and api.nvim_buf_line_count(buf) == 1
    and api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
end

--- True when every window shows an empty, unnamed buffer.
local function nothing_open()
  for _, win in ipairs(api.nvim_list_wins()) do
    local cfg = api.nvim_win_get_config(win)
    if cfg.relative == "" and not empty(api.nvim_win_get_buf(win)) then
      return false
    end
  end
  return true
end

function M.start()
  vim.g.rift_standalone = true
  local tabs = api.nvim_list_tabpages()
  if #tabs > 1 then
    local first = tabs[1]
    local wins = api.nvim_tabpage_list_wins(first)
    if #wins == 1 and empty(api.nvim_win_get_buf(wins[1])) then
      pcall(vim.cmd, api.nvim_tabpage_get_number(first) .. "tabclose")
    end
  end
  api.nvim_create_autocmd("TabClosed", {
    group = api.nvim_create_augroup("rift_standalone", { clear = true }),
    callback = function()
      vim.schedule(function()
        if nothing_open() then
          vim.cmd("qa")
        end
      end)
    end,
  })
end

M._nothing_open = nothing_open

return M
