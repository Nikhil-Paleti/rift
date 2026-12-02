-- Git adapter. Every method runs inside a coroutine (see util.system).
-- Revisions are always passed around as full commit ids; `nil` on the right
-- side means "the working tree".
local util = require("rift.util")
local config = require("rift.config")

local Git = {}
Git.__index = Git

local SEP, REC = "\31", "\30" -- unit / record separators in --format output

function Git.new(root)
  return setmetatable({ kind = "git", name = "git", root = root }, Git)
end

function Git:cmd(args)
  local cmd = { "git", "-C", self.root, "--no-pager", "-c", "core.quotepath=false", "-c", "color.ui=never" }
  vim.list_extend(cmd, args)
  return cmd
end

function Git:run(args, opts)
  return util.system(self:cmd(args), opts)
end

--- Nothing to snapshot in git: the working tree is read directly.
function Git:snapshot()
  return true
end

--- The empty tree, used as the left side of a root commit.
function Git:empty_tree()
  if not self._empty then
    local res = self:run({ "hash-object", "-t", "tree", "--stdin" }, { stdin = "" })
    self._empty = vim.trim(res.stdout)
  end
  return self._empty
end

---@return string? id, string? err
function Git:resolve(rev)
  local res = self:run({ "rev-parse", "--verify", "--quiet", "--end-of-options", rev .. "^{commit}" })
  if res.code ~= 0 then
    return nil, ("unknown revision '%s'"):format(rev)
  end
  return vim.trim(res.stdout)
end

function Git:head()
  return (self:resolve("HEAD"))
end

--- Commit the "working copy" view diffs against.
function Git:working_base()
  return self:head() or self:empty_tree()
end

function Git:parent(id)
  local res = self:run({ "rev-parse", "--verify", "--quiet", id .. "^1" })
  if res.code ~= 0 then
    return self:empty_tree()
  end
  return vim.trim(res.stdout)
end

function Git:merge_base(a, b)
  local res = self:run({ "merge-base", a, b or "HEAD" })
  if res.code ~= 0 then
    return nil, util.first_line(res.stderr)
  end
  return vim.trim(res.stdout)
end

local STATUS = { M = "M", A = "A", D = "D", R = "R", C = "C", T = "M", U = "U" }

local function parse_name_status(out)
  local parts = vim.split(out, "\0", { plain = true })
  local files, i = {}, 1
  while i <= #parts do
    local st = parts[i]
    if st == "" then
      i = i + 1
    else
      local code = st:sub(1, 1)
      if code == "R" or code == "C" then
        files[#files + 1] = { status = code, old_path = parts[i + 1], path = parts[i + 2] }
        i = i + 3
      else
        files[#files + 1] = { status = STATUS[code] or "M", path = parts[i + 1] }
        i = i + 2
      end
    end
  end
  return files
end

local function parse_numstat(out)
  local stats = {}
  local parts = vim.split(out, "\0", { plain = true })
  local i = 1
  while i <= #parts do
    local rec = parts[i]
    if rec == "" then
      i = i + 1
    else
      local add, del, path = rec:match("^(%S+)\t(%S+)\t(.*)$")
      if add then
        if path == "" then -- rename: old and new paths follow
          path = parts[i + 2]
          i = i + 3
        else
          i = i + 1
        end
        if add == "-" then
          stats[path] = { binary = true }
        else
          stats[path] = { added = tonumber(add), removed = tonumber(del) }
        end
      else
        i = i + 1
      end
    end
  end
  return stats
end

--- Files changed between two commits (right = nil for the working tree).
---@return table[]? files, string? err
function Git:changed_files(left, right)
  local range = { left }
  if right then
    range[2] = right
  end
  local base = { "diff", "-z", "-M", "--no-ext-diff", "--no-textconv" }
  local jobs = {
    function()
      return self:run(vim.list_extend(vim.list_extend({}, base), vim.list_extend({ "--name-status" }, range)))
    end,
    function()
      return self:run(vim.list_extend(vim.list_extend({}, base), vim.list_extend({ "--numstat" }, range)))
    end,
  }
  local want_untracked = right == nil and config.options.git.untracked
  if want_untracked then
    jobs[#jobs + 1] = function()
      return self:run({ "ls-files", "-z", "--others", "--exclude-standard" })
    end
  end
  local res = util.all(jobs)
  if res[1].code ~= 0 then
    return nil, util.first_line(res[1].stderr)
  end
  local files = parse_name_status(res[1].stdout)
  local stats = res[2].code == 0 and parse_numstat(res[2].stdout) or {}
  for _, f in ipairs(files) do
    local s = stats[f.path]
    if s then
      f.added, f.removed, f.binary = s.added, s.removed, s.binary
    end
  end
  if want_untracked and res[3].code == 0 then
    for _, p in ipairs(vim.split(res[3].stdout, "\0", { plain = true })) do
      if p ~= "" then
        files[#files + 1] = { status = "?", path = p }
      end
    end
  end
  return files
end

--- Content of `path` at commit `id`, or nil when it doesn't exist there.
---@return string?
function Git:show(id, path)
  -- id ":" is the index (stage 0).
  local res = self:run({ "cat-file", "blob", (id == ":" and "" or id) .. ":" .. path })
  if res.code ~= 0 then
    return nil
  end
  return res.stdout
end

local LOG_FMT = table.concat({ "%H", "%h", "%s", "%an", "%ar" }, "%x1f") .. "%x1e"

local function parse_log(out)
  local commits = {}
  for rec in out:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    if rec ~= "" then
      local id, short, subject, author, date = unpack(vim.split(rec, SEP, { plain = true }))
      commits[#commits + 1] = { id = id, short = short, subject = subject, author = author, date = date }
    end
  end
  return commits
end

--- Commits reachable from `to` but not `from`, newest first.
function Git:commits(from, to, limit)
  local args = { "log", "--format=" .. LOG_FMT, "-n", tostring(limit or config.options.log_limit) }
  args[#args + 1] = from and (from .. ".." .. (to or "HEAD")) or (to or "HEAD")
  local res = self:run(args)
  if res.code ~= 0 then
    return {}
  end
  return parse_log(res.stdout)
end

--- Where the current branch forked from trunk: (merge base id, trunk name).
function Git:branch_base()
  local head = self:head()
  local trunk = head and self:trunk()
  local tid = trunk and self:resolve(trunk)
  if not tid then
    return nil
  end
  local mb = self:merge_base(tid, head)
  return mb, trunk
end

--- The log the pickers and steppers use. Scoped to the branch by default.
---@param opts? { all?: boolean }
---@return table[] commits newest first, table info { base?, trunk?, all?, fallback? }
function Git:log(opts)
  opts = opts or {}
  if not opts.all and config.options.scope == "branch" then
    local base, trunk = self:branch_base()
    if base then
      return self:commits(base, "HEAD", config.options.log_limit), { base = base, trunk = trunk }
    end
    return self:commits(nil, "HEAD", config.options.scope_fallback), { fallback = true }
  end
  return self:commits(nil, "HEAD", config.options.log_limit), { all = true }
end

-- Graph ----------------------------------------------------------------------

local GRAPH_FMT = "%x1f" .. table.concat({ "%H", "%h", "%s", "%an", "%ar", "%D", "%P" }, "%x1f")
local GLYPHS = { ["*"] = "●", ["o"] = "◆", ["|"] = "│", ["/"] = "╱", ["\\"] = "╲", ["_"] = "─" }

--- git's ASCII graph in box-drawing characters.
local function pretty(graph)
  return (graph:gsub("[%*o|/\\_]", GLYPHS))
end

local function parse_refs(d)
  local locals, remotes, tags = {}, {}, {}
  for ref in (d or ""):gmatch("[^,]+") do
    ref = vim.trim(ref):gsub("^HEAD %-> ", "")
    if ref:match("^tag: ") then
      tags[#tags + 1] = ref:sub(6)
    elseif ref ~= "HEAD" and not ref:match("/HEAD$") then
      if ref:match("^[^/]+/") and not ref:match("^refs/") then
        remotes[#remotes + 1] = ref
      else
        locals[#locals + 1] = ref
      end
    end
  end
  return locals, remotes, tags
end

--- The commit graph, newest first, as rows of { graph, commit? }. Scoped to
--- the branch since its merge base (which is drawn last, as the root).
---@param opts? { all?: boolean, revs?: string }
---@return table[] rows, table info
function Git:graph(opts)
  opts = opts or {}
  local head = self:head()
  if not head then
    return {}, { empty = true }
  end
  local args = { "log", "--graph", "--format=" .. GRAPH_FMT }
  local info
  if opts.revs then
    info = { revs = opts.revs }
    vim.list_extend(args, { "-n", tostring(config.options.log_limit) })
    vim.list_extend(args, vim.split(vim.trim(opts.revs), "%s+"))
  elseif not opts.all and config.options.scope == "branch" then
    local base, trunk = self:branch_base()
    if base == head then
      info = { base = base, trunk = trunk }
      vim.list_extend(args, { "-n", "1", "HEAD" })
    elseif base then
      info = { base = base, trunk = trunk }
      vim.list_extend(args, { "--boundary", "-n", tostring(config.options.log_limit), base .. "..HEAD" })
    else
      info = { fallback = true }
      vim.list_extend(args, { "-n", tostring(config.options.scope_fallback), "HEAD" })
    end
  else
    info = { all = true }
    vim.list_extend(args, { "-n", tostring(config.options.log_limit), "HEAD" })
  end
  local res = self:run(args)
  if res.code ~= 0 then
    return {}, vim.tbl_extend("force", info, { error = util.first_line(res.stderr) })
  end
  local rows = {}
  for _, line in ipairs(util.lines(res.stdout)) do
    local graph, rest = line:match("^(.-)\31(.*)$")
    if graph then
      local f = vim.split(rest, SEP, { plain = true })
      local locals, remotes, tags = parse_refs(f[6])
      local c = {
        id = f[1],
        short = f[2],
        subject = f[3],
        author = f[4],
        date = f[5],
        parents = vim.split(f[7] or "", " ", { trimempty = true }),
        bookmarks = #locals > 0 and table.concat(locals, " ") or nil,
        remotes = #remotes > 0 and table.concat(remotes, " ") or nil,
        tags = #tags > 0 and table.concat(tags, " ") or nil,
      }
      c.head = c.id == head
      c.base = info.base ~= nil and c.id == info.base
      c.merge = #c.parents > 1
      local g = pretty(graph:gsub("%s+$", ""))
      if c.head then
        g = g:gsub("●", "@", 1)
      end
      rows[#rows + 1] = { graph = g, commit = c }
    else
      rows[#rows + 1] = { graph = pretty(line:gsub("%s+$", "")) }
    end
  end
  return rows, info
end

function Git:refs()
  local fmt = table.concat({ "%(refname)", "%(refname:short)", "%(objectname)", "%(committerdate:relative)", "%(subject)" }, "%1f")
    .. "%1e"
  local res = self:run({
    "for-each-ref",
    "--sort=-committerdate",
    "--format=" .. fmt,
    "refs/heads",
    "refs/remotes",
    "refs/tags",
  })
  local refs = {}
  if res.code ~= 0 then
    return refs
  end
  for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    local full, name, id, date, subject = unpack(vim.split(rec, SEP, { plain = true }))
    if full and name and full ~= "" and not full:match("^refs/remotes/[^/]+/HEAD$") then
      local kind = full:match("^refs/heads/") and "local" or full:match("^refs/tags/") and "tag" or "remote"
      refs[#refs + 1] = { name = name, kind = kind, id = id, date = date, subject = subject }
    end
  end
  return refs
end

--- The branch's upstream (e.g. origin/feature), or nil.
function Git:upstream()
  local res = self:run({ "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}" })
  if res.code ~= 0 then
    return nil
  end
  return vim.trim(res.stdout)
end

--- The main line (origin/HEAD, origin/main, main, ...), or nil.
function Git:trunk()
  local res = self:run({ "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD" })
  if res.code == 0 and vim.trim(res.stdout) ~= "" then
    return vim.trim(res.stdout)
  end
  for _, name in ipairs({ "origin/main", "origin/master", "main", "master", "trunk" }) do
    if self:resolve(name) then
      return name
    end
  end
end

--- The nearest local branch below `id` that isn't in trunk, leaving out the branch
--- that's checked out (rift won't move it), or nil.
function Git:nearest_bookmark(id)
  local args = { "log", "--topo-order", "--simplify-by-decoration", "--decorate-refs=refs/heads/", "--format=%D", "-n", "3" }
  local current = self:current_name()
  if current ~= "HEAD" then
    args[#args + 1] = "--decorate-refs-exclude=refs/heads/" .. current
  end
  args[#args + 1] = id .. "^@"
  local trunk = self:trunk()
  if trunk then
    vim.list_extend(args, { "--not", trunk })
  end
  local res = self:run(args)
  if res.code ~= 0 then
    return nil
  end
  for _, line in ipairs(util.lines(res.stdout)) do
    local name = vim.split(line, ", ", { plain = true, trimempty = true })[1]
    if name and name ~= "" then
      return name
    end
  end
end

function Git:current_name()
  local res = self:run({ "symbolic-ref", "--quiet", "--short", "HEAD" })
  if res.code == 0 then
    return vim.trim(res.stdout)
  end
  return "HEAD"
end

--- Commits that touched `path`, newest first, following renames. Each entry
--- carries the path at that commit and the path in its parent.
---@param opts? { all?: boolean }
function Git:history(path, opts)
  opts = opts or {}
  local info, range = { all = true }, "HEAD"
  if not opts.all and config.options.scope == "branch" then
    local base, trunk = self:branch_base()
    if base then
      info, range = { base = base, trunk = trunk }, base .. "..HEAD"
    end
  end
  local res = self:run({
    "log",
    "--follow",
    "-M",
    "--name-status",
    "--format=" .. REC .. table.concat({ "%H", "%h", "%s", "%an", "%ar" }, "%x1f"),
    "-n",
    tostring(config.options.history_limit),
    range,
    "--",
    path,
  })
  local out = {}
  if res.code == 0 then
    for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
      local header, rest = rec:match("^([^\n]*)\n?(.*)$")
      local id, short, subject, author, date = unpack(vim.split(header, SEP, { plain = true }))
      local entry = { id = id, short = short, subject = subject, author = author, date = date, path = path }
      for line in rest:gmatch("[^\n]+") do
        local fields = vim.split(line, "\t", { plain = true })
        local code = fields[1]:sub(1, 1)
        if code == "R" or code == "C" then
          entry.old_path, entry.path, entry.status = fields[2], fields[3], code
        elseif #fields >= 2 then
          entry.path, entry.status = fields[2], STATUS[code] or "M"
        end
      end
      out[#out + 1] = entry
    end
  end
  -- Uncommitted edits show up as a first "working tree" entry.
  local dirty = self:run({ "diff", "--quiet", "HEAD", "--", path })
  if dirty.code == 1 then
    table.insert(out, 1, {
      id = nil,
      worktree = true,
      short = "",
      subject = "Uncommitted changes",
      author = "",
      date = "",
      path = path,
      status = "M",
    })
  end
  return out, info
end

--- Full commit message.
function Git:message(id)
  local res = self:run({ "log", "-1", "--format=%B", id })
  return res.code == 0 and vim.trim(res.stdout) or ""
end

function Git:show_cmd(id)
  return self:cmd({ "show", "--stat", "--patch", "--format=fuller", id })
end

function Git:short(id)
  return id and id:sub(1, 8) or ""
end

--- Synchronous ref names for command-line completion.
function Git:complete()
  local res = vim
    .system(self:cmd({ "for-each-ref", "--format=%(refname:short)", "refs/heads", "refs/remotes", "refs/tags" }), { text = true })
    :wait()
  local names = util.lines(res.stdout)
  vim.list_extend(names, { "HEAD", "HEAD~1", "@{upstream}" })
  return names
end

Git._parse_name_status = parse_name_status
Git._parse_numstat = parse_numstat

return Git
