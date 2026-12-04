-- The output drawer: what rift ran in a repository, newest first. Actions (push,
-- fetch, new change…) get a line with their result and the command under it;
-- the reads behind a refresh fold into one line you can open with <Tab>. Any
-- screen can show it in a window of its own: render into a buffer, put the
-- keys on that buffer, and attach to keep it current.
--
-- It only reads what rift.output and rift.cmdlog recorded: drawing it never runs
-- a command, and it only redraws while its window is on screen, at most every
-- 100 ms however many commands finish.
local api = vim.api
local cmdlog = require("rift.cmdlog")
local output = require("rift.output")
local util = require("rift.util")

local M = {}

local FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local INDENT = "         "

--- Per repository: which groups are open, and whether only actions show.
M.state = {} ---@type table<string, { open: table<integer, boolean>, actions_only: boolean }>

local function state(root)
  local st = M.state[root]
  if not st then
    st = { open = {}, actions_only = false }
    M.state[root] = st
  end
  return st
end

--- A spinner frame from the clock, so every drawer turns in step with no shared timer.
function M.spinner()
  return FRAMES[math.floor(vim.uv.hrtime() / 1e8) % #FRAMES + 1]
end

-- Flags rift adds to every call: they say how to run, not what to do, so the
-- short form leaves them out. Values are the number of words each takes.
local PLUMBING = {
  git = { ["-C"] = 2, ["--git-dir"] = 2, ["-c"] = 2, ["--no-pager"] = 1, ["--no-optional-locks"] = 1 },
  jj = { ["-R"] = 2, ["--repository"] = 2, ["--no-pager"] = 1, ["--color=never"] = 1, ["--ignore-working-copy"] = 1 },
}

local function clip(word)
  local first = word:match("^[^\n]*")
  if #first > 60 then
    return first:sub(1, 57) .. "…"
  elseif first ~= word then
    return first .. "…"
  end
  return word
end

--- The command as you'd type it: rift's plumbing flags left out, long or
--- multi-line arguments (a GraphQL query) cut short.
---@param cmd string[]
function M.short(cmd)
  local tool = vim.fs.basename(cmd[1] or "")
  local skip = PLUMBING[tool] or {}
  local out = { tool }
  local i = 2
  while i <= #cmd do
    local n = skip[cmd[i]]
    if n and #out == 1 then
      i = i + n -- only flags before the subcommand are rift's
    else
      out[#out + 1] = clip(cmd[i])
      i = i + 1
    end
  end
  return output.shell_join(out)
end

--- The tool and its subcommand: "jj log", "git status", "gh api".
function M.verb(cmd)
  return M.short(cmd):match("^(%S+%s*%S*)") or ""
end

--- What really ran, with the environment rift set, ready to paste.
function M.exact(e)
  local set = {}
  for k, v in pairs(e.env or {}) do
    set[#set + 1] = k .. "=" .. output.shell_join({ v })
  end
  table.sort(set)
  set[#set + 1] = output.shell_join(e.cmd)
  return table.concat(set, " ")
end

local function took(secs)
  return output.elapsed({ started = 0, secs = secs })
end

--- The rows to draw for `root`, newest first. A row is { kind = "action", entry }
--- for an output.run entry, or { kind = "group", id, entries } for the other
--- commands one coroutine ran.
function M.rows(root)
  local rows = {}
  for _, e in ipairs(output.list(root)) do
    rows[#rows + 1] = { kind = "action", entry = e, started = e.started or 0 }
  end
  if not state(root).actions_only then
    local by = {}
    for _, e in ipairs(cmdlog.list(root)) do
      if not e.action then
        local g = by[e.group]
        if not g then
          g = { kind = "group", id = e.group, entries = {}, started = e.started }
          by[e.group] = g
          rows[#rows + 1] = g
        end
        g.entries[#g.entries + 1] = e
      end
    end
  end
  table.sort(rows, function(a, b)
    return a.started > b.started
  end)
  return rows
end

local function group_summary(g)
  local running, failed, first, last = false, 0, math.huge, 0
  local names, seen = {}, {}
  for _, e in ipairs(g.entries) do
    running = running or e.running
    if not e.running and e.code ~= 0 then
      failed = failed + 1
    end
    first = math.min(first, e.started)
    last = math.max(last, e.running and vim.uv.hrtime() or (e.started + (e.secs or 0) * 1e9))
    local verb = M.verb(e.cmd)
    if not seen[verb] then
      seen[verb] = true
      names[#names + 1] = verb
    end
  end
  return { running = running, failed = failed, secs = (last - first) / 1e9, names = names }
end

local function line(lines, marks, chunks)
  local text, col = {}, 0
  for _, c in ipairs(chunks) do
    local s = c[1] or ""
    text[#text + 1] = s
    if c[2] and s ~= "" then
      marks[#marks + 1] = { #lines, col, col + #s, c[2] }
    end
    col = col + #s
  end
  lines[#lines + 1] = table.concat(text)
end

local function mark_of(e)
  if e.running then
    return { M.spinner(), "RiftAccent" }
  elseif e.ok or e.code == 0 then
    return { "✓", "RiftAdded" }
  end
  return { "✗", "RiftRemoved" }
end

--- Lines, highlight marks and a line -> row map for `root`.
---@return string[] lines, table[] marks, table<integer, table> map
function M.render(root)
  local lines, marks, map = {}, {}, {}
  local st = state(root)
  local rows = M.rows(root)
  if #rows == 0 then
    line(lines, marks, { { "  " }, { "commands rift runs land here", "RiftDim" } })
  end
  for _, row in ipairs(rows) do
    if row.kind == "action" then
      local e = row.entry
      local chunks = { { "  " }, { e.time, "RiftDim" }, { " " }, mark_of(e), { " " }, { e.label, "RiftFile" } }
      if e.note then
        chunks[#chunks + 1] = { " · " .. e.note, "RiftDim" }
      elseif e.running then
        chunks[#chunks + 1] = { " · running", "RiftDim" }
      end
      local t = output.elapsed(e)
      if t then
        chunks[#chunks + 1] = { " · " .. t, "RiftDim" }
      end
      line(lines, marks, chunks)
      map[#lines] = row
      line(lines, marks, { { INDENT }, { "$ " .. e.cmd, "RiftDim" } })
      map[#lines] = row
    else
      local g = row
      local sum = group_summary(g)
      local open = st.open[g.id]
      local time = g.entries[1].time:sub(1, 5)
      if #g.entries == 1 then
        local e = g.entries[1]
        line(lines, marks, {
          { "  " }, { time, "RiftDim" }, { " " }, mark_of(e), { " " }, { "$ " .. M.short(e.cmd), "RiftDim" },
          { e.running and "" or (" · " .. took(e.secs)), "RiftDim" },
        })
        map[#lines] = { kind = "cmd", entry = e }
      else
        local m = sum.running and { M.spinner(), "RiftAccent" } or { open and "▾" or "▸", "RiftDim" }
        local chunks = { { "  " }, { time, "RiftDim" }, { " " }, m, { " " }, { #g.entries .. " commands", "RiftDim" }, { " · " .. table.concat(sum.names, ", "), "RiftDim" } }
        if sum.failed > 0 then
          chunks[#chunks + 1] = { " · " .. sum.failed .. " failed", "RiftRemoved" }
        end
        if not sum.running then
          chunks[#chunks + 1] = { " · " .. took(sum.secs), "RiftDim" }
        end
        line(lines, marks, chunks)
        map[#lines] = g
        if open then
          for _, e in ipairs(g.entries) do
            line(lines, marks, { { INDENT }, mark_of(e), { " " }, { "$ " .. M.short(e.cmd), "RiftDim" }, { e.running and "" or (" · " .. took(e.secs)), "RiftDim" } })
            map[#lines] = { kind = "cmd", entry = e }
          end
        end
      end
    end
  end
  return lines, marks, map
end

--- The drawer window's winbar for `root`.
function M.winbar(root, extra)
  local now = ""
  for _, row in ipairs(M.rows(root)) do
    local e = row.kind == "action" and row.entry or nil
    if e and e.running then
      local t = output.elapsed(e)
      now = "%#RiftAccent#" .. M.spinner() .. " %#RiftWinbarPath#" .. util.sl_escape(e.label) .. (t and (" · " .. t) or "")
      break
    end
  end
  local only = state(root).actions_only and "%#RiftWinbarPath#actions only " or ""
  return "%#RiftWinbarRev# output %#RiftWinbarSep#│ " .. only .. now
    .. "%=%#RiftKey#⏎%#RiftDim# full  %#RiftKey#y%#RiftDim# copy  %#RiftKey#a%#RiftDim# actions only  %#RiftKey#<Tab>%#RiftDim# open"
    .. (extra or "") .. " "
end

--- Anything still running for `root`?
function M.running(root)
  for _, e in ipairs(output.list(root)) do
    if e.running then
      return true
    end
  end
  for _, e in ipairs(cmdlog.list(root)) do
    if e.running then
      return true
    end
  end
  return false
end

--- The full record of one command in a float: how it ended, what you'd type,
--- what rift ran, and the end of stderr.
function M.show_cmd(e)
  local lines = {}
  local head = e.running and ("running · " .. output.elapsed(e)) or ((e.code == 0 and "✓ exit 0" or ("✗ exit " .. tostring(e.code))) .. " · " .. took(e.secs))
  lines[#lines + 1] = head .. " · " .. e.time .. (e.root ~= "" and (" · " .. vim.fn.fnamemodify(e.root, ":~")) or "")
  vim.list_extend(lines, { "", "you'd type", "  " .. M.short(e.cmd), "rift ran", "  " .. M.exact(e), "" })
  if not e.running then
    lines[#lines + 1] = ("output: %d %s, %d bytes (not kept)"):format(e.out_lines, e.out_lines == 1 and "line" or "lines", e.out_bytes)
    if e.stderr ~= "" then
      vim.list_extend(lines, { "", "stderr, last lines" })
      for _, l in ipairs(vim.split(e.stderr, "\n", { plain = true })) do
        lines[#lines + 1] = "  " .. l
      end
    end
  end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  local width = 20
  for _, l in ipairs(lines) do
    width = math.max(width, vim.fn.strdisplaywidth(l))
  end
  width = math.min(width + 2, math.floor(vim.o.columns * 0.8))
  local height = math.min(#lines, math.floor(vim.o.lines * 0.6))
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " " .. M.verb(e.cmd) .. " ",
    title_pos = "center",
    footer = " y copy  q close ",
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].winhighlight = "Normal:RiftNormal,FloatBorder:RiftBorder,FloatTitle:RiftTitle"
  for _, lhs in ipairs({ "q", "<Esc>", "<CR>" }) do
    vim.keymap.set("n", lhs, function()
      if api.nvim_win_is_valid(win) then
        api.nvim_win_close(win, true)
      end
    end, { buffer = buf, nowait = true })
  end
  vim.keymap.set("n", "y", function()
    M.copy(M.short(e.cmd))
  end, { buffer = buf, nowait = true })
  return win, buf
end

--- Put `text` in the unnamed register and, when there is one, the clipboard.
function M.copy(text)
  vim.fn.setreg('"', text)
  pcall(vim.fn.setreg, "+", text)
  util.notify("copied: " .. text)
end

--- Keys for a drawer buffer. `root()` gives the repository, `win()` the drawer
--- window and `redraw()` draws it again; `map()` gives the line -> row map of
--- the last render.
function M.keys(root, win, map, redraw)
  local function row()
    local w = win()
    if not (w and api.nvim_win_is_valid(w)) then
      return nil
    end
    return (map() or {})[api.nvim_win_get_cursor(w)[1]]
  end
  return {
    ["<CR>"] = function()
      local r = row()
      if not r then
        return
      end
      if r.kind == "action" then
        output.show(r.entry)
      elseif r.kind == "cmd" then
        M.show_cmd(r.entry)
      elseif r.kind == "group" then
        M.show_cmd(r.entries[#r.entries])
      end
    end,
    ["<Tab>"] = function()
      local r = row()
      if r and r.kind == "group" then
        local open = state(root()).open
        open[r.id] = not open[r.id] or nil
        redraw()
      end
    end,
    a = function()
      local st = state(root())
      st.actions_only = not st.actions_only
      redraw()
    end,
    y = function()
      local r = row()
      if not r then
        return
      end
      if r.kind == "action" then
        M.copy(r.entry.cmd)
      elseif r.kind == "cmd" then
        M.copy(M.short(r.entry.cmd))
      elseif r.kind == "group" then
        local cmds = {}
        for _, e in ipairs(r.entries) do
          cmds[#cmds + 1] = M.short(e.cmd)
        end
        M.copy(table.concat(cmds, "\n"))
      end
    end,
  }
end

--- Keep a drawer current. `opts.root` is the repository, `opts.visible()` says
--- whether its window is on screen and `opts.draw()` draws it. Redraws at most
--- every 100 ms, and keeps the spinner turning while something runs. Returns a
--- function that stops it.
---@param opts { root: string, visible: fun(): boolean, draw: fun() }
function M.attach(opts)
  local stopped, queued = false, false
  local function schedule()
    if queued or stopped then
      return
    end
    queued = true
    vim.defer_fn(function()
      queued = false
      if stopped or not opts.visible() then
        return
      end
      opts.draw()
      if M.running(opts.root) then
        schedule()
      end
    end, 100)
  end
  local function on(root)
    if root == opts.root then
      schedule()
    end
  end
  local stop_log = cmdlog.subscribe(on)
  local stop_out = output.subscribe(on)
  return function()
    stopped = true
    stop_log()
    stop_out()
  end
end

-- The drawer window on any rift tab --------------------------------------------------

--- The repository of the rift screen in each tab, for the hint bar's ticker.
M.roots = {} ---@type table<integer, string>

-- The ticker ---------------------------------------------------------------------

local function esc(s)
  return (s:gsub("%%", "%%%%"))
end

--- The key that shows the drawer from `win`, as the hint bar should show it.
local function drawer_key(win)
  if not (win and api.nvim_win_is_valid(win)) then
    return nil
  end
  for _, m in ipairs(api.nvim_buf_get_keymap(api.nvim_win_get_buf(win), "n")) do
    if m.desc and m.desc:match(": output$") then
      return (m.lhs == "!" or #m.lhs <= 1) and m.lhs or "<leader>" .. m.lhs:sub(-1)
    end
  end
  return nil
end

--- The right end of the hint bar while the drawer is hidden: the command running
--- now (or the last one) and the key that shows the rest. Statusline format.
function M.ticker(tab, focus)
  local root = M.roots[tab]
  if not root or M.is_open(tab) then
    return nil
  end
  local list = cmdlog.list(root)
  local e
  for i = #list, 1, -1 do
    if list[i].running then
      e = list[i]
      break
    end
  end
  e = e or list[#list]
  local out = {}
  if e then
    local mark
    if e.running then
      mark = "%#RiftKey#" .. M.spinner()
    elseif e.code == 0 then
      mark = "%#RiftAdded#✓"
    else
      mark = "%#RiftRemoved#✗"
    end
    out[#out + 1] = mark .. "%#RiftDim# " .. esc(M.verb(e.cmd)) .. " · " .. (output.elapsed(e) or "")
  end
  local key = drawer_key(focus)
  if key then
    out[#out + 1] = "%#RiftKey#" .. esc(key) .. "%#RiftDim# output"
  end
  return #out > 0 and table.concat(out, "   ") or nil
end

-- Keep the ticker current: redraw the hint bars of tabs whose repository ran
-- something, at most every 100 ms, and keep going while a command runs.
local watching, queued = false, false
local watch

local function tick()
  queued = false
  local again = false
  for tab, root in pairs(M.roots) do
    if not api.nvim_tabpage_is_valid(tab) then
      M.roots[tab] = nil
    elseif not M.is_open(tab) then
      require("rift.hintbar").update(tab)
      again = again or M.running(root)
    end
  end
  if again and not queued then
    queued = true
    vim.defer_fn(tick, 100)
  end
end

local function on_command()
  if not queued then
    queued = true
    vim.defer_fn(tick, 100)
  end
end

watch = function()
  if watching then
    return
  end
  watching = true
  cmdlog.subscribe(on_command)
end

local tabs = {} -- tabpage -> { win, buf, root, map, stop }

--- Should a drawer show? `!` sets this, so it stays the way you left it as you
--- move between screens. Starts closed: the hint bar says what last ran.
M.wanted = false

local function height()
  return math.max(6, math.floor(vim.o.lines * 0.25))
end

local function draw(d)
  if not (d.win and api.nvim_win_is_valid(d.win) and api.nvim_buf_is_valid(d.buf)) then
    return
  end
  local lines, marks, map = M.render(d.root)
  d.map = map
  vim.bo[d.buf].modifiable = true
  api.nvim_buf_set_lines(d.buf, 0, -1, false, lines)
  vim.bo[d.buf].modifiable = false
  api.nvim_buf_clear_namespace(d.buf, d.ns, 0, -1)
  for _, m in ipairs(marks) do
    pcall(api.nvim_buf_set_extmark, d.buf, d.ns, m[1], m[2], { end_col = m[3], hl_group = m[4] })
  end
  vim.wo[d.win].winbar = M.winbar(d.root, "  %#RiftKey#!%#RiftDim# hide")
end

--- The drawer on `tab`: { win, buf, root }, or nil.
function M.get(tab)
  return tabs[tab or api.nvim_get_current_tabpage()]
end

--- Is a drawer open on `tab`?
function M.is_open(tab)
  local d = tabs[tab or api.nvim_get_current_tabpage()]
  return d ~= nil and d.win ~= nil and api.nvim_win_is_valid(d.win)
end

--- Close the drawer on `tab`, if there is one.
function M.close(tab)
  tab = tab or api.nvim_get_current_tabpage()
  local d = tabs[tab]
  tabs[tab] = nil
  if not d then
    return
  end
  if d.stop then
    d.stop()
  end
  if d.win and api.nvim_win_is_valid(d.win) then
    pcall(api.nvim_win_close, d.win, true)
  end
  if d.buf and api.nvim_buf_is_valid(d.buf) then
    pcall(api.nvim_buf_delete, d.buf, { force = true })
  end  require("rift.hintbar").update(tab)
end

--- Open a drawer for `root` across the bottom of the current tab, above the hint
--- bar. Focus stays where it was.
function M.open(root)
  local tab = api.nvim_get_current_tabpage()
  if M.is_open(tab) then
    return
  end
  M.close(tab)
  local cur = api.nvim_get_current_win()
  local d = { root = root, ns = api.nvim_create_namespace("rift_drawer") }
  d.buf = api.nvim_create_buf(false, true)
  vim.bo[d.buf].bufhidden = "wipe"
  vim.bo[d.buf].swapfile = false
  vim.bo[d.buf].filetype = "riftoutput"
  pcall(api.nvim_buf_set_name, d.buf, "rift://output/" .. tab)
  vim.cmd("botright " .. height() .. "split")
  d.win = api.nvim_get_current_win()
  api.nvim_win_set_buf(d.win, d.buf)
  for k, v in pairs({
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    statuscolumn = "",
    cursorline = true,
    wrap = false,
    spell = false,
    list = false,
    winfixheight = true,
  }) do
    pcall(api.nvim_set_option_value, k, v, { win = d.win, scope = "local" })
  end
  tabs[tab] = d
  require("rift.hintbar").to_bottom(tab)
  local close = function()
    M.wanted = false
    M.close(tab)
  end
  local keys = M.keys(function()
    return d.root
  end, function()
    return d.win
  end, function()
    return d.map
  end, function()
    draw(d)
  end)
  keys.q = close
  keys["!"] = close
  for lhs, fn in pairs(keys) do
    vim.keymap.set("n", lhs, fn, { buffer = d.buf, nowait = true, silent = true })
  end
  vim.w[d.win].rift_hints = require("rift.hintbar").format({
    { "<CR>", "full command" },
    { "<Tab>", "open" },
    { "a", "actions only" },
    { "y", "copy" },
    { "q", "hide" },
  })
  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(d.win),
    once = true,
    callback = function()
      if tabs[tab] == d then
        tabs[tab] = nil
        if d.stop then
          d.stop()
        end
      end
      vim.schedule(function()
        require("rift.hintbar").update(tab)
      end)
    end,
  })
  d.stop = M.attach({
    root = root,
    visible = function()
      return d.win ~= nil and api.nvim_win_is_valid(d.win)
    end,
    draw = function()
      draw(d)
    end,
  })
  draw(d)
  if api.nvim_win_is_valid(cur) then
    api.nvim_set_current_win(cur)
  end
end

--- Show or hide the drawer on the current tab. The choice carries to the next
--- screen you open.
function M.toggle(root)
  if M.is_open() then
    M.wanted = false
    M.close()
  else
    M.wanted = true
    M.open(root)
  end
end

--- For a screen that just opened: show the drawer if you left it showing.
function M.restore(root)
  M.roots[api.nvim_get_current_tabpage()] = root
  watch()
  if M.wanted then
    M.open(root)
  end
end

return M
