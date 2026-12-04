-- GitHub issues: a list to pick from (your open and closed issues, ones
-- assigned to you, all open and all closed, or any GitHub search) and an issue
-- read in a window with its comments. GitHub is reached through the gh CLI
-- (see rift.gh), on the host the repo's own remote points at, like PR review.
local api = vim.api
local util = require("rift.util")
local config = require("rift.config")
local gh = require("rift.gh")

local M = {}

local ns = api.nvim_create_namespace("rift_issue")
M.ns = ns

--- The issue list's views, one GitHub search each. :RiftIssues opens on the first.
M.views = {
  { name = "Mine open", arg = "mine", q = "is:open author:@me", empty = "You have no open issues here", mine = true },
  { name = "Mine closed", arg = "closed", q = "is:closed author:@me", empty = "You have no closed issues here", mine = true },
  { name = "Assigned to me", arg = "assigned", q = "is:open assignee:@me", empty = "No open issues are assigned to you" },
  { name = "All open", arg = "all", q = "is:open", empty = "No open issues" },
  { name = "All closed", arg = "all-closed", q = "is:closed", empty = "No closed issues" },
}

--- The repo this buffer (or the working directory) is in, as git sees it:
--- gh reads the git remotes, so a jj repo needs to be colocated.
local function context(opts)
  local home = opts and opts.adapter or require("rift")._detect(opts)
  if not home then
    return
  end
  if not vim.uv.fs_stat(home.root .. "/.git") then
    return util.warn("GitHub issues read the repo's git remotes: this jj repo needs to be colocated (jj git init --colocate)")
  end
  return home, require("rift.vcs.git").new(home.root)
end

local function state_label(x)
  if x.state ~= "closed" then
    return nil
  end
  return x.reason == "not planned" and "not planned" or "closed"
end

local function issue_item(x, show_author)
  local chunks = { { ("#%-6d"):format(x.number), "RiftHash" }, { " " }, { x.title, "RiftFile" } }
  local function add(text, hl)
    chunks[#chunks + 1] = { "  " .. text, hl }
  end
  local closed = state_label(x)
  if closed then
    add(closed, "RiftDim")
  end
  for _, l in ipairs(x.labels or {}) do
    add(l, "RiftTag")
  end
  if (x.comments or 0) > 0 then
    add(("%d comment%s"):format(x.comments, x.comments == 1 and "" or "s"), "RiftDim")
  end
  local ago = require("rift.pr").ago(x.updated_at)
  if ago ~= "" then
    add(ago, "RiftDim")
  end
  if show_author then
    add(x.author, "RiftPRAuthor")
  end
  local preview = { "# " .. x.title, "", ("#%d by %s · %s"):format(x.number, x.author, closed or "open"), "" }
  vim.list_extend(preview, vim.split(x.body:gsub("\r", ""), "\n", { plain = true }))
  return { chunks = chunks, preview_lines = preview, preview_title = "#" .. x.number, number = x.number }
end

--- The issue list as a rift.ghlist source.
local function source(home, git, repo)
  return {
    noun = "issues",
    title = "Issues",
    views = M.views,
    search = function(q)
      return gh.search_issues(git.root, repo, q)
    end,
    item = issue_item,
    open = function(number)
      M.open(number, { adapter = home })
    end,
  }
end

--- Open issue `number` (a number or "#12"), or list issues on the view named by `number`
--- (see M.views: mine, closed, assigned, all, all-closed), or on your open ones when it's nil.
---@param number? integer|string
---@param opts? { adapter?: table }
function M.open(number, opts)
  local index, perr
  number, index, perr = require("rift.ghlist").parse(M.views, number)
  if perr then
    return util.warn(perr)
  end
  local home, git = context(opts)
  if not home then
    return
  end
  util.spawn(function()
    local repo, err = gh.repo(git)
    if not repo then
      return util.warn(err)
    end
    if not number then
      return require("rift.ghlist").pick(source(home, git, repo), repo.slug, index)
    end
    local x, ierr = gh.issue(git.root, repo, number)
    if not x then
      return util.warn(ierr)
    end
    M.show({ git = git, repo = repo, home = home, issue = x })
  end)
end

-- The issue window ---------------------------------------------------------------------

--- Lines and highlights for an issue, and the first line of each entry
--- (the description, then each comment).
function M.lines(x, width)
  local wrap = require("rift.pr").wrap
  local ago = require("rift.pr").ago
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
  add({ { "#" .. x.number .. " ", "RiftHash" }, { x.title, "RiftStrong" } })
  local closed = state_label(x)
  local meta = { closed and { closed, "RiftDim" } or { "open", "RiftAdded" } }
  if x.reason == "completed" then
    meta[1] = { "closed as completed", "RiftDim" }
  end
  local function more(text, hl)
    meta[#meta + 1] = { " · ", "RiftDim" }
    meta[#meta + 1] = { text, hl or "RiftDim" }
  end
  for _, l in ipairs(x.labels or {}) do
    more(l, "RiftTag")
  end
  if #(x.assignees or {}) > 0 then
    more("assigned to " .. table.concat(x.assignees, ", "))
  end
  add(meta)
  local entries = { { author = x.author, created = x.created, body = x.body, what = "opened the issue" } }
  for _, c in ipairs(x.comments or {}) do
    entries[#entries + 1] = { author = c.author, created = c.created, body = c.body, db = c.db, what = "commented" }
  end
  local hidden = (x.total_comments or 0) - #(x.comments or {})
  -- A thin rule over each comment, so where one ends and the next starts shows.
  local rule = { { " " .. string.rep("─", math.max(8, width - 2)), "RiftBorder" } }
  for i, e in ipairs(entries) do
    add({})
    if i == 2 and hidden > 0 then
      add({ { ("  ⋯ %d older comment%s on GitHub (gx)"):format(hidden, hidden == 1 and "" or "s"), "RiftDim" } })
      add({})
    end
    if i > 1 then
      add(rule)
    end
    starts[#starts + 1] = #lines + 1
    local head = { { e.author, "RiftPRAuthor" }, { " " }, { e.what, "RiftDim" } }
    local when = ago(e.created)
    if when ~= "" then
      head[#head + 1] = { " · " .. when, "RiftDim" }
    end
    add(head)
    local body = wrap(e.body, width - 2)
    if #body == 0 then
      add({ { "  " }, { i == 1 and "No description." or "(no message)", "RiftDim" } })
    end
    for _, l in ipairs(body) do
      add({ { "  " }, { l, "RiftPRBody" } })
    end
  end
  return lines, marks, starts, entries
end

local function render(r)
  local width = api.nvim_win_get_width(r.win)
  local lines, marks, starts, entries = M.lines(r.st.issue, math.min(width, 100))
  r.starts, r.entries = starts, entries
  vim.bo[r.buf].modifiable = true
  api.nvim_buf_set_lines(r.buf, 0, -1, false, lines)
  vim.bo[r.buf].modifiable = false
  api.nvim_buf_clear_namespace(r.buf, ns, 0, -1)
  for _, m in ipairs(marks) do
    api.nvim_buf_set_extmark(r.buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
  pcall(api.nvim_win_set_config, r.win, { title = (" #%d %s "):format(r.st.issue.number, r.st.issue.state == "closed" and "closed" or "issue"), title_pos = "center" })
end

--- The entry (description or comment) under the cursor.
function M.entry(r)
  local row = api.nvim_win_get_cursor(r.win)[1]
  local idx = 1
  for i, s in ipairs(r.starts) do
    if s <= row then
      idx = i
    end
  end
  return r.entries[idx]
end

function M.close()
  local r = M.reader
  M.reader = nil
  if r and api.nvim_win_is_valid(r.win) then
    api.nvim_win_close(r.win, true)
  end
end

--- Fetch the issue again and redraw it. When a newer fetch starts before
--- this one answers, this one's answer is dropped. Runs in a coroutine.
function M.reload(st)
  st.reloads = (st.reloads or 0) + 1
  local seq = st.reloads
  local x, err = gh.issue(st.git.root, st.repo, st.issue.number)
  if st.reloads ~= seq then
    return true
  end
  if not x then
    util.warn(err)
    return false
  end
  st.issue = x
  local r = M.reader
  if r and r.st == st and api.nvim_win_is_valid(r.win) then
    render(r)
  end
  return true
end

local function footer(km)
  local foot = {}
  for _, a in ipairs(M.footer) do
    for lhs, action in pairs(km) do
      if action == a[1] then
        foot[#foot + 1] = lhs .. " " .. a[2]
        break
      end
    end
  end
  return " " .. table.concat(foot, "  ") .. " "
end

--- Keys named in the window's footer, in order.
M.footer = { { "comment", "comment" }, { "reply", "quote reply" }, { "state", "close/reopen" }, { "browse", "GitHub" }, { "help", "keys" }, { "close", "close" } }

--- Show issue state `st` ({ git, repo, home, issue }) in a window over the editor.
---@param opts? { last?: boolean, row?: integer }
function M.show(st, opts)
  opts = opts or {}
  M.close()
  local width = math.min(100, vim.o.columns - 4)
  local height = math.max(5, vim.o.lines - 6)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  pcall(api.nvim_buf_set_name, buf, ("rift://issue/%s/%d"):format(st.repo.slug, st.issue.number))
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = 1,
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " #" .. st.issue.number .. " ",
    title_pos = "center",
    zindex = 50,
  })
  vim.wo[win].winhighlight = "Normal:RiftNormal,FloatBorder:RiftBorder,FloatTitle:RiftTitle"
  vim.wo[win].wrap = true
  vim.wo[win].cursorline = true
  local r = { st = st, win = win, buf = buf }
  M.reader = r
  render(r)
  local km = config.options.keymaps.issue or {}
  pcall(api.nvim_win_set_config, win, { footer = footer(km), footer_pos = "right" })
  for lhs, action in pairs(km) do
    if action and M.actions[action] then
      vim.keymap.set("n", lhs, function()
        M.actions[action][2](r)
      end, { buffer = buf, nowait = true, silent = true, desc = "rift: " .. action })
    end
  end
  vim.keymap.set("n", "<Esc>", M.close, { buffer = buf, nowait = true, silent = true })
  local target = opts.row or (opts.last and r.starts[#r.starts]) or 1
  pcall(api.nvim_win_set_cursor, win, { math.min(target, api.nvim_buf_line_count(buf)), 0 })
  return r
end

local function step(r, dir)
  local row = api.nvim_win_get_cursor(r.win)[1]
  if dir > 0 then
    for _, s in ipairs(r.starts) do
      if s > row then
        return api.nvim_win_set_cursor(r.win, { s, 0 })
      end
    end
  else
    for i = #r.starts, 1, -1 do
      if r.starts[i] < row then
        return api.nvim_win_set_cursor(r.win, { r.starts[i], 0 })
      end
    end
  end
end

--- Write a comment on the issue; `quote` starts it with a quoted entry. The
--- issue window closes while you write and comes back after.
local function comment(r, quote)
  local st = r.st
  local row = api.nvim_win_get_cursor(r.win)[1]
  M.close()
  local initial = quote and require("rift.pr").quote(quote.body)
  local n = st.issue.number
  local sent = false
  local c = require("rift.pr").compose(nil, {
    title = quote and ("reply to " .. quote.author .. " on #" .. n) or ("comment on #" .. n),
    verb = "comment",
    scheme = "issue",
    key = st.repo.slug .. ":" .. n .. ":issue" .. (quote and (":" .. (quote.db or "description")) or ""),
    initial = initial,
    submit = function(text)
      if initial and text == vim.trim(initial) then
        util.warn("nothing written yet")
        return false
      end
      local res, err = gh.comment(st.git.root, st.repo, n, text)
      if not res then
        util.warn("GitHub didn't take the comment: " .. err)
        return false
      end
      sent = true
      util.notify("commented on #" .. n)
      return true
    end,
    on_close = function()
      vim.schedule(function()
        if M.reader then
          return
        end
        M.show(st, { last = sent, row = not sent and row or nil })
        if sent then
          -- The comment is on GitHub: fetch the issue again to show it.
          util.spawn(function()
            local r2 = M.reader
            if M.reload(st) and r2 and M.reader == r2 and api.nvim_win_is_valid(r2.win) then
              pcall(api.nvim_win_set_cursor, r2.win, { r2.starts[#r2.starts], 0 })
            end
          end)
        end
      end)
    end,
  })
  if c and initial then
    api.nvim_win_set_cursor(c.win, { api.nvim_buf_line_count(c.buf), 0 })
    vim.cmd("startinsert")
  end
end

--- x: close the issue as completed or not planned, or reopen a closed one.
--- The menu is the confirmation; Esc leaves the issue as it is.
local function set_state(r)
  local st = r.st
  local x = st.issue
  local choices = x.state == "closed" and { { label = "Reopen #" .. x.number } }
    or {
      { label = "Close #" .. x.number .. " as completed", reason = "completed" },
      { label = "Close #" .. x.number .. " as not planned", reason = "not_planned" },
    }
  vim.ui.select(choices, {
    prompt = ("#%d %s"):format(x.number, x.title),
    format_item = function(c)
      return c.label
    end,
  }, function(c)
    if not c then
      return
    end
    util.spawn(function()
      local res, err = gh.set_issue_state(st.git.root, st.repo, x.number, c.reason)
      if not res then
        return util.warn("GitHub didn't change the issue: " .. err)
      end
      util.notify(c.reason and ("closed #%d as %s"):format(x.number, c.reason:gsub("_", " ")) or ("reopened #" .. x.number))
      M.reload(st)
    end)
  end)
end

M.actions = {
  state = { "close the issue (completed or not planned), or reopen it", set_state },
  comment = { "comment on the issue", function(r) comment(r) end },
  reply = { "reply, quoting the comment under the cursor", function(r) comment(r, M.entry(r)) end },
  next = { "next comment", function(r) step(r, 1) end },
  prev = { "previous comment", function(r) step(r, -1) end },
  refresh = { "fetch the issue again", function(r)
    util.spawn(M.reload, r.st)
  end },
  browse = { "open the issue on GitHub", function(r)
    local url = r.st.issue.url
    if url and vim.ui.open then
      vim.ui.open(url)
    elseif url then
      util.notify(url)
    end
  end },
  help = { "show these keys", function()
    M.help()
  end },
  close = { "close the issue", function()
    M.close()
  end },
}

function M.help_spec()
  return {
    title = "issue",
    groups = {
      { "Issue", { "comment", "reply", "state", "next", "prev", "refresh", "browse", "help", "close" } },
    },
    scopes = { "issue" },
    describe = function(name)
      return M.actions[name] and M.actions[name][1]
    end,
    extra = {},
  }
end

function M.help()
  require("rift.help").open(nil, M.help_spec())
end

return M
