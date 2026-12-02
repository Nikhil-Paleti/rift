-- Remote branch names without their commits.
--
-- refresh() lists each remote's branches with git ls-remote (names and ids,
-- nothing downloaded), keeps the list in <git dir>/rift/remote-names/<remote>,
-- and drops the remote branches that are gone from the remote, as a fetch
-- with --prune would: git deletes the remote-tracking refs; jj fetches just
-- those names, which deletes the remote bookmarks (and a tracked local one
-- that didn't move, as any jj fetch does).
--
-- The branches view reads the list to show branches it hasn't fetched yet.
-- Fetching everything makes it stale, so that clears it.
local util = require("rift.util")
local output = require("rift.output")

local M = {}

local BATCH = 200 -- names per jj fetch that drops deleted bookmarks
local dirs = {} -- adapter root -> git dir

--- The git directory behind the repo (shared by every worktree / workspace).
function M.git_dir(a)
  if dirs[a.root] then
    return dirs[a.root]
  end
  local dir
  local colocated = a.root .. "/.git"
  local st = vim.uv.fs_stat(colocated)
  if a.kind == "jj" and st and st.type == "directory" then
    dir = colocated -- colocated: no need to ask jj (each call costs in a big repo)
  elseif a.kind == "jj" then
    local res = a:run({ "git", "root" })
    dir = res.code == 0 and vim.trim(res.stdout) or nil
  else
    local res = a:run({ "rev-parse", "--path-format=absolute", "--git-common-dir" })
    dir = res.code == 0 and vim.trim(res.stdout) or nil
  end
  if dir and dir ~= "" then
    dirs[a.root] = dir
  end
  return dirs[a.root]
end

local function file(a, rem)
  local dir = M.git_dir(a)
  return dir and (dir .. "/rift/remote-names/" .. rem:gsub("[/%%]", function(c)
    return ("%%%02X"):format(c:byte())
  end))
end

local memo = {} -- path -> { mtime, names, by } so a view refresh doesn't re-read 70k lines

--- Every remote's saved names: { [remote] = { names = { {branch, id}… },
--- by = { [branch] = id }, time } }. Remotes never refreshed are left out.
function M.read(a, remotes)
  local out = {}
  for _, rem in ipairs(remotes) do
    local path = file(a, rem)
    local st = path and vim.uv.fs_stat(path)
    if st then
      local m = memo[path]
      if not (m and m.mtime == st.mtime.sec and m.nsec == st.mtime.nsec and m.size == st.size) then
        local list, by = {}, {}
        local f = io.open(path, "rb")
        if f then
          for line in f:lines() do
            local id, branch = line:match("^(%x+)\t(.+)$")
            if id then
              list[#list + 1] = { branch, id }
              by[branch] = id
            end
          end
          f:close()
        end
        m = { mtime = st.mtime.sec, nsec = st.mtime.nsec, size = st.size, names = list, by = by }
        memo[path] = m
      end
      out[rem] = { names = m.names, by = m.by, time = m.mtime }
    end
  end
  return out
end

--- Which of these commit ids aren't in the repo: { [id] = true }.
function M.missing(a, ids)
  local dir = M.git_dir(a)
  if not dir or #ids == 0 then
    return {}
  end
  local res = util.system({ "git", "--git-dir", dir, "cat-file", "--batch-check" }, { stdin = table.concat(ids, "\n") .. "\n" })
  local out = {}
  for id in res.stdout:gmatch("(%x+) missing") do
    out[id] = true
  end
  return out
end

--- Forget every saved list (after a fetch of everything).
function M.clear(a)
  local dir = M.git_dir(a)
  if dir then
    vim.fn.delete(dir .. "/rift/remote-names", "rf")
  end
end

local function write(a, rem, list)
  local path = file(a, rem)
  if not path then
    return
  end
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local lines = {}
  for _, e in ipairs(list) do
    lines[#lines + 1] = e[2] .. "\t" .. e[1]
  end
  local tmp = path .. ".tmp"
  local f = assert(io.open(tmp, "wb"))
  f:write(table.concat(lines, "\n"), #lines > 0 and "\n" or "")
  f:close()
  vim.uv.fs_rename(tmp, path)
end

--- git ls-remote --heads, as one output log line. ls-remote runs in git for jj
--- too (jj has none), against jj's git store.
local function ls_remote(a, rem, label, note)
  local dir = M.git_dir(a)
  if not dir then
    return nil
  end
  local git = setmetatable({ kind = "git", root = a.root }, {
    __index = {
      cmd = function(_, args)
        return vim.list_extend({ "git", "--git-dir", dir }, args)
      end,
    },
  })
  local list
  output.run(git, label, { "ls-remote", "--heads", rem }, {
    kind = "fetch",
    finish = function(res)
      if res.code ~= 0 then
        return nil
      end
      list = {}
      for id, branch in res.stdout:gmatch("(%x+)\trefs/heads/([^\n]+)") do
        list[#list + 1] = { branch, id }
      end
      res.stdout = "" -- tens of thousands of lines: the log keeps only the summary
      return note(list)
    end,
  })
  return list
end

--- Every remote-tracking ref (git) or remote bookmark (jj) on `rem`, by name.
local function have(a, rem)
  local out = {}
  if a.kind == "jj" then
    local res = a:run({ "bookmark", "list", "--remote", "exact:" .. rem, "-T", 'if(remote, name ++ "\\n", "")' })
    for _, n in ipairs(util.lines(res.stdout)) do
      out[n] = true
    end
  else
    local prefix = "refs/remotes/" .. rem .. "/"
    local res = a:run({ "for-each-ref", "--format=%(refname)", prefix })
    for _, full in ipairs(util.lines(res.stdout)) do
      local n = full:sub(#prefix + 1)
      if n ~= "HEAD" then
        out[n] = true
      end
    end
  end
  return out
end

local function plural(n, what)
  return n .. " " .. what .. (n == 1 and "" or what:sub(-2) == "ch" and "es" or "s")
end

--- Drop what's gone from `rem`, as a fetch with --prune would.
local function prune(a, rem, gone)
  if #gone == 0 then
    return
  end
  if a.kind == "jj" then
    for i = 1, #gone, BATCH do
      local args = { "git", "fetch", "--remote", "exact:" .. rem }
      for j = i, math.min(i + BATCH - 1, #gone) do
        vim.list_extend(args, { "-b", "exact:" .. gone[j] })
      end
      output.run(a, ("drop %s gone from %s"):format(plural(math.min(BATCH, #gone - i + 1), "bookmark"), rem), args, { kind = "fetch", quiet = true })
    end
    return
  end
  local lines = {}
  for _, n in ipairs(gone) do
    lines[#lines + 1] = ("delete refs/remotes/%s/%s\n"):format(rem, n)
  end
  a:run({ "update-ref", "--stdin" }, { stdin = table.concat(lines) })
end

--- Refresh every remote's branch names, without fetching any commits.
function M.refresh(a, remotes)
  if #remotes == 0 then
    return util.warn("no remote to list")
  end
  for _, rem in ipairs(remotes) do
    local before = have(a, rem)
    local gone = {}
    local list = ls_remote(a, rem, "list branch names on " .. rem, function(list)
      local now, fresh = {}, 0
      for _, e in ipairs(list) do
        now[e[1]] = true
        if not before[e[1]] then
          fresh = fresh + 1
        end
      end
      -- An empty answer drops nothing: better a stale list than an empty one.
      if #list > 0 then
        for n in pairs(before) do
          if not now[n] then
            gone[#gone + 1] = n
          end
        end
        table.sort(gone)
      end
      return ("%s · %d not fetched · %d gone"):format(plural(#list, "branch"), fresh, #gone)
    end)
    if list then
      write(a, rem, list)
      prune(a, rem, gone)
    end
  end
  require("rift.ops").refresh_all()
end

return M
