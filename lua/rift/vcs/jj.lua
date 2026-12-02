-- Jujutsu adapter. Same interface as the git adapter.
--
-- jj snapshots the working copy whenever a command runs. To stay fast in big
-- repos (and to avoid concurrent snapshots), rift snapshots exactly once per
-- refresh in `snapshot()` and passes --ignore-working-copy everywhere else,
-- working only with the resulting commit ids.
local util = require("rift.util")
local config = require("rift.config")

local Jj = {}
Jj.__index = Jj

local SEP, REC = "\31", "\30"
local ROOT_ID = string.rep("0", 40)

function Jj.new(root)
  return setmetatable({ kind = "jj", name = "jj", root = root }, Jj)
end

function Jj:cmd(args, snapshot)
  local cmd = { "jj", "--no-pager", "--color=never", "-R", self.root }
  if not snapshot then
    cmd[#cmd + 1] = "--ignore-working-copy"
  end
  vim.list_extend(cmd, args)
  return cmd
end

function Jj:run(args, snapshot)
  return util.system(self:cmd(args, snapshot), { cwd = self.root })
end

--- Quote a path as a jj fileset string.
local function fileset(path)
  return 'root-file:"' .. path:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

--- Snapshot the working copy and remember the working-copy commit id.
function Jj:snapshot()
  local res = self:run({ "log", "--no-graph", "-r", "@", "-T", "commit_id" }, true)
  if res.code ~= 0 then
    return nil, util.first_line(res.stderr)
  end
  self.wc = vim.trim(res.stdout)
  return true
end

local function ids(out)
  local list = {}
  for id in out:gmatch("%x+") do
    list[#list + 1] = id
  end
  return list
end

---@return string? id, string? err
function Jj:resolve(rev)
  if rev == "HEAD" then
    rev = "@-" -- what `A..` defaults to; git's HEAD is jj's @-
  end
  local res = self:run({ "log", "--no-graph", "-r", rev, "-T", 'commit_id ++ "\\n"' })
  if res.code ~= 0 then
    return nil, util.first_line(res.stderr):gsub("^Error: ", "")
  end
  local list = ids(res.stdout)
  if #list == 0 then
    return nil, ("'%s' doesn't match any revision"):format(rev)
  elseif #list > 1 then
    return nil, ("'%s' matches %d revisions, pick one"):format(rev, #list)
  end
  return list[1]
end

function Jj:head()
  return self.wc
end

--- First parent of `id` (the root commit for parentless commits).
function Jj:parent(id)
  local res = self:run({ "log", "--no-graph", "-r", id, "-T", 'parents.map(|c| c.commit_id()).join(" ")' })
  local list = ids(res.stdout)
  return list[1] or ROOT_ID
end

function Jj:working_base()
  return self:parent(self.wc)
end

function Jj:merge_base(a, b)
  return self:resolve(("fork_point(%s | %s)"):format(a, b or self.wc))
end

--- Parse `jj diff --summary`. Renames look like `R dir/{old => new}/file`.
local function parse_summary(out)
  local files = {}
  for _, line in ipairs(util.lines(out)) do
    local code, path = line:match("^(%u) (.*)$")
    if code then
      local entry = { status = code, path = path }
      local pre, from, to, post = path:match("^(.-){(.-) => (.-)}(.*)$")
      if pre then
        local function clean(p)
          return (p:gsub("//+", "/"):gsub("^/", ""))
        end
        entry.old_path = clean(pre .. from .. post)
        entry.path = clean(pre .. to .. post)
      end
      files[#files + 1] = entry
    end
  end
  return files
end

function Jj:changed_files(left, right)
  local res = self:run({ "diff", "--summary", "--from", left, "--to", right or self.wc })
  if res.code ~= 0 then
    return nil, util.first_line(res.stderr)
  end
  return parse_summary(res.stdout)
end

--- Parse a git-format diff into per-file line counts.
local function parse_stats(out)
  local stats, cur, in_hunk = {}, nil, false
  for line in out:gmatch("([^\n]*)\n?") do
    local b = line:match("^diff %-%-git a/.- b/(.*)$")
    if b then
      cur = { added = 0, removed = 0 }
      stats[b] = cur
      in_hunk = false
    elseif cur then
      local c = line:sub(1, 1)
      if line:sub(1, 2) == "@@" then
        in_hunk = true
      elseif not in_hunk then
        if line:match("^Binary files") or line:match("^GIT binary patch") then
          cur.binary, cur.added, cur.removed = true, nil, nil
        end
      elseif c == "+" then
        cur.added = cur.added + 1
      elseif c == "-" then
        cur.removed = cur.removed + 1
      end
    end
  end
  return stats
end

--- Line counts, computed after the file list so the panel shows up first.
function Jj:stats(left, right)
  local res = self:run({ "diff", "--git", "--context=0", "--from", left, "--to", right or self.wc })
  if res.code ~= 0 then
    return {}
  end
  return parse_stats(res.stdout)
end

function Jj:show(id, path)
  local res = self:run({ "file", "show", "-r", id, "--", fileset(path) })
  if res.code ~= 0 then
    return nil
  end
  return res.stdout
end

local LOG_T = table.concat({
  "commit_id",
  "change_id.shortest(8)",
  'if(description, description.first_line(), "(no description)")',
  "author.name()",
  "committer.timestamp().ago()",
  'if(current_working_copy, "1", "")',
  'if(empty, "1", "")',
  'local_bookmarks.map(|b| b.name()).join(" ")',
  "change_id",
}, ' ++ "\\x1f" ++ ') .. ' ++ "\\x1e"'

local function parse_log(out)
  local commits = {}
  for rec in out:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    if rec ~= "" then
      local f = vim.split(rec, SEP, { plain = true })
      commits[#commits + 1] = {
        id = f[1],
        short = f[2],
        subject = f[3],
        author = f[4],
        date = f[5],
        wc = f[6] == "1",
        empty = f[7] == "1",
        bookmarks = f[8] ~= "" and f[8] or nil,
        -- The change id stays put when jj rewrites the commit (a snapshot, a rebase):
        -- aim commands at it, not at the commit id.
        change = f[9],
      }
    end
  end
  return commits
end

function Jj:commits(from, to, limit)
  local revset = from and ("%s..%s"):format(from, to or self.wc) or ("::" .. (to or self.wc))
  local res = self:run({ "log", "--no-graph", "-r", revset, "-n", tostring(limit or config.options.log_limit), "-T", LOG_T })
  if res.code ~= 0 then
    return {}
  end
  return parse_log(res.stdout)
end

--- The changes built on top of @ (its descendants), nearest first: where m can move
--- work up a chain of stacked changes.
function Jj:above(limit)
  -- Limit by depth, not with -n: jj lists newest first, so -n would keep the far end of
  -- the chain and drop the changes nearest to @.
  local depth = limit or config.options.log_limit
  local res = self:run({ "log", "--no-graph", "-r", ("descendants(@, %d) ~ @ ~ immutable()"):format(depth + 1), "-T", LOG_T })
  if res.code ~= 0 then
    return {}
  end
  local list = parse_log(res.stdout)
  -- jj lists newest first; nearest to @ first reads better here.
  local out = {}
  for i = #list, 1, -1 do
    out[#out + 1] = list[i]
  end
  return out
end

--- Where @ forked from trunk: (fork point id, trunk revset).
function Jj:branch_base()
  local trunk = self:trunk()
  if not trunk then
    return nil
  end
  local id = self:resolve(("fork_point(%s | %s)"):format(trunk, self.wc))
  return id, trunk
end

--- The log the pickers and steppers use. Scoped to trunk()..@ by default.
---@param opts? { all?: boolean }
function Jj:log(opts)
  opts = opts or {}
  if not opts.all and config.options.scope == "branch" then
    local base, trunk = self:branch_base()
    if base then
      return self:commits(base, self.wc, config.options.log_limit), { base = base, trunk = trunk }
    end
    return self:commits(nil, self.wc, config.options.scope_fallback), { fallback = true }
  end
  return self:commits(nil, self.wc, config.options.log_limit), { all = true }
end

-- Graph ----------------------------------------------------------------------

local GRAPH_T = '"\\x1f" ++ ' .. table.concat({
  "commit_id",
  "change_id.shortest(8)",
  'if(description, description.first_line(), "")',
  "author.name()",
  "committer.timestamp().ago()",
  'local_bookmarks.map(|b| b.name()).join(" ")',
  'remote_bookmarks.map(|b| b.name() ++ "@" ++ b.remote()).join(" ")',
  'tags.map(|t| t.name()).join(" ")',
  'parents.map(|c| c.commit_id()).join(" ")',
  'if(current_working_copy, "1", "")',
  'if(empty, "1", "")',
  'if(immutable, "1", "")',
  'if(conflict, "1", "")',
  'if(divergent, "1", "")',
}, ' ++ "\\x1f" ++ ') .. ' ++ "\\n"'

--- The commit graph drawn by jj, as rows of { graph, commit? }. Scoped to the
--- fork point with trunk and everything of yours above it.
---@param opts? { all?: boolean, revs?: string }
---@return table[] rows, table info
function Jj:graph(opts)
  opts = opts or {}
  local revset, info, limit = nil, nil, config.options.log_limit
  if opts.revs then
    revset, info = opts.revs, { revs = opts.revs }
  elseif not opts.all and config.options.scope == "branch" then
    local base, trunk = self:branch_base()
    if base then
      revset = ("%s::%s | ((%s:: & mutable()) ~ ::(%s))"):format(base, self.wc, base, trunk)
      info = { base = base, trunk = trunk }
    else
      revset, info, limit = "::" .. self.wc, { fallback = true }, config.options.scope_fallback
    end
  else
    revset, info = "::" .. self.wc, { all = true }
  end
  local res = self:run({
    "log",
    "-r",
    revset,
    "-n",
    tostring(limit),
    "--config",
    "ui.graph.style=curved",
    "-T",
    GRAPH_T,
  })
  if res.code ~= 0 then
    return {}, vim.tbl_extend("force", info, { error = util.first_line(res.stderr):gsub("^Error: ", "") })
  end
  local rows = {}
  for _, line in ipairs(util.lines(res.stdout)) do
    local graph, rest = line:match("^(.-)\31(.*)$")
    if graph then
      local f = vim.split(rest, SEP, { plain = true })
      local remotes = {}
      for r in (f[7] or ""):gmatch("%S+") do
        if not r:match("@git$") then
          remotes[#remotes + 1] = r
        end
      end
      local c = {
        id = f[1],
        short = f[2],
        subject = f[3] ~= "" and f[3] or nil,
        author = f[4],
        date = f[5],
        bookmarks = f[6] ~= "" and f[6] or nil,
        remotes = #remotes > 0 and table.concat(remotes, " ") or nil,
        tags = f[8] ~= "" and f[8] or nil,
        parents = vim.split(f[9] or "", " ", { trimempty = true }),
        wc = f[10] == "1",
        empty = f[11] == "1",
        immutable = f[12] == "1",
        conflict = f[13] == "1",
        divergent = f[14] == "1",
      }
      c.head = c.wc
      c.base = info.base ~= nil and c.id == info.base
      c.merge = #c.parents > 1
      rows[#rows + 1] = { graph = (graph:gsub("%s+$", "")), commit = c }
    else
      rows[#rows + 1] = { graph = (line:gsub("%s+$", "")) }
    end
  end
  return rows, info
end

function Jj:refs()
  local t = table.concat({
    "name",
    'if(remote, remote, "")',
    'if(normal_target, normal_target.commit_id(), "")',
    'if(normal_target, normal_target.committer().timestamp().ago(), "")',
    'if(normal_target, normal_target.description().first_line(), "")',
  }, ' ++ "\\x1f" ++ ') .. ' ++ "\\x1e"'
  local res = self:run({ "bookmark", "list", "--all-remotes", "-T", t })
  local refs = {}
  if res.code ~= 0 then
    return refs
  end
  for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    local name, remote, id, date, subject = unpack(vim.split(rec, SEP, { plain = true }))
    if name and id and id ~= "" and remote ~= "git" then
      refs[#refs + 1] = {
        name = remote ~= "" and (name .. "@" .. remote) or name,
        kind = remote ~= "" and "remote" or "local",
        id = id,
        date = date,
        subject = subject,
      }
    end
  end
  return refs
end

--- The remote copy of the nearest bookmark below @, e.g. `feature@origin`.
function Jj:upstream()
  local res = self:run({
    "log",
    "--no-graph",
    "-r",
    "heads(::@ & bookmarks())",
    "-T",
    'local_bookmarks.map(|b| b.name()).join(" ") ++ "\\n"',
  })
  for name in res.stdout:gmatch("%S+") do
    for _, remote in ipairs({ "origin", "upstream" }) do
      local rev = name .. "@" .. remote
      if self:resolve(rev) then
        return rev
      end
    end
  end
end

function Jj:trunk()
  local id = self:resolve("trunk()")
  if id and id ~= ROOT_ID then
    return "trunk()"
  end
  -- No remote yet: fall back to a local main/master/trunk bookmark.
  for _, name in ipairs({ "main", "master", "trunk" }) do
    local bid = self:resolve(("bookmarks(exact:%q)"):format(name))
    if bid then
      return name
    end
  end
end

function Jj:current_name()
  return "@"
end

---@param opts? { all?: boolean }
function Jj:history(path, opts)
  opts = opts or {}
  local info, revs = { all = true }, "::" .. self.wc
  if not opts.all and config.options.scope == "branch" then
    local base, trunk = self:branch_base()
    if base then
      info, revs = { base = base, trunk = trunk }, base .. ".." .. self.wc
    end
  end
  local res = self:run({
    "log",
    "--no-graph",
    "-r",
    ("(%s) & files(%s)"):format(revs, fileset(path)),
    "-n",
    tostring(config.options.history_limit),
    "-T",
    -- One extra field: this file's summary line in each commit (status, renames).
    LOG_T:gsub(' %+%+ "\\x1e"$', "") .. (' ++ "\\x1f" ++ self.diff(%s).summary() ++ "\\x1e"'):format(vim.json.encode(fileset(path))),
  })
  local out = {}
  if res.code == 0 then
    local extra = {}
    for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
      local f = vim.split(rec:gsub("^\n+", ""), SEP, { plain = true })
      if f[1] and f[1] ~= "" then
        extra[f[1]] = parse_summary(f[10] or "")[1]
      end
    end
    for _, c in ipairs(parse_log(res.stdout)) do
      local e = extra[c.id]
      if e then
        c.status, c.old_path = e.status, e.old_path
      end
      c.path = path
      c.worktree = c.id == self.wc
      out[#out + 1] = c
    end
  end
  return out, info
end

--- Full description.
function Jj:message(id)
  local res = self:run({ "log", "--no-graph", "-r", id, "-T", "description" })
  return res.code == 0 and vim.trim(res.stdout) or ""
end

function Jj:show_cmd(id)
  return self:cmd({ "show", "--git", "-r", id })
end

function Jj:short(id)
  return id and id:sub(1, 8) or ""
end

function Jj:complete()
  local res = vim.system(self:cmd({ "bookmark", "list", "--all-remotes", "-T", 'name ++ if(remote, "@" ++ remote) ++ "\\n"' }), {
    text = true,
    cwd = self.root,
  }):wait()
  local names = {}
  for _, n in ipairs(util.lines(res.stdout)) do
    if not n:match("@git$") then
      names[#names + 1] = n
    end
  end
  vim.list_extend(names, { "@", "@-", "trunk()", "trunk()..@" })
  return names
end

Jj._parse_summary = parse_summary
Jj._parse_stats = parse_stats

return Jj
