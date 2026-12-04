-- The output log: every push, fetch and pull rift runs, newest first, with a
-- one-line result. Commands run in the background (a spinner shows while they
-- do), so a slow fetch in a big repo never freezes the editor. The branches
-- view shows the log under its list; elsewhere a result arrives as a notification.
local api = vim.api
local util = require("rift.util")

local M = {}

M.entries = {} ---@type table<string, table[]> repo root -> entries, oldest first
local listeners = {}
local MAX = 60
local FRAMES = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local frame, timer = 1, nil

function M.list(root)
  return M.entries[root] or {}
end

--- Called with (root, what) where what is "change" or "tick" (spinner).
function M.subscribe(fn)
  listeners[fn] = true
  return function()
    listeners[fn] = nil
  end
end

local function emit(root, what)
  for fn in pairs(listeners) do
    pcall(fn, root, what)
  end
end

function M.running(root)
  for _, e in ipairs(M.list(root)) do
    if e.running then
      return e
    end
  end
end

local function any_running()
  for root in pairs(M.entries) do
    if M.running(root) then
      return true
    end
  end
end

function M.spinner()
  return FRAMES[frame]
end

local function tick()
  if timer then
    return
  end
  timer = vim.uv.new_timer()
  timer:start(
    100,
    100,
    vim.schedule_wrap(function()
      frame = frame % #FRAMES + 1
      if not any_running() then
        if timer then
          timer:stop()
          timer:close()
          timer = nil
        end
        return
      end
      for root in pairs(M.entries) do
        if M.running(root) then
          emit(root, "tick")
        end
      end
    end)
  )
end

local function lines_of(res)
  local out = {}
  for _, s in ipairs({ res.stdout or "", res.stderr or "" }) do
    for _, l in ipairs(util.lines((s:gsub("\r", "\n")))) do
      if vim.trim(l) ~= "" then
        out[#out + 1] = l
      end
    end
  end
  return out
end

--- One line on what a finished command did.
function M.summarize(kind, res)
  local lines = lines_of(res)
  if res.code ~= 0 then
    for _, l in ipairs(lines) do
      local why = l:match("%[rejected%].-%((.-)%)") or l:match("%[remote rejected%].-%((.-)%)")
      if why then
        return "rejected, " .. why
      end
    end
    for _, l in ipairs(lines) do
      local msg = l:match("^error: (.*)") or l:match("^fatal: (.*)") or l:match("^Error: (.*)")
      if msg then
        return msg
      end
    end
    return lines[#lines] or ("exited with " .. res.code)
  end
  local updates = 0
  for _, l in ipairs(lines) do
    if l:find(" %-> ") or l:match("^%s*Move ") or l:match("^%s*Add ") or l:match("^%s*Delete ") or l:match("^bookmark: ") then
      updates = updates + 1
    end
  end
  local text = table.concat(lines, "\n")
  if kind == "fetch" and text:find("No matching branches found") then
    return "not on the remote"
  end
  if text:find("Everything up%-to%-date") or text:find("Nothing changed") or text:find("Already up to date") or (updates == 0 and kind == "fetch") then
    return "up to date"
  end
  if kind == "fetch" then
    return updates .. (updates == 1 and " ref updated" or " refs updated")
  end
  if kind == "push" then
    if text:find("%(forced update%)") then
      return "forced"
    elseif text:find("%[new branch%]") or text:find("Add bookmark") then
      return "new on the remote"
    elseif text:find("%[deleted%]") or text:find("Delete bookmark") then
      return "deleted on the remote"
    end
    return "updated"
  end
  if kind == "pull" then
    local ff = text:match("Fast%-forward") and "fast-forwarded" or text:match("Successfully rebased") and "rebased" or nil
    return ff or "done"
  end
  return "done"
end

--- argv as one line you could paste in a shell.
function M.shell_join(argv)
  local out = {}
  for i, w in ipairs(argv) do
    out[i] = w:match("^[%w%._/:@%%+=,-]+$") and w or "'" .. w:gsub("'", [['\'']]) .. "'"
  end
  return table.concat(out, " ")
end

--- How long an entry ran, or has been running: "0.4s", "12s", "2m 05s".
function M.elapsed(entry)
  if not entry.started then
    return nil
  end
  local s = entry.secs or (vim.uv.hrtime() - entry.started) / 1e9
  if s < 10 then
    return ("%.1fs"):format(s)
  elseif s < 60 then
    return ("%ds"):format(s)
  end
  return ("%dm %02ds"):format(s / 60, s % 60)
end

local function current_tab_shows_output()
  local s = require("rift.screen").get()
  return s and s.kind == "branches"
end

--- Run a command in the background and log it. Call from a coroutine.
---@param a table adapter
---@param label string what the log line says, e.g. "push origin feature"
---@param args string[] arguments to git / jj
---@param opts? { kind?: string, snapshot?: boolean, quiet?: boolean, env?: table<string, string>, retry?: fun(res: table, notes: string[]): string[]|false|nil, finish?: fun(res: table): string|nil }
---@return table res { code, stdout, stderr }, table entry
---
--- opts.retry is asked after a failed run: new args run again (still one log
--- line), false ends it as a success, nil leaves the failure. Lines it adds to
--- `notes` go in front of the output. opts.finish reads the result first and
--- may say the one-line result itself (and empty a huge stdout).
function M.run(a, label, args, opts)
  opts = opts or {}
  local root = a.root
  M.entries[root] = M.entries[root] or {}
  local list = M.entries[root]
  -- entry.cmd: the command as you'd type it; entry.exact: what really ran,
  -- with every flag rift adds and the environment it sets, ready to paste.
  local entry = { time = os.date("%H:%M"), label = label, running = true, started = vim.uv.hrtime(), cmd = a.kind .. " " .. M.shell_join(args) }
  list[#list + 1] = entry
  while #list > MAX do
    table.remove(list, 1)
  end
  tick()
  emit(root, "change")
  local function exec(argv)
    entry.cmd = a.kind .. " " .. M.shell_join(argv)
    local cmd = a.kind == "jj" and a:cmd(argv, opts.snapshot ~= false) or a:cmd(argv)
    local env = { GIT_TERMINAL_PROMPT = "0", GIT_EDITOR = "true" }
    local set = {}
    for k, v in pairs(opts.env or {}) do
      env[k] = v
    end
    for k, v in pairs(env) do
      set[#set + 1] = k .. "=" .. M.shell_join({ v })
    end
    table.sort(set)
    entry.exact = table.concat(set, " ") .. " " .. M.shell_join(cmd)
    -- Tagged with the entry, so the output drawer shows this run once, as the action.
    return util.system(cmd, { cwd = root, env = env, action = entry })
  end
  local res = exec(args)
  local notes = {}
  while opts.retry and res.code ~= 0 do
    local again = opts.retry(res, notes)
    if again == false then
      res = { code = 0, stdout = "", stderr = "" }
    elseif again then
      res = exec(again)
    end
    if not again then
      break
    end
  end
  if #notes > 0 then
    res.stderr = table.concat(notes, "\n") .. "\n" .. (res.stderr or "")
  end
  entry.running = false
  entry.secs = (vim.uv.hrtime() - entry.started) / 1e9
  entry.ok = res.code == 0
  local note = opts.finish and opts.finish(res)
  entry.note = note or M.summarize(opts.kind, res)
  entry.lines = lines_of(res)
  emit(root, "change")
  if not opts.quiet and not current_tab_shows_output() then
    local msg = label .. ": " .. entry.note
    if entry.ok then
      util.notify(msg)
    else
      util.warn(msg)
    end
  end
  return res, entry
end

--- The full output of one entry, in a float.
function M.show(entry)
  if not entry then
    return
  end
  local lines = { "$ " .. (entry.exact or entry.cmd), "" }
  if entry.started then
    table.insert(lines, 2, (entry.running and "running for " or "took ") .. M.elapsed(entry))
  end
  vim.list_extend(lines, entry.lines or { entry.running and "running…" or "(no output)" })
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
    title = " " .. entry.label .. " ",
    title_pos = "center",
    footer = " q close ",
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
  return win, buf
end

return M
