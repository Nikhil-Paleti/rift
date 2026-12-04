-- The branches view's data: reading branches (bookmarks in jj), their remotes,
-- dates and how far each is ahead or behind. Its methods are mixed into the
-- Branches class in rift.branches.
local util = require("rift.util")
local remote = require("rift.remote")
local saved_names = require("rift.names")

local SEP, REC = "\31", "\30"
local TRUNKS = { "main", "master", "trunk" } -- what jj's trunk() looks for

-- Methods rift.branches copies into its Branches class.
local Branches = {}

local parse_track = remote.parse_track

local GIT_FMT = table.concat({
  "%(refname)",
  "%(refname:short)",
  "%(objectname)",
  "%(objectname:short)",
  "%(HEAD)",
  "%(upstream:short)",
  "%(upstream:track,nobracket)",
  "%(committerdate:relative)",
  "%(subject)",
  "%(upstream)",
  "%(committerdate:unix)",
}, "%1f") .. "%1e"

--- for-each-ref with GIT_FMT over `patterns`, newest first. Reads each ref's
--- commit, so it's only for the handful of refs the default list shows.
local function git_refs(a, patterns)
  if #patterns == 0 then
    return {} -- no pattern would list every ref
  end
  local res = a:run(vim.list_extend({ "for-each-ref", "--sort=-committerdate", "--format=" .. GIT_FMT }, patterns))
  if res.code ~= 0 then
    error(util.first_line(res.stderr))
  end
  local out = {}
  for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    local full, name, id, short, head, up, track, date, subject, upfull, time = unpack(vim.split(rec, SEP, { plain = true }))
    if full and full ~= "" then
      out[#out + 1] = { full = full, name = name, id = id, short = short, head = head == "*", up = up, track = track, date = util.short_ago(date), subject = subject, upfull = upfull, time = tonumber(time) }
    end
  end
  return out
end

--- Every ref under `prefix` by name and id only: no commit is read, so this
--- stays quick with tens of thousands of refs.
local function git_names(a, prefix, sort)
  local args = { "for-each-ref", "--format=%(refname)%1f%(objectname)" }
  if sort then
    args[#args + 1] = "--sort=" .. sort
  end
  args[#args + 1] = prefix
  local res = a:run(args)
  if res.code ~= 0 then
    error(util.first_line(res.stderr))
  end
  local out = {}
  for full, id in res.stdout:gmatch("([^\n]-)\31(%x+)") do
    out[#out + 1] = { full, id }
  end
  return out
end

--- Your branches (bookmarks): the checked-out one first, then newest commit
--- first, then by name. One with no commit time (deleted) goes last.
local function newest_first(x, y)
  if x.head ~= y.head then
    return x.head
  end
  local tx, ty = x.time or -math.huge, y.time or -math.huge
  if tx ~= ty then
    return tx > ty
  end
  return x.name < y.name
end

--- Which remote a refs/remotes/ ref belongs to: remote, branch.
local function split_remote(remotes, full)
  for _, r in ipairs(remotes) do
    local p = "refs/remotes/" .. r .. "/"
    if full:sub(1, #p) == p then
      return r, full:sub(#p + 1)
    end
  end
end

--- Every remote branch, names only. `tracked` maps origin/x to its local branch.
local function git_all_remotes(a, remotes, tracked)
  local by = {}
  for _, r in ipairs(remotes) do
    by[r] = {}
  end
  for _, e in ipairs(git_names(a, "refs/remotes")) do
    local full = e[1]
    local r, branch = split_remote(remotes, full)
    if r and branch ~= "HEAD" then
      local name = r .. "/" .. branch
      local list = by[r]
      list[#list + 1] = { kind = "remote", lazy = true, full = full, name = name, id = e[2], remote = r, branch = branch, local_name = tracked[name] }
    end
  end
  return by
end

--- Add the branches the last names refresh saw on each remote that aren't
--- fetched: `all` is remote -> rows; shape(remote, branch) makes a row's names.
local function add_unfetched(saved_by_remote, all, shape)
  for rem, saved in pairs(saved_by_remote) do
    local list = all[rem] or {}
    all[rem] = list
    local have = {}
    for i, r in ipairs(list) do
      have[r.branch] = true
      if i % 5000 == 0 then
        util.breathe()
      end
    end
    local added = false
    for i, e in ipairs(saved.names) do
      if i % 5000 == 0 then
        util.breathe()
      end
      if not have[e[1]] then
        local r = shape(rem, e[1])
        r.kind, r.remote, r.branch = "remote", rem, e[1]
        r.lazy, r.dated, r.unfetched = true, true, true
        list[#list + 1] = r
        added = true
      end
    end
    if added then
      util.sort(list, function(x, y)
        return x.branch < y.branch
      end)
    end
  end
end

local function load_git(self)
  local a = self.adapter
  local remotes = remote.remotes(a)
  local locals, tracked, wanted = {}, {}, {}
  for _, row in ipairs(git_refs(a, { "refs/heads" })) do
    row.kind = "local"
    if row.up ~= "" then
      row.upstream = row.up
      row.ahead, row.behind, row.gone = parse_track(row.track)
      tracked[row.up] = row.name
      if vim.startswith(row.upfull, "refs/remotes/") then
        wanted[row.upfull] = true
      end
    end
    locals[#locals + 1] = row
  end
  table.sort(locals, newest_first)
  -- Trunk: what origin/HEAD points at, else origin/main or origin/master.
  local trunk
  local head = a:run({ "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD" })
  if head.code == 0 and vim.trim(head.stdout) ~= "" then
    trunk = vim.trim(head.stdout)
  end
  local candidates = trunk and { trunk } or { "refs/remotes/origin/main", "refs/remotes/origin/master" }
  local patterns = vim.tbl_keys(wanted)
  for _, c in ipairs(candidates) do
    if not wanted[c] then
      patterns[#patterns + 1] = c
    end
  end
  -- A pattern also matches refs below it (origin/main/x), so keep exact hits only.
  local found = {}
  for _, row in ipairs(git_refs(a, patterns)) do
    found[row.full] = row
  end
  if not trunk then
    for _, c in ipairs(candidates) do
      if found[c] then
        trunk = c
        break
      end
    end
  end
  local by_remote, shown = {}, {}
  for _, r in ipairs(remotes) do
    by_remote[r] = {}
  end
  for _, row in pairs(found) do
    if wanted[row.full] or row.full == trunk then
      local r, branch = split_remote(remotes, row.full)
      if r then
        row.kind, row.remote, row.branch = "remote", r, branch
        row.local_name = tracked[row.name]
        row.trunk = row.full == trunk or nil
        table.insert(by_remote[r], row)
        shown[row.full] = true
      end
    end
  end
  local groups = {}
  for _, r in ipairs(remotes) do
    -- Trunk first, then by name.
    table.sort(by_remote[r], function(x, y)
      if (x.trunk or false) ~= (y.trunk or false) then
        return x.trunk or false
      end
      return x.name < y.name
    end)
    groups[#groups + 1] = { name = r, refs = by_remote[r] }
  end
  local tags = {}
  for _, e in ipairs(git_names(a, "refs/tags", "-v:refname")) do
    tags[#tags + 1] = { kind = "tag", lazy = true, full = e[1], name = e[1]:sub(#"refs/tags/" + 1), id = e[2] }
  end
  local all
  local saved = saved_names.read(a, remotes)
  if self.all then
    all = git_all_remotes(a, remotes, tracked)
    add_unfetched(saved, all, function(rem, branch)
      return { full = ("refs/remotes/%s/%s"):format(rem, branch), name = rem .. "/" .. branch }
    end)
  end
  self.data = { locals = locals, remotes = groups, tags = tags, all = all, shown = shown, has_remotes = #remotes > 0, saved = saved }
end

local JJ_FIELDS = table.concat({
  "name",
  'if(remote, remote, "")',
  "tracked",
  "present",
  "conflict",
  'if(normal_target, normal_target.commit_id(), "")',
  'if(normal_target, normal_target.change_id().short(8), "")',
  'if(normal_target, normal_target.committer().timestamp().ago(), "")',
  'if(normal_target, normal_target.description().first_line(), "")',
  'if(remote, if(tracked, if(tracking_present, tracking_behind_count.lower() ++ "/" ++ tracking_ahead_count.lower(), ""), ""), "")',
  -- Commit time in seconds, for sorting; a conflicted bookmark's newest side counts.
  'if(normal_target, normal_target.committer().timestamp().format("%s"), added_targets.map(|c| c.committer().timestamp().format("%s")).join(","))',
}, ' ++ "\\x1f" ++ ')
local JJ_FULL = JJ_FIELDS .. ' ++ "\\x1e"'

--- Every bookmark in one list: each remote one by name only (no commit loaded),
--- and a full row (\x1d first, \x1d\x1e last) for yours, the tracked ones and trunk's.
local JJ_ONE = 'if(remote, name ++ "\\x1f" ++ remote ++ "\\x1f" ++ tracked ++ "\\x1e", "") ++ if(!remote || tracked || '
  .. table.concat(
    vim.tbl_map(function(n)
      return ("name == %q"):format(n)
    end, TRUNKS),
    " || "
  )
  .. ', "\\x1d" ++ '
  .. JJ_FIELDS
  .. ' ++ "\\x1d\\x1e", "")'

local function jj_records(res)
  if res.code ~= 0 then
    error(util.first_line(res.stderr))
  end
  local out = {}
  for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    if rec ~= "" then
      out[#out + 1] = rec
    end
  end
  return out
end

local function remote_order(order)
  table.sort(order, function(x, y)
    return (x == "origin" and 0 or 1) < (y == "origin" and 0 or 1) or ((x == "origin") == (y == "origin") and x < y)
  end)
  return order
end

--- Every remote bookmark, names only (no commit loaded; the id is looked up
--- when it's needed). There can be 70k of them: parsed with one pattern, and
--- the editor gets a turn every few thousand so it doesn't freeze.
local function jj_all_remotes(res, locals)
  if res.code ~= 0 then
    error(util.first_line(res.stderr))
  end
  local by = {}
  local n = 0
  for name, rem, tracked in res.stdout:gmatch("\n*([^\29\31\30]*)\31([^\29\31\30]*)\31([^\29\31\30]*)\30") do
    if name ~= "" and rem ~= "" and rem ~= "git" then
      local list = by[rem]
      if not list then
        list = {}
        by[rem] = list
      end
      local full = name .. "@" .. rem
      list[#list + 1] = {
        kind = "remote",
        lazy = true,
        name = full,
        full = full,
        remote = rem,
        branch = name,
        tracked = tracked == "true",
        local_name = locals[name] and name or nil,
      }
    end
    n = n + 1
    if n % 5000 == 0 then
      util.breathe()
    end
  end
  return by
end

--- "On origin" order: fetched bookmarks first, then by name.
local function their_order(x, y)
  if (not x.unfetched) ~= (not y.unfetched) then
    return not x.unfetched
  end
  return x.name < y.name
end

local function load_jj(self)
  local a = self.adapter
  -- Each jj call has a fixed cost that grows with the number of bookmarks, so one
  -- list has them all (full rows only for yours, their tracked remotes and trunk's),
  -- next to where @ is and the remotes.
  local res = util.all({
    function()
      return a:run({ "bookmark", "list", "--all-remotes", "-T", JJ_ONE })
    end,
    function()
      return remote.jj_here(a)
    end,
    function()
      return remote.remotes(a)
    end,
  })
  local failed = { code = 1, stderr = "jj bookmark list failed" }
  local recs, seen = {}, {}
  local function keep(rec)
    local name, rem = rec:match("^([^\31]*)\31([^\31]*)")
    local k = (name or "") .. "@" .. (rem or "")
    if name and not seen[k] then
      seen[k] = true
      recs[#recs + 1] = rec
    end
  end
  local function add(list)
    for _, rec in ipairs(jj_records(list or failed)) do
      keep(rec)
    end
  end
  local list = res[1] or failed
  if list.code ~= 0 then
    error(util.first_line(list.stderr))
  end
  -- The full rows: each starts with \x1d, so finding them skips the name-only ones.
  for rec in list.stdout:gmatch("\29([^\29\30]*)\29\30") do
    keep(rec)
  end
  local local_names = {}
  for _, rec in ipairs(recs) do
    local name, rem = rec:match("^([^\31]*)\31([^\31]*)")
    if rem == "" then
      local_names[name] = true
    end
  end
  -- A remote bookmark named like one of yours but not tracked: rare, so its full
  -- row costs a second round only when there is one.
  local names_res = list
  if names_res and names_res.code == 0 then
    local extra, n = {}, 0
    for name, rem, tracked in names_res.stdout:gmatch("\n*([^\29\31\30]*)\31([^\29\31\30]*)\31([^\29\31\30]*)\30") do
      if local_names[name] and tracked ~= "true" and rem ~= "git" and not seen[name .. "@" .. rem] then
        extra[#extra + 1] = "exact:" .. name
      end
      n = n + 1
      if n % 5000 == 0 then
        util.breathe()
      end
    end
    if #extra > 0 then
      add(a:run(vim.list_extend({ "bookmark", "list", "--all-remotes", "-T", JJ_FULL }, extra)))
    end
  end
  local here = {}
  for _, n in ipairs(res[2] or {}) do
    here[n] = true
  end
  local remotes = res[3] or {}
  local locals, by_remote, order = {}, {}, {}
  local by_name = {}
  for _, rec in ipairs(recs) do
    local name, rem, tracked, present, conflict, id, short, date, subject, counts, times = unpack(vim.split(rec, SEP, { plain = true }))
    if name and name ~= "" and rem ~= "git" then
      local row = {
        name = name,
        id = id ~= "" and id or nil,
        short = short,
        date = util.short_ago(date),
        subject = subject ~= "" and subject or nil,
        conflict = conflict == "true",
        present = present == "true",
      }
      for t in (times or ""):gmatch("%d+") do
        row.time = math.max(row.time or 0, tonumber(t))
      end
      if rem == "" then
        row.kind = "local"
        row.head = here[name] or false
        row.full = name
        locals[#locals + 1] = row
        by_name[name] = row
      else
        row.kind = "remote"
        row.remote, row.branch = rem, name
        row.name = name .. "@" .. rem
        row.full = row.name
        row.tracked = tracked == "true"
        local behind, ahead = (counts or ""):match("^(%d+)/(%d+)$")
        row.local_ahead, row.local_behind = tonumber(behind), tonumber(ahead)
        if not by_remote[rem] then
          by_remote[rem] = {}
          order[#order + 1] = rem
        end
        table.insert(by_remote[rem], row)
      end
    end
  end
  -- Attach each local bookmark's tracked remote (origin first).
  remote_order(order)
  for _, rem in ipairs(order) do
    table.sort(by_remote[rem], function(x, y)
      return x.branch < y.branch
    end)
  end
  local shown = {}
  for _, rem in ipairs(order) do
    for _, r in ipairs(by_remote[rem]) do
      shown[r.full] = true
      local l = by_name[r.branch]
      if l then
        r.local_name = l.name
        if r.tracked and not l.upstream then
          l.upstream = r.name
          l.ahead, l.behind = r.local_ahead or 0, r.local_behind or 0
        elseif not r.tracked then
          l.untracked_remote = l.untracked_remote or r.name
        end
      end
      r.trunk = vim.tbl_contains(TRUNKS, r.branch) or nil
    end
  end
  -- A bookmark you deleted stays listed only while a remote still has it, since the
  -- next push deletes it there. jj 0.48 also lists one that only Git still knows
  -- about (colocated repos); there's nothing to push, so it isn't shown.
  for i = #locals, 1, -1 do
    local l = locals[i]
    if not l.present and not l.conflict and not l.upstream then
      table.remove(locals, i)
      by_name[l.name] = nil
    end
  end
  for _, rem in ipairs(order) do
    for _, r in ipairs(by_remote[rem]) do
      if r.local_name and not by_name[r.local_name] then
        r.local_name = nil
      end
    end
  end
  table.sort(locals, newest_first)
  local all
  local saved = saved_names.read(a, self.all and remotes or order)
  if self.all then
    all = jj_all_remotes(list, by_name)
    add_unfetched(saved, all, function(rem, branch)
      return { full = branch .. "@" .. rem, name = branch .. "@" .. rem, local_name = by_name[branch] and branch or nil }
    end)
    for rem in pairs(all) do
      if not by_remote[rem] then
        by_remote[rem] = {}
        order[#order + 1] = rem
      end
    end
    remote_order(order)
  end
  local groups = {}
  -- Per remote, the rows with no bookmark of yours ("On origin"), in the order that
  -- section shows them. Sorted here, a few thousand at a time, so no redraw has to
  -- sort tens of thousands of names; a search only filters this list.
  local theirs = {}
  for _, rem in ipairs(order) do
    groups[#groups + 1] = { name = rem, refs = by_remote[rem] }
    local list = {}
    for _, r in ipairs(by_remote[rem]) do
      if not r.tracked and not r.local_name then
        list[#list + 1] = r
      end
    end
    for i, r in ipairs(all and all[rem] or {}) do
      if not shown[r.full] and not r.tracked and not r.local_name then
        list[#list + 1] = r
      end
      if i % 5000 == 0 then
        util.breathe()
      end
    end
    theirs[rem] = util.sort(list, their_order)
  end
  local has = #order > 0 or #remotes > 0
  self.data = { locals = locals, remotes = groups, tags = {}, all = all, shown = shown, has_remotes = has, saved = saved, theirs = theirs }
end

function Branches:load()
  self.commit_cache = {}
  if self.adapter.kind == "jj" then
    -- jj always lists origin's bookmarks too (names only, commits load as rows draw).
    self.all = true
    load_jj(self)
  else
    load_git(self)
  end
end

--- The commit a names-only row points at, looked up the first time it's needed.
function Branches:ensure_id(r)
  if r.unfetched then
    return nil
  end
  if r.id or not r.lazy or self.adapter.kind ~= "jj" then
    return r.id
  end
  local id = self.adapter:resolve(("remote_bookmarks(exact:%q, exact:%q)"):format(r.branch, r.remote))
  r.id = id
  return id
end

--- Dates and subjects for names-only rows that were just drawn: one command
--- for the page, never for every remote branch.
local function git_dates(a, rows)
  local refs = {}
  for _, r in ipairs(rows) do
    refs[#refs + 1] = r.full
  end
  local fmt = table.concat({ "%(refname)", "%(committerdate:relative)", "%(*committerdate:relative)", "%(subject)", "%(*subject)" }, "%1f") .. "%1e"
  local res = a:run(vim.list_extend({ "for-each-ref", "--format=" .. fmt }, refs))
  local out = {}
  for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    local full, date, pdate, subject, psubject = unpack(vim.split(rec, SEP, { plain = true }))
    if full and full ~= "" then
      -- Annotated tags: the commit's date and subject, not the tag's.
      out[full] = { date = pdate ~= "" and pdate or date, subject = (psubject and psubject ~= "") and psubject or subject }
    end
  end
  return out
end

local JJ_DATES = table.concat({
  "name",
  'if(remote, remote, "")',
  'if(normal_target, normal_target.commit_id(), "")',
  'if(normal_target, normal_target.committer().timestamp().ago(), "")',
  'if(normal_target, normal_target.description().first_line(), "")',
  'if(normal_target, normal_target.change_id().short(8), "")',
}, ' ++ "\\x1f" ++ ') .. ' ++ "\\x1e"'

local function jj_dates(a, rows)
  local names, seen = {}, {}
  for _, r in ipairs(rows) do
    if not seen[r.branch] then
      seen[r.branch] = true
      names[#names + 1] = "exact:" .. r.branch
    end
  end
  local res = a:run(vim.list_extend({ "bookmark", "list", "--all-remotes", "-T", JJ_DATES }, names))
  local out = {}
  for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    local name, rem, id, date, subject, short = unpack(vim.split(rec, SEP, { plain = true }))
    if name and rem and rem ~= "" then
      out[name .. "@" .. rem] = { id = id ~= "" and id or nil, date = date, subject = subject, short = short ~= "" and short or nil }
    end
  end
  return out
end

function Branches:fill_dates(rows)
  local a = self.adapter
  util.spawn(function()
    local ok, got = pcall(a.kind == "jj" and jj_dates or git_dates, a, rows)
    got = ok and got or {}
    for _, r in ipairs(rows) do
      local g = got[r.full]
      r.dated = true
      if g then
        r.date = util.short_ago(g.date)
        r.subject = g.subject ~= "" and g.subject or nil
        r.id = r.id or g.id
        r.short = r.short or g.short
      end
    end
    if self:valid() then
      self:render()
    end
  end)
end

--- The commit the last names refresh saw `r` at on its remote, when that
--- differs from the one fetched here (nil: same, unknown, or not fetched).
function Branches:origin_tip(r)
  if r.kind ~= "remote" or r.unfetched or not r.id then
    return nil
  end
  local saved = self.data.saved and self.data.saved[r.remote]
  local tip = saved and saved.by[r.branch]
  return tip and tip ~= r.id and tip or nil
end

--- Mark drawn rows whose remote tip (from the last names refresh) isn't here:
--- the remote has commits you haven't fetched. A tip you do have means your
--- copy is newer than the refresh, so no mark. One cat-file for the page.
function Branches:check_behind(rows)
  local a = self.adapter
  util.spawn(function()
    local tips = {}
    for _, r in ipairs(rows) do
      tips[#tips + 1] = self:origin_tip(r)
    end
    local ok, missing = pcall(saved_names.missing, a, tips)
    missing = ok and missing or {}
    local any = false
    for _, r in ipairs(rows) do
      local tip = self:origin_tip(r)
      r.behind_origin = tip and missing[tip] or false
      any = any or r.behind_origin
    end
    if any and self:valid() then
      self:render()
    end
  end)
end

return {
  methods = Branches,
  SEP = SEP,
  their_order = their_order,
  git_all_remotes = git_all_remotes,
}
