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
--- The commit id `rev` names. With opts.moves the third result says whether a
--- snapshot (which rewrites @ and what's above it) changes the answer: "wc" when it
--- is @ itself, true when it's above @. That lets the caller resolve while a
--- snapshot is still running.
---@return string? id, string? err, (boolean|string)? moves
function Jj:resolve(rev, opts)
  if rev == "HEAD" then
    rev = "@-" -- what `A..` defaults to; git's HEAD is jj's @-
  end
  local template = opts and opts.moves
      and 'commit_id ++ if(current_working_copy, "@", if(self.contained_in("@::"), "!", "")) ++ "\\n"'
    or 'commit_id ++ "\\n"'
  local res = self:run({ "log", "--no-graph", "-r", rev, "-T", template })
  if res.code ~= 0 then
    return nil, util.first_line(res.stderr):gsub("^Error: ", "")
  end
  local list, moves = {}, false
  for id, flag in res.stdout:gmatch("(%x+)([@!]?)") do
    list[#list + 1] = id
    moves = moves or (flag == "@" and "wc") or flag == "!"
  end
  if #list == 0 then
    return nil, ("'%s' doesn't match any revision"):format(rev)
  elseif #list > 1 then
    return nil, ("'%s' matches %d revisions, pick one"):format(rev, #list)
  end
  return list[1], nil, moves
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

--- The changed files and their line counts from one jj call, which prints the summary
--- first and the patch after it. Returns the files as soon as the summary is in (nil and
--- an error if jj failed), and `stats`, which waits for the patch and returns the counts
--- by path, the same as Jj:stats ({} if jj failed).
function Jj:changed_files_stats(left, right)
  local cmd = self:cmd({ "diff", "--summary", "--git", "--context=0", "--from", left, "--to", right or self.wc })
  local head, finish, early = util.system_split(cmd, { cwd = self.root }, "diff --git ")
  if not early then
    local res = finish()
    if res.code ~= 0 then
      return nil, util.first_line(res.stderr), function()
        return {}
      end
    end
  end
  return parse_summary(head), nil, function()
    local res = finish()
    if res.code ~= 0 then
      return {}
    end
    return parse_stats(res.stdout:sub(#head + 1))
  end
end

--- Graph previews for many commits in one jj call: { [id] = { message, files, parent } }
--- with line counts in the files. Merges are left out (their preview diffs against
--- the first parent, which the commit's own diff doesn't).
---@param list string[]
function Jj:previews(list)
  if #list == 0 then
    return {}
  end
  local template = table.concat({
    '"\\x1e" ++ commit_id',
    "description",
    'parents.map(|c| c.commit_id()).join(" ")',
    'if(parents.len() == 1, self.diff().summary(), "")',
    'if(parents.len() == 1, self.diff().git(0), "")',
  }, ' ++ "\\x1f" ++ ')
  local res = self:run({ "log", "--no-graph", "-r", table.concat(list, " | "), "-T", template })
  local out = {}
  if res.code ~= 0 then
    return out
  end
  for rec in res.stdout:gmatch("[^" .. REC .. "]+") do
    local f = vim.split(rec, SEP, { plain = true })
    local parents = ids(f[3] or "")
    if f[1] and f[1] ~= "" and #parents == 1 then
      local files, stats = parse_summary(f[4] or ""), parse_stats(f[5] or "")
      for _, file in ipairs(files) do
        local st = stats[file.path]
        if st then
          file.added, file.removed, file.binary = st.added, st.removed, st.binary
        end
      end
      out[f[1]] = { message = vim.trim(f[2] or ""), files = files, parent = parents[1] }
    end
  end
  return out
end

--- The git directory when this repo is colocated (jj's commits are git commits
--- there), else false.
function Jj:colocated_git()
  if self.git_dir == nil then
    self.git_dir = false
    local f = io.open(self.root .. "/.jj/repo/store/git_target", "r")
    local target = f and vim.trim(f:read("*a") or "") or ""
    if f then
      f:close()
    end
    if target ~= "" then
      if target:sub(1, 1) ~= "/" then
        target = self.root .. "/.jj/repo/store/" .. target
      end
      local real, git = vim.uv.fs_realpath(target), vim.uv.fs_realpath(self.root .. "/.git")
      if real and git and real == git then
        self.git_dir = git
      end
    end
  end
  return self.git_dir
end

--- One object from a `git cat-file --batch` reply at `pos`: its type and body, or
--- false when git says it's missing; and where the next one starts.
local function batch_object(out, pos)
  local typ, size, after = out:match("^%x+ (%a+) (%d+)\n()", pos)
  if not typ then
    local nl = out:find("\n", pos, true)
    return false, nl and nl + 1 or #out + 1
  end
  size = tonumber(size)
  return { type = typ, body = out:sub(after, after + size - 1) }, after + size + 1
end

--- The mode of `name` in a raw git tree, or nil when it isn't there.
local function tree_mode(body, name)
  local i = 1
  while i <= #body do
    local sp = body:find(" ", i, true)
    local nul = sp and body:find("\0", sp, true)
    if not nul then
      return nil
    end
    if body:sub(sp + 1, nul - 1) == name then
      return body:sub(i, sp - 1)
    end
    i = nul + 21
  end
end

--- A file at a commit, read with git in a colocated repo: every jj call loads all
--- bookmarks first (a second or more with 100k of them), git reads three objects.
--- Returns the content, or nil and true when there's no such file, or nothing
--- when jj should answer (not colocated, not a commit id, a conflict, a submodule).
function Jj:git_show(id, path)
  if #id ~= 40 or not id:match("^%x+$") or path == "" or path:find("[\n%z]") then
    return
  end
  local dir = self:colocated_git()
  if not dir then
    return
  end
  local parent, base = path:match("^(.*)/([^/]+)$")
  base = base or path
  local tree = parent and (id .. ":" .. parent) or (id .. "^{tree}")
  local res = util.system({ "git", "--git-dir", dir, "cat-file", "--batch" }, { stdin = table.concat({ id, tree, id .. ":" .. path, "" }, "\n") })
  if res.code ~= 0 then
    return
  end
  local commit, folder, file, pos
  commit, pos = batch_object(res.stdout, 1)
  folder, pos = batch_object(res.stdout, pos)
  file = batch_object(res.stdout, pos)
  if not commit or commit.type ~= "commit" then
    return
  end
  local head = "\n" .. (commit.body:match("^(.-)\n\n") or commit.body)
  if head:find("\njj:trees ", 1, true) then
    return -- a conflicted commit: its git tree isn't what jj shows
  end
  if folder == false then
    return nil, true
  end
  if not folder or folder.type ~= "tree" then
    return
  end
  local mode = tree_mode(folder.body, base)
  if not mode then
    return nil, true
  elseif mode == "120000" then
    return "" -- jj shows a symlink as nothing
  elseif (mode == "100644" or mode == "100755") and file and file.type == "blob" then
    return file.body
  end
end

function Jj:show(id, path)
  local content, absent = self:git_show(id, path)
  if content or absent then
    return content
  end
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

-- Trunk as one revset: trunk() when it's set (it's root() in a repo without a remote),
-- else a local main / master / trunk bookmark. Folding the fallbacks into one revset
-- saves jj calls, and each jj call is slow in a repo with many remote bookmarks.
local TRUNK = "coalesce(present(trunk()) ~ root(), bookmarks(exact:'main'), bookmarks(exact:'master'), bookmarks(exact:'trunk'))"
local TRUNK_FN = "present(trunk()) ~ root()"
Jj.TRUNK = TRUNK

--- The fork point of `wc` (an id, or "@") with trunk, as a revset.
local function fork_point(wc)
  return ("fork_point((%s) | %s)"):format(TRUNK, wc)
end

--- How rift names trunk: "trunk()" when it's set, else the local bookmark it fell back to.
local function trunk_name(is_fn, bookmarks)
  if is_fn then
    return "trunk()"
  end
  for _, name in ipairs({ "main", "master", "trunk" }) do
    if (" " .. bookmarks .. " "):find(" " .. name .. " ", 1, true) then
      return name
    end
  end
end

--- Where @ forked from trunk: (fork point id, trunk name), in one jj call.
function Jj:branch_base()
  local T = table.concat({
    "commit_id",
    ('if(self.contained_in("%s"), "1", "")'):format(TRUNK_FN),
    'local_bookmarks.map(|b| b.name()).join(" ")',
    ('if(self.contained_in("%s"), "1", "")'):format(TRUNK),
    ('if(self.contained_in("%s"), "1", "")'):format(fork_point(self.wc)),
  }, ' ++ "\\x1f" ++ ') .. ' ++ "\\n"'
  local res = self:run({ "log", "--no-graph", "-r", ("(%s) | %s"):format(TRUNK, fork_point(self.wc)), "-T", T })
  if res.code ~= 0 then
    return nil
  end
  local base, name
  for _, line in ipairs(util.lines(res.stdout)) do
    local f = vim.split(line, SEP, { plain = true })
    if f[4] == "1" then
      name = name or trunk_name(f[2] == "1", f[3] or "")
    end
    if f[5] == "1" then
      base = f[1]
    end
  end
  if not (base and name) then
    return nil
  end
  return base, name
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

local GRAPH_FIELDS = {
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
}

local function graph_template(extra)
  local fields = vim.list_extend(vim.list_extend({}, GRAPH_FIELDS), extra or {})
  return '"\\x1f" ++ ' .. table.concat(fields, ' ++ "\\x1f" ++ ') .. ' ++ "\\n"'
end

local function parse_graph(out)
  local rows = {}
  for _, line in ipairs(util.lines(out)) do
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
        is_base = f[15] == "1",
      }
      c.head = c.wc
      c.merge = #c.parents > 1
      rows[#rows + 1] = { graph = (graph:gsub("%s+$", "")), commit = c }
    else
      rows[#rows + 1] = { graph = (line:gsub("%s+$", "")) }
    end
  end
  return rows
end

--- The commit graph drawn by jj, as rows of { graph, commit? }. Scoped to the
--- fork point with trunk and everything of yours above it. With opts.snapshot it
--- snapshots the working copy in the same call (and learns @ from it): one jj call
--- instead of a snapshot, a trunk lookup and a fork point lookup before the graph.
---@param opts? { all?: boolean, revs?: string, snapshot?: boolean }
---@return table[] rows, table info
function Jj:graph(opts)
  opts = opts or {}
  local wc = opts.snapshot and "@" or self.wc
  local revset, info, limit, extra = nil, nil, config.options.log_limit, nil
  local base_rev
  if opts.revs then
    revset, info = opts.revs, { revs = opts.revs }
  elseif not opts.all and config.options.scope == "branch" then
    base_rev = fork_point(wc)
    revset = ("%s::%s | ((%s:: & mutable()) ~ ::(%s))"):format(base_rev, wc, base_rev, TRUNK)
    extra = { ('if(self.contained_in("%s"), "1", "")'):format(base_rev) }
  else
    revset, info = "::" .. wc, { all = true }
  end
  local function run(rs, n, ex, snapshot)
    return self:run({
      "log",
      "-r",
      rs,
      "-n",
      tostring(n),
      "--config",
      "ui.graph.style=curved",
      "-T",
      graph_template(ex),
    }, snapshot)
  end
  local res
  if base_rev then
    -- The trunk name (for labels) comes from a second call, run alongside.
    local r = util.all({
      function()
        return run(revset, limit, extra, opts.snapshot)
      end,
      function()
        return self:trunk() or false
      end,
    })
    res = r[1]
    if res.code == 0 and r[2] then
      info = { trunk = r[2] }
    elseif res.code == 0 then
      -- No trunk: fall back to the whole history (the snapshot is done by now).
      revset, info, limit = "::" .. wc, { fallback = true }, config.options.scope_fallback
      base_rev = nil
      res = run(revset, limit, nil, false)
    else
      info = {}
    end
  else
    res = run(revset, limit, nil, opts.snapshot)
  end
  if res.code ~= 0 then
    return {}, vim.tbl_extend("force", info, { error = util.first_line(res.stderr):gsub("^Error: ", "") })
  end
  local rows = parse_graph(res.stdout)
  for _, row in ipairs(rows) do
    local c = row.commit
    if c and c.wc and opts.snapshot then
      self.wc = c.id
    end
    if c and c.is_base and base_rev then
      info.base = info.base or c.id
    end
  end
  if opts.snapshot and wc == "@" and not opts.revs then
    -- @ is always in these revsets; if jj still didn't print it, ask.
    local found = false
    for _, row in ipairs(rows) do
      found = found or (row.commit and row.commit.wc)
    end
    if not found then
      local id = self:resolve("@")
      self.wc = id or self.wc
    end
  end
  if base_rev and not info.base then
    -- The fork point fell past the row limit: look it up.
    info.base = self:resolve(fork_point(self.wc))
  end
  for _, row in ipairs(rows) do
    local c = row.commit
    if c then
      c.base = info.base ~= nil and c.id == info.base
      c.is_base = nil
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

--- The nearest local bookmark below `id` that isn't on trunk (b in the graph offers it,
--- so Enter moves it up onto `id`), or nil. One jj call.
function Jj:nearest_bookmark(id)
  local rev = ("heads(::(%s-) & bookmarks() ~ ::(%s))"):format(id, TRUNK)
  local res = self:run({ "log", "--no-graph", "-n", "1", "-r", rev, "-T", 'local_bookmarks.map(|b| b.name()).join(" ") ++ "\\n"' })
  if res.code ~= 0 then
    return nil
  end
  local line = util.lines(res.stdout)[1]
  local name = line and vim.split(line, " ", { trimempty = true })[1]
  return name ~= "" and name or nil
end

function Jj:trunk()
  local T = ('if(self.contained_in("%s"), "1", "") ++ "\\x1f" ++ local_bookmarks.map(|b| b.name()).join(" ") ++ "\\n"'):format(TRUNK_FN)
  local res = self:run({ "log", "--no-graph", "-r", TRUNK, "-T", T })
  if res.code ~= 0 then
    return nil
  end
  local line = util.lines(res.stdout)[1]
  if not line then
    return nil
  end
  local is_fn, bookmarks = unpack(vim.split(line, SEP, { plain = true }))
  return trunk_name(is_fn == "1", bookmarks or "")
end

function Jj:current_name()
  return "@"
end

---@param opts? { all?: boolean }
function Jj:history(path, opts)
  opts = opts or {}
  -- With opts.snapshot the log call snapshots the working copy itself, and the fork
  -- point is part of its revset: one jj call instead of three.
  local wc = opts.snapshot and "@" or self.wc
  local info, revs = { all = true }, "::" .. wc
  local scoped = not opts.all and config.options.scope == "branch"
  if scoped then
    info, revs = { base = true }, ("%s..%s"):format(fork_point(wc), wc)
  end
  local template = LOG_T:gsub(' %+%+ "\\x1e"$', "")
    -- This file's summary line in each commit (status, renames), and the parents.
    .. (' ++ "\\x1f" ++ self.diff(%s).summary()'):format(vim.json.encode(fileset(path)))
    .. ' ++ "\\x1f" ++ parents.map(|c| c.commit_id()).join(" ") ++ "\\x1e"'
  local function run(rs, snapshot)
    return self:run({
      "log",
      "--no-graph",
      "-r",
      -- @ always comes along (to learn its id after the snapshot); it's dropped
      -- below when it doesn't touch the file.
      ("((%s) & files(%s)) | %s"):format(rs, fileset(path), wc),
      "-n",
      tostring(config.options.history_limit),
      "-T",
      template,
    }, snapshot)
  end
  local res
  if scoped then
    local r = util.all({
      function()
        return run(revs, opts.snapshot)
      end,
      function()
        return self:trunk() or false
      end,
    })
    res = r[1]
    if r[2] then
      info.trunk = r[2]
    else
      -- No trunk: the whole history of @ (the snapshot is done by now).
      info = { all = true }
      res = run("::" .. wc, false)
    end
  else
    res = run(revs, opts.snapshot)
  end
  local out = {}
  if res and res.code == 0 then
    local extra = {}
    for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
      local f = vim.split(rec:gsub("^\n+", ""), SEP, { plain = true })
      if f[1] and f[1] ~= "" then
        extra[f[1]] = { summary = parse_summary(f[10] or "")[1], parent = ids(f[11] or "")[1] or ROOT_ID }
        if f[6] == "1" then
          self.wc = f[1]
        end
      end
    end
    for _, c in ipairs(parse_log(res.stdout)) do
      local e = extra[c.id] or {}
      if c.wc and not e.summary then
        goto continue -- @ came along but doesn't touch the file
      end
      if e.summary then
        c.status, c.old_path = e.summary.status, e.summary.old_path
      end
      c.parent = e.parent
      c.path = path
      c.worktree = c.id == self.wc
      out[#out + 1] = c
      ::continue::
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
