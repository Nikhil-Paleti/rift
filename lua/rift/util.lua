-- Small async and path helpers. Every VCS call goes through `M.system`, which
-- runs the process with vim.system and suspends the calling coroutine until it
-- finishes, so nothing ever blocks the editor.
local M = {}

local function report(err)
  vim.schedule(function()
    vim.notify("rift: " .. tostring(err), vim.log.levels.ERROR)
  end)
end

local function resume(co, ...)
  local ok, err = coroutine.resume(co, ...)
  if not ok then
    report(debug.traceback(co, err))
  end
end

--- Number of rift coroutines still running (the tests wait for 0).
M.pending = 0

--- Run `fn(...)` in a new coroutine. Errors are reported, never thrown.
function M.spawn(fn, ...)
  local args = { ... }
  local n = select("#", ...)
  M.pending = M.pending + 1
  local co = coroutine.create(function()
    local ok, err = xpcall(function()
      return fn(unpack(args, 1, n))
    end, debug.traceback)
    M.pending = M.pending - 1
    if not ok then
      report(err)
    end
  end)
  resume(co)
  return co
end

local function in_coroutine()
  local co, main = coroutine.running()
  return co ~= nil and not main
end

--- Run a command and wait for it inside a coroutine.
--- Returns { code, stdout, stderr }.
---@param cmd string[]
---@param opts? { cwd?: string, stdin?: string, env?: table }
function M.system(cmd, opts)
  opts = opts or {}
  local sys_opts = { cwd = opts.cwd, text = false, stdin = opts.stdin, env = opts.env }
  if not in_coroutine() then
    local ok, obj = pcall(vim.system, cmd, sys_opts)
    if not ok then
      return { code = -1, stdout = "", stderr = tostring(obj) }
    end
    local res = obj:wait()
    return { code = res.code, stdout = res.stdout or "", stderr = res.stderr or "" }
  end
  local co = coroutine.running()
  local ok, err = pcall(vim.system, cmd, sys_opts, function(res)
    vim.schedule(function()
      resume(co, { code = res.code, stdout = res.stdout or "", stderr = res.stderr or "" })
    end)
  end)
  if not ok then
    return { code = -1, stdout = "", stderr = tostring(err) }
  end
  return coroutine.yield()
end

--- Inside a coroutine: let the editor handle input and redraw, then go on. For
--- long loops (tens of thousands of rows) so they don't freeze Neovim.
function M.breathe()
  local co = coroutine.running()
  if not co or not in_coroutine() then
    return
  end
  -- A timer, not vim.schedule: a callback scheduled from a scheduled callback runs
  -- in the same batch, before Neovim looks at keys or redraws.
  vim.defer_fn(function()
    resume(co)
  end, 0)
  coroutine.yield()
end

--- Sort `list` in place, stable, by `less`. Inside a coroutine the editor gets a
--- turn every few thousand steps, so tens of thousands of rows don't freeze it.
function M.sort(list, less)
  local n = #list
  if n < 2 then
    return list
  end
  local src, dst = list, {}
  local steps = 0
  local width = 1
  while width < n do
    local i = 1
    while i <= n do
      local mid = math.min(i + width, n + 1)
      local hi = math.min(i + 2 * width, n + 1)
      local a, b, k = i, mid, i
      while a < mid and b < hi do
        if less(src[b], src[a]) then
          dst[k] = src[b]
          b = b + 1
        else
          dst[k] = src[a]
          a = a + 1
        end
        k = k + 1
      end
      while a < mid do
        dst[k] = src[a]
        a, k = a + 1, k + 1
      end
      while b < hi do
        dst[k] = src[b]
        b, k = b + 1, k + 1
      end
      steps = steps + (hi - i)
      if steps >= 20000 then
        steps = 0
        M.breathe()
      end
      i = hi
    end
    src, dst = dst, src
    width = width * 2
  end
  if src ~= list then
    for i = 1, n do
      list[i] = src[i]
    end
  end
  return list
end

--- Run several functions concurrently (each in its own coroutine) and wait
--- for all of them. Returns their first return values, in order.
---@param fns (fun():any)[]
function M.all(fns)
  local results, left = {}, #fns
  if left == 0 then
    return results
  end
  local parent = coroutine.running()
  local waiting = false
  for i, fn in ipairs(fns) do
    M.spawn(function()
      local ok, res = xpcall(fn, debug.traceback)
      if ok then
        results[i] = res
      else
        report(res)
      end
      left = left - 1
      if left == 0 and waiting then
        vim.schedule(function()
          resume(parent)
        end)
      end
    end)
  end
  if left > 0 then
    waiting = true
    coroutine.yield()
  end
  return results
end

--- Split process output into lines without the trailing empty line.
function M.lines(s)
  if s == nil or s == "" then
    return {}
  end
  local out = vim.split(s, "\n", { plain = true })
  if out[#out] == "" then
    out[#out] = nil
  end
  return out
end

--- "3 hours ago" -> "3h", the way the design writes ages. Unknown text is kept.
function M.short_ago(s)
  if not s or s == "" then
    return s
  end
  local units = { second = "s", minute = "m", hour = "h", day = "d", week = "w", month = "mo", year = "y" }
  local n, unit = s:match("^(%d+) (%a-)s? ago$")
  if n and units[unit] then
    return n .. units[unit]
  end
  if s:match("^less than a minute ago") or s == "now" then
    return "now"
  end
  return (s:gsub(" ago$", ""))
end

--- First line of stderr, for short error messages.
function M.first_line(s)
  return (s or ""):match("^%s*([^\n]*)") or ""
end

function M.join(...)
  return table.concat({ ... }, "/"):gsub("//+", "/")
end

function M.dirname(path)
  return path:match("^(.*)/[^/]*$") or ""
end

function M.basename(path)
  return path:match("([^/]*)$") or path
end

--- Path of `abs` relative to `root`, or nil when outside it.
function M.relpath(root, abs)
  root = root:gsub("/+$", "")
  if abs == root then
    return ""
  end
  if abs:sub(1, #root + 1) == root .. "/" then
    return abs:sub(#root + 2)
  end
end

function M.debounce(ms, fn)
  local timer = assert(vim.uv.new_timer())
  local wrapped = function(...)
    local args = { ... }
    timer:stop()
    timer:start(ms, 0, function()
      vim.schedule(function()
        fn(unpack(args))
      end)
    end)
  end
  return wrapped, timer
end

--- Escape a string for use inside a statusline / winbar.
function M.sl_escape(s)
  return (s:gsub("%%", "%%%%"))
end

--- A diff window's winbar: the revision, the path (cut from the left when the
--- window is narrow, so the revision stays) and an optional badge on the right.
function M.winbar(rev, path, badge)
  local s = "%#RiftWinbarRev# " .. M.sl_escape(rev or "") .. " %#RiftWinbarSep#│ %<%#RiftWinbarPath#" .. M.sl_escape(path or "")
  if badge then
    s = s .. " %=%#RiftWinbarBadge# " .. M.sl_escape(badge) .. " "
  end
  return s
end

function M.notify(msg, level)
  vim.notify("rift: " .. msg, level or vim.log.levels.INFO)
end

function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

--- A key description that differs by repo: `git` in git repos, `jj` in jj repos. nil hides
--- the key from the ? popup in that repo (it does nothing there).
function M.by_kind(git, jj)
  return function(a)
    if a and a.kind == "jj" then
      return jj
    end
    return git
  end
end

--- What view 4 holds for this repo: "stash" (git) or "op log" (jj).
function M.shelf_name(a)
  return a and a.kind == "jj" and "op log" or "stash"
end

return M
