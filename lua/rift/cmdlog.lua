-- A record of every command rift runs, kept per repository, so a view can show
-- what ran, how long it took and how it ended. util.system and util.system_split
-- record here; nothing in this module runs a command or draws anything.
--
-- Entries stay small on purpose: a read can print tens of thousands of lines (the
-- remote bookmark list of a big monorepo), so only its line and byte counts are
-- kept, never the output itself. Only the end of stderr is kept, so a failure can
-- say why.
local M = {}

--- Entries kept per repository; the oldest fall off.
M.MAX = 500
--- Lines and bytes of stderr kept from the end.
M.TAIL_LINES = 20
M.TAIL_BYTES = 4096

local logs = {} -- root -> entries, oldest first
local listeners = {}
local seq = 0
local groups = setmetatable({}, { __mode = "k" }) -- coroutine -> group id
local next_group = 0

-- Environment variables whose values are never kept.
local SECRET = { "TOKEN", "SECRET", "PASSWORD", "PASSPHRASE", "_KEY$", "^KEY$" }

local function secret(name)
  local up = name:upper()
  for _, p in ipairs(SECRET) do
    if up:find(p) then
      return true
    end
  end
  return false
end

local function strip_slash(p)
  return (p:gsub("/+$", ""))
end

local FLAGS = {
  git = { ["-C"] = true, ["--git-dir"] = true },
  jj = { ["-R"] = true, ["--repository"] = true },
}

--- The repository a command ran in: the -C / -R / --git-dir it was given, else
--- its working directory. A git dir maps back to its working tree, so commands
--- run against `<root>/.git` or jj's backing repo land with the rest. Only the
--- first such flag counts: later ones belong to the subcommand (git commit -C).
---@param cmd string[]
---@param cwd? string
---@return string
function M.root_of(cmd, cwd)
  local flags = FLAGS[cmd[1]] or {}
  for i = 2, #cmd - 1 do
    if flags[cmd[i]] then
      local dir = strip_slash(cmd[i + 1])
      dir = dir:gsub("/%.jj/repo/store/git$", ""):gsub("/%.git$", "")
      return dir
    end
  end
  return cwd and strip_slash(cwd) or ""
end

local function count_lines(s)
  if s == "" then
    return 0
  end
  local n, at = 0, 1
  while true do
    local nl = s:find("\n", at, true)
    if not nl then
      break
    end
    n, at = n + 1, nl + 1
  end
  if at <= #s then
    n = n + 1 -- last line without a newline
  end
  return n
end

local function tail(s)
  if s == "" then
    return ""
  end
  if #s > M.TAIL_BYTES then
    s = s:sub(-M.TAIL_BYTES)
    local nl = s:find("\n", 1, true)
    if nl then
      s = s:sub(nl + 1)
    end
  end
  local lines = vim.split((s:gsub("%s+$", "")), "\n", { plain = true })
  if #lines > M.TAIL_LINES then
    lines = vim.list_slice(lines, #lines - M.TAIL_LINES + 1)
  end
  return table.concat(lines, "\n")
end

local function notify(entry)
  for _, fn in ipairs(listeners) do
    pcall(fn, entry.root, entry)
  end
end

--- The group of the calling coroutine: commands run by the same coroutine (one
--- refresh, one action) share it, so a view can fold them into one line.
local function group()
  local co = coroutine.running()
  if not co then
    return 0
  end
  local g = groups[co]
  if not g then
    next_group = next_group + 1
    g = next_group
    groups[co] = g
  end
  return g
end

--- Record that `cmd` started. Returns the entry to pass to M.finish.
---@param cmd string[]
---@param opts? { cwd?: string, env?: table, action?: table }
function M.start(cmd, opts)
  opts = opts or {}
  seq = seq + 1
  local env
  if opts.env then
    env = {}
    for k, v in pairs(opts.env) do
      env[k] = secret(k) and "…" or v
    end
  end
  local entry = {
    id = seq,
    root = M.root_of(cmd, opts.cwd),
    cmd = vim.list_slice(cmd),
    cwd = opts.cwd,
    env = env,
    group = group(),
    action = opts.action, -- the rift.output entry this command ran for, if any
    time = os.date("%H:%M:%S"),
    started = vim.uv.hrtime(),
    running = true,
  }
  local list = logs[entry.root]
  if not list then
    list = {}
    logs[entry.root] = list
  end
  list[#list + 1] = entry
  while #list > M.MAX do
    table.remove(list, 1)
  end
  notify(entry)
  return entry
end

--- Record how `entry` ended. `res` is { code, stdout, stderr }.
function M.finish(entry, res)
  entry.running = false
  entry.secs = (vim.uv.hrtime() - entry.started) / 1e9
  entry.code = res.code
  local out = res.stdout or ""
  entry.out_bytes = #out
  entry.out_lines = count_lines(out)
  entry.stderr = tail(res.stderr or "")
  notify(entry)
end

--- Entries for `root`, oldest first. Don't change them.
---@param root string
function M.list(root)
  return logs[strip_slash(root or "")] or {}
end

--- Call `fn(root, entry)` whenever an entry starts or finishes. Returns a
--- function that stops the calls.
function M.subscribe(fn)
  listeners[#listeners + 1] = fn
  return function()
    for i, f in ipairs(listeners) do
      if f == fn then
        table.remove(listeners, i)
        return
      end
    end
  end
end

--- Forget everything recorded for `root`, or for every repository.
function M.clear(root)
  if root then
    logs[strip_slash(root)] = nil
  else
    logs = {}
  end
end

return M
