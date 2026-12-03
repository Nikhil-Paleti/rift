-- The text editor for PR comments, replies and the review: a markdown split at the
-- bottom of the rift tab, used by rift.pr and its conversation.
local api = vim.api
local util = require("rift.util")

-- rift.pr requires this file and hands over itself and the helper used here in
-- init (it can't be required back from here while it loads).
local M, save_for_key

local function close_composer(c)
  if c.win and api.nvim_win_is_valid(c.win) then
    pcall(api.nvim_win_close, c.win, true)
  end
  if c.buf and api.nvim_buf_is_valid(c.buf) then
    pcall(api.nvim_buf_delete, c.buf, { force = true })
  end
  if M.composer == c then
    M.composer = nil
  end
  if c.back and api.nvim_win_is_valid(c.back) then
    api.nvim_set_current_win(c.back)
  end
  if c.on_close then
    c.on_close()
  end
end

local function text_of(buf)
  return (table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n"):gsub("^%s*\n", ""):gsub("%s+$", ""))
end

--- A markdown split at the bottom of the rift tab. <C-s> (or :w) sends, q
--- cancels and keeps the draft.
---@param v? table the rift view to open it under (nil: under the current window)
---@param opts { title: string, verb: string, key: string, initial?: string, allow_empty?: boolean, scheme?: string,
---  submit: fun(text: string): boolean, on_close?: fun() } submit runs in a coroutine; true closes the editor.
local function compose(v, opts)
  if M.composer then
    close_composer(M.composer)
  end
  local c = { back = api.nvim_get_current_win(), on_close = opts.on_close }
  local buf = api.nvim_create_buf(false, true)
  c.buf = buf
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  pcall(api.nvim_buf_set_name, buf, "rift://" .. (opts.scheme or "pr") .. "/" .. opts.key)
  local initial = M.drafts[opts.key] or opts.initial or ""
  api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(initial, "\n", { plain = true }))
  vim.bo[buf].modified = false
  pcall(function()
    vim.bo[buf].filetype = "markdown"
  end)
  if v and v:valid() then
    api.nvim_set_current_win(v.wins.right)
  end
  vim.cmd("botright 10split")
  c.win = api.nvim_get_current_win()
  api.nvim_win_set_buf(c.win, buf)
  vim.wo[c.win].winfixheight = true
  -- Keep rift's hint bar at the very bottom, under the composer.
  if v and v:valid() then
    v:hints_to_bottom()
  end
  vim.wo[c.win].wrap = true
  local function k(key, text)
    return "%#RiftKey#" .. key .. "%#RiftDim# " .. text
  end
  vim.wo[c.win].winbar = "%#RiftWinbarRev# " .. util.sl_escape(opts.title) .. " %#RiftWinbarSep#│ " .. k("<C-s>", opts.verb) .. "  " .. k("q", "cancel")
  M.composer = c

  local function submit()
    if c.busy then
      return
    end
    local text = text_of(buf)
    if text == "" and not opts.allow_empty then
      return util.warn("nothing written yet")
    end
    c.busy = true
    util.spawn(function()
      local ok = opts.submit(text)
      c.busy = false
      if ok then
        M.drafts[opts.key] = nil
        c.sent = true
        save_for_key(opts.key)
        close_composer(c)
      end
    end)
  end
  c.submit = submit
  local map = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    vim.cmd("stopinsert")
    submit()
  end, map)
  -- However it closes without being sent (q, :q, closing the tab), keep what's written.
  local function keep()
    if c.sent or c.kept then
      return
    end
    c.kept = true
    local text = text_of(buf)
    if text ~= "" and text ~= (opts.initial or "") then
      M.drafts[opts.key] = text
      save_for_key(opts.key)
      util.notify("draft kept: it's saved and comes back next time")
    elseif M.drafts[opts.key] then
      -- Emptied (or back to where it started): the draft goes, on disk too.
      M.drafts[opts.key] = nil
      save_for_key(opts.key)
      util.notify("draft deleted")
    else
      return
    end
    if v and v:valid() then
      pcall(M.redecorate, v)
    end
  end
  vim.keymap.set("n", "q", function()
    keep()
    close_composer(c)
  end, map)
  api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = keep })
  api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = submit })
  api.nvim_win_set_cursor(c.win, { 1, 0 })
  if initial == "" then
    vim.cmd("startinsert")
  end
  return c
end


return {
  init = function(pr, deps)
    M, save_for_key = pr, deps.save_for_key
    return compose
  end,
}
