-- A PR's conversation: the description, comments on the PR itself and review
-- summaries, in a float opened with C.
local api = vim.api
local util = require("rift.util")
local config = require("rift.config")
local gh = require("rift.gh")

local C = {}

-- rift.pr requires this file and hands over itself and the helpers used here in
-- init (it can't be required back from here while it loads).
local M, wrap, ns, compose, reload

function C.init(pr, deps)
  M, wrap, ns, compose, reload = pr, deps.wrap, deps.ns, deps.compose, deps.reload
end

local REVIEW_VERB = {
  APPROVED = { "approved", "RiftAdded" },
  CHANGES_REQUESTED = { "requested changes", "RiftRemoved" },
  COMMENTED = { "reviewed", "RiftPRThread" },
  DISMISSED = { "review dismissed", "RiftDim" },
}

--- Everything in the conversation, oldest first after the description.
--- Each entry: { kind = "description" | "comment" | "review", author, created, body, ... }.
function C.timeline(st)
  local items = {}
  for _, c in ipairs(st.comments or {}) do
    items[#items + 1] = { kind = "comment", author = c.author, created = c.created, body = c.body, db = c.db }
  end
  for _, r in ipairs(st.reviews or {}) do
    -- A plain review with no summary is only code comments: they show inline.
    if r.body ~= "" or r.state ~= "COMMENTED" then
      items[#items + 1] = { kind = "review", author = r.author, created = r.created, body = r.body, state = r.state, count = r.count }
    end
  end
  table.sort(items, function(a, b)
    return (a.created or "") < (b.created or "")
  end)
  table.insert(items, 1, { kind = "description", author = st.author, created = st.created, body = st.body })
  return items
end

--- Lines and highlights for the conversation buffer, and the first line of each entry.
local function conversation_lines(st, width)
  local lines, marks, starts = {}, {}, {}
  local function add(chunks)
    local text, col = "", 0
    for _, ch in ipairs(chunks) do
      if ch[2] then
        marks[#marks + 1] = { #lines, col, col + #ch[1], ch[2] }
      end
      text = text .. ch[1]
      col = col + #ch[1]
    end
    lines[#lines + 1] = text
  end
  add({ { "#" .. st.number .. " ", "RiftHash" }, { st.title, "RiftStrong" } })
  add({ { st.author .. " · " .. (st.head_ref or "") .. " → " .. (st.base_ref or ""), "RiftDim" } })
  for _, it in ipairs(M.timeline(st)) do
    add({})
    starts[#starts + 1] = #lines + 1
    local what, hl
    if it.kind == "description" then
      what, hl = "opened the PR", "RiftDim"
    elseif it.kind == "comment" then
      what, hl = "commented", "RiftDim"
    else
      local v = REVIEW_VERB[it.state] or { it.state:lower(), "RiftDim" }
      what, hl = v[1], v[2]
    end
    local head = { { it.author, "RiftPRAuthor" }, { " " }, { what, hl } }
    if it.kind == "review" and it.count > 0 then
      head[#head + 1] = { (" · %d code comment%s"):format(it.count, it.count == 1 and "" or "s"), "RiftDim" }
    end
    local ago = M.ago(it.created)
    if ago ~= "" then
      head[#head + 1] = { " · " .. ago, "RiftDim" }
    end
    add(head)
    local body = wrap(it.body, width - 2)
    if #body == 0 then
      add({ { "  " }, { it.kind == "description" and "No description." or "(no message)", "RiftDim" } })
    end
    for _, l in ipairs(body) do
      add({ { "  " }, { l, "RiftPRBody" } })
    end
  end
  return lines, marks, starts
end

local function conversation_entry(c)
  local row = api.nvim_win_get_cursor(c.win)[1]
  local idx = 1
  for i, s in ipairs(c.starts) do
    if s <= row then
      idx = i
    end
  end
  return M.timeline(c.st)[idx]
end

local function close_conversation()
  local c = M.conversation
  M.conversation = nil
  if c and api.nvim_win_is_valid(c.win) then
    api.nvim_win_close(c.win, true)
  end
end

local function render_conversation(c)
  local width = api.nvim_win_get_width(c.win)
  local lines, marks, starts = conversation_lines(c.st, math.min(width, 100))
  c.starts = starts
  vim.bo[c.buf].modifiable = true
  api.nvim_buf_set_lines(c.buf, 0, -1, false, lines)
  vim.bo[c.buf].modifiable = false
  api.nvim_buf_clear_namespace(c.buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(c.buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
end

local conversation

--- `body` as a Markdown quote with a blank line under it, or nil when it's empty.
function C.quote(body)
  if vim.trim(body or "") == "" then
    return nil
  end
  local q = {}
  for _, l in ipairs(vim.split(vim.trim(body:gsub("\r", "")), "\n", { plain = true })) do
    q[#q + 1] = l == "" and ">" or ("> " .. l)
  end
  return table.concat(q, "\n") .. "\n\n"
end

--- Write a comment on the PR itself; `quote` starts it with a quoted entry.
local function conversation_comment(v, quote)
  local st = M.state(v)
  if not st then
    return util.warn("not in a PR")
  end
  local reopen = M.conversation ~= nil
  local row = reopen and api.nvim_win_get_cursor(M.conversation.win)[1] or nil
  close_conversation()
  local initial = quote and M.quote(quote.body)
  local sent = false
  local c = compose(v, {
    title = quote and ("reply to " .. quote.author .. " on #" .. st.number) or ("comment on #" .. st.number),
    verb = "comment",
    key = st.repo.slug .. ":" .. st.number .. ":conversation" .. (quote and (":" .. (quote.db or quote.kind)) or ""),
    initial = initial,
    submit = function(text)
      if initial and text == vim.trim(initial) then
        util.warn("nothing written yet")
        return false
      end
      local res, err = gh.comment(st.git.root, st.repo, st.number, text)
      if not res then
        util.warn("GitHub didn't take the comment: " .. err)
        return false
      end
      reload(v, st)
      sent = true
      util.notify("commented on #" .. st.number)
      return true
    end,
    on_close = function()
      if reopen and M.state(v) == st then
        vim.schedule(function()
          conversation(v, { last = sent, row = not sent and row or nil })
        end)
      end
    end,
  })
  if c and initial then
    api.nvim_win_set_cursor(c.win, { api.nvim_buf_line_count(c.buf), 0 })
    vim.cmd("startinsert")
  end
end

--- C: the PR's conversation in a window over the diff.
---@param opts? { last?: boolean, row?: integer }
conversation = function(v, opts)
  opts = opts or {}
  local st = M.state(v)
  if not st then
    return util.warn("not in a PR")
  end
  close_conversation()
  local width = math.min(100, vim.o.columns - 4)
  local height = math.max(5, vim.o.lines - 6)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  pcall(api.nvim_buf_set_name, buf, "rift://pr/" .. st.number .. "/conversation")
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = 1,
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " #" .. st.number .. " conversation ",
    title_pos = "center",
    zindex = 50,
  })
  vim.wo[win].winhighlight = "Normal:RiftNormal,FloatBorder:RiftBorder,FloatTitle:RiftTitle"
  vim.wo[win].wrap = true
  vim.wo[win].cursorline = true
  local c = { st = st, win = win, buf = buf, v = v }
  M.conversation = c
  render_conversation(c)
  local km = config.options.keymaps.pr_conversation or {}
  local foot = {}
  for _, a in ipairs({ { "comment", "comment" }, { "reply", "quote reply" }, { "submit", "review" }, { "close", "close" } }) do
    for lhs, action in pairs(km) do
      if action == a[1] then
        foot[#foot + 1] = lhs .. " " .. a[2]
        break
      end
    end
  end
  pcall(api.nvim_win_set_config, win, { footer = " " .. table.concat(foot, "  ") .. " ", footer_pos = "right" })
  local acts = {
    comment = function()
      conversation_comment(v)
    end,
    reply = function()
      conversation_comment(v, conversation_entry(c))
    end,
    next = function()
      local row = api.nvim_win_get_cursor(win)[1]
      for _, s in ipairs(c.starts) do
        if s > row then
          return api.nvim_win_set_cursor(win, { s, 0 })
        end
      end
    end,
    prev = function()
      local row = api.nvim_win_get_cursor(win)[1]
      for i = #c.starts, 1, -1 do
        if c.starts[i] < row then
          return api.nvim_win_set_cursor(win, { c.starts[i], 0 })
        end
      end
    end,
    refresh = function()
      util.spawn(function()
        if reload(v, st) and M.conversation == c and api.nvim_win_is_valid(win) then
          render_conversation(c)
        end
      end)
    end,
    submit = function()
      close_conversation()
      M.actions.submit[2](v)
    end,
    browse = function()
      M.actions.browse[2](v)
    end,
    close = close_conversation,
  }
  for lhs, action in pairs(km) do
    if action and acts[action] then
      vim.keymap.set("n", lhs, acts[action], { buffer = buf, nowait = true, silent = true, desc = "rift: " .. action })
    end
  end
  vim.keymap.set("n", "<Esc>", close_conversation, { buffer = buf, nowait = true, silent = true })
  local target = opts.row or (opts.last and c.starts[#c.starts]) or 1
  pcall(api.nvim_win_set_cursor, win, { math.min(target, api.nvim_buf_line_count(buf)), 0 })
  return c
end

--- Redraw the conversation after the PR was fetched again.
function C.refresh_conversation(st)
  local c = M.conversation
  if c and c.st == st and api.nvim_win_is_valid(c.win) then
    render_conversation(c)
  end
end

--- Open the conversation (the C action).
function C.open(...)
  return conversation(...)
end

return C
