-- The `?` popup: every mapped key, grouped, read from the live config.
local api = vim.api
local config = require("rift.config")
local actions = require("rift.actions")

local M = {}
local ns = api.nvim_create_namespace("rift_help")

local GROUPS = {
  { "Files", { "select", "collapse", "next_file", "prev_file", "collapse_all", "expand_all", "toggle_tree", "goto_file", "copy_path" } },
  { "Revisions", { "pick", "toggle_merge_base", "next_commit", "prev_commit", "back", "history", "open_commit", "widen", "log" } },
  { "View", { "refresh", "focus_panel", "toggle_panel", "output", "close", "help" } },
}

local function keys_for(action, scopes)
  local out = {}
  for _, scope in ipairs(scopes) do
    for lhs, a in pairs(config.options.keymaps[scope] or {}) do
      -- Diff-window scopes key by "<mode> <lhs>" ("x c"): show the key alone.
      lhs = lhs:match("^%a%s+(.+)$") or lhs
      if a == action and not vim.tbl_contains(out, lhs) and lhs ~= "<2-LeftMouse>" then
        out[#out + 1] = lhs
      end
    end
  end
  table.sort(out, function(a, b)
    return #a < #b or (#a == #b and a < b)
  end)
  return out
end

--- spec: { groups, scopes, describe, adapter?, extra?, title? } (defaults: the diff
--- view's keys). title names the screen in the popup's border ("status" → "rift ·
--- status keys").
--- A description may be a function of the adapter, for keys that differ by repo.
function M.lines(spec)
  spec = spec or {}
  local groups = spec.groups or GROUPS
  local scopes = spec.scopes or { "panel", "diff" }
  local describe = spec.describe or actions.describe
  local lines, marks = {}, {}
  local key_w = 16
  -- spec.first: { title, rows } of plain { keys, text } rows, shown before the groups.
  if spec.first then
    lines[#lines + 1] = " " .. spec.first[1]
    marks[#marks + 1] = { #lines - 1, 1, #lines[#lines], "RiftHelpSection" }
    for _, r in ipairs(spec.first[2]) do
      lines[#lines + 1] = "   " .. r[1] .. string.rep(" ", math.max(1, key_w - vim.fn.strdisplaywidth(r[1]))) .. r[2]
      marks[#marks + 1] = { #lines - 1, 3, 3 + #r[1], "RiftHelpKey" }
    end
  end
  for _, g in ipairs(groups) do
    local rows = {}
    for _, action in ipairs(g[2]) do
      local keys = keys_for(action, scopes)
      local desc = describe(action)
      if type(desc) == "function" then
        desc = desc(spec.adapter)
      end
      -- No description: the key does nothing in this repo, so it isn't listed.
      if #keys > 0 and desc then
        rows[#rows + 1] = { table.concat(keys, " "), desc }
      end
    end
    if #rows > 0 then
      if #lines > 0 then
        lines[#lines + 1] = ""
      end
      lines[#lines + 1] = " " .. g[1]
      marks[#marks + 1] = { #lines - 1, 1, #lines[#lines], "RiftHelpSection" }
      for _, r in ipairs(rows) do
        local k = r[1]
        lines[#lines + 1] = "   " .. k .. string.rep(" ", math.max(1, key_w - vim.fn.strdisplaywidth(k))) .. r[2]
        marks[#marks + 1] = { #lines - 1, 3, 3 + #k, "RiftHelpKey" }
      end
    end
  end
  for i, extra in ipairs(spec.extra or (spec.groups and {} or { { "]c [c", "next / previous hunk (Vim)" } })) do
    if i == 1 then
      lines[#lines + 1] = ""
    end
    lines[#lines + 1] = "   " .. extra[1] .. string.rep(" ", math.max(1, key_w - vim.fn.strdisplaywidth(extra[1]))) .. extra[2]
    marks[#marks + 1] = { #lines - 1, 3, 3 + #extra[1], "RiftHelpKey" }
  end
  return lines, marks
end

function M.open(v, spec)
  spec = spec or {}
  spec.adapter = spec.adapter or (v and v.adapter)
  local lines, marks = M.lines(spec)
  local width = 0
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  width = width + 3
  -- Never taller than the screen; a long list scrolls with j and k.
  local room = math.max(1, vim.o.lines - 6)
  local height = math.min(#lines, room)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " " .. (spec.title and ("rift · " .. spec.title .. " keys") or "rift keys") .. " ",
    title_pos = "center",
    footer = #lines > height and " j k scroll · q close " or " q close ",
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].winhighlight = "Normal:RiftNormal,FloatBorder:RiftBorder,FloatTitle:RiftTitle"
  for _, lhs in ipairs({ "q", "<Esc>", "?", "g?" }) do
    vim.keymap.set("n", lhs, function()
      if api.nvim_win_is_valid(win) then
        api.nvim_win_close(win, true)
      end
    end, { buffer = buf, nowait = true })
  end
  api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    once = true,
    callback = function()
      if api.nvim_win_is_valid(win) then
        api.nvim_win_close(win, true)
      end
    end,
  })
  return win, buf
end

return M
