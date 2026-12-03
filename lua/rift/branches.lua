-- The branches view (3): local and remote branches (bookmarks in jj) with how
-- far each is ahead of or behind its remote, and the output of every push,
-- fetch and pull on the right.
--
-- A monorepo's remote can carry tens of thousands of branches, so the list
-- starts with yours: local branches, the remote branches they track, and trunk.
-- "Show all remote" (or W) adds every other remote branch by name only, with
-- no per-branch commit reads, and / searches whatever is loaded. Those rows
-- get their date and subject a page at a time, only once they're drawn.
-- Branches the last names refresh (n in the fetch menu) saw on the remote but
-- that aren't fetched yet show there too, lighter: f fetches one. A fetched
-- remote branch the refresh saw at a commit you don't have gets a ↓: origin
-- has moved on since you fetched it.
local api = vim.api
local util = require("rift.util")
local ops = require("rift.ops")
local screen = require("rift.screen")
local output = require("rift.output")
local remote = require("rift.remote")
local saved_names = require("rift.names")

local M = {}

local Branches = setmetatable({}, { __index = screen.Screen })
-- The list across the top, the commits and the output log under it.
Branches.horizontal = true
Branches.__index = Branches
Branches.kind = "branches"
Branches.title = "branches"

local SEP, REC = "\31", "\30"
local PAGE = 100 -- rows a section shows before its "Show more" row
local MORE = 500 -- rows each "Show more" adds
local TRUNKS = { "main", "master", "trunk" } -- what jj's trunk() looks for

local function after()
  ops.refresh_all()
end

-- Data ---------------------------------------------------------------------------------

local function parse_track(t)
  t = t or ""
  return tonumber(t:match("ahead (%d+)")) or 0, tonumber(t:match("behind (%d+)")) or 0, t == "gone"
end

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
    local full, name, id, short, head, up, track, date, subject, upfull = unpack(vim.split(rec, SEP, { plain = true }))
    if full and full ~= "" then
      out[#out + 1] = { full = full, name = name, id = id, short = short, head = head == "*", up = up, track = track, date = util.short_ago(date), subject = subject, upfull = upfull }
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
  -- The checked-out branch first.
  table.sort(locals, function(x, y)
    if x.head ~= y.head then
      return x.head
    end
    return false
  end)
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
    local name, rem, tracked, present, conflict, id, short, date, subject, counts = unpack(vim.split(rec, SEP, { plain = true }))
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
  table.sort(locals, function(x, y)
    if x.head ~= y.head then
      return x.head
    end
    return x.name < y.name
  end)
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

-- Search -------------------------------------------------------------------------------

--- Every word of the query appears in the name (case-insensitive).
local function matcher(query)
  if not query or query == "" then
    return nil
  end
  local words = vim.split(query:lower(), "%s+", { trimempty = true })
  return function(r)
    local name = r.name:lower()
    for _, w in ipairs(words) do
      if not name:find(w, 1, true) then
        return false
      end
    end
    return true
  end
end

local function filter(list, match)
  if not match then
    return list
  end
  local out = {}
  for _, r in ipairs(list) do
    if match(r) then
      out[#out + 1] = r
    end
  end
  return out
end

function Branches:search()
  screen.input("Search branches: ", self.query, function(q)
    self.query = q
    self.limit = {}
    self:render()
    self:focus(function(it)
      return it.kind == "ref"
    end)
    self:on_cursor()
  end)
end

function Branches:clear_search()
  if self.query then
    self.query = nil
    self.limit = {}
    self:render()
  end
end

--- Show all remote branches (names only), or go back to just yours.
function Branches:widen()
  if self.adapter.kind == "jj" then
    -- jj: ask the remote for every bookmark name right now (no commits), and list them.
    local a = self.adapter
    return util.spawn(function()
      -- This refreshes every rift view, this one included.
      remote.refresh_names(a)
    end)
  end
  self.all = not self.all
  self.limit = {}
  self:refresh({
    focus = function(it)
      return it.kind == "section" and it.section and it.section:match("^remote:")
    end,
  })
end

-- Rendering -------------------------------------------------------------------------------

local function trunc(s, n)
  s = s or ""
  if vim.fn.strchars(s) > n then
    return vim.fn.strcharpart(s, 0, n - 1) .. "…"
  end
  return s
end

local function right_of(r)
  if r.unfetched or (r.lazy and not r.dated) then
    return {}
  end
  local out = {}
  -- The change id it points at (jj), lined up on the right.
  if r.short and r.short ~= "" and r.kind ~= "tag" then
    out[#out + 1] = { r.short .. "  ", "RiftHash" }
  end
  if r.date and r.date ~= "" then
    out[#out + 1] = { r.date .. "  ", "RiftDim" }
  end
  out[#out + 1] = { trunc(r.subject or (r.conflict and "" or "(no description)"), 36) .. " ", r.subject and "RiftFile" or "RiftDim" }
  return out
end

local function ab(chunks, ahead, behind)
  if ahead and ahead > 0 then
    vim.list_extend(chunks, { { " " }, { "↑" .. ahead, "RiftAdded" } })
  end
  if behind and behind > 0 then
    vim.list_extend(chunks, { { " " }, { "↓" .. behind, "RiftRemoved" } })
  end
end

local function pad(text, width)
  return text .. string.rep(" ", math.max(0, width - vim.fn.strdisplaywidth(text)))
end

--- Cut the middle out of a long name so its start and end both show:
--- "nikhil/PLAT-482…streaming-api".
local function mid(s, n)
  local len = vim.fn.strchars(s)
  if len <= n then
    return s
  end
  local keep = n - 1
  local head = math.ceil(keep / 2)
  return vim.fn.strcharpart(s, 0, head) .. "…" .. vim.fn.strcharpart(s, len - (keep - head))
end

--- 77214 -> "77,214".
local function thousands(n)
  local s = tostring(n)
  local out = s:reverse():gsub("(%d%d%d)", "%1,"):reverse()
  return (out:gsub("^,", ""))
end

--- The name a row shows: a remote bookmark under "On <remote>" drops "@<remote>".
local function shown_name(r)
  if r.kind == "remote" and r.remote then
    local short = r.name:match("^(.*)@" .. vim.pesc(r.remote) .. "$")
    if short and short ~= "" then
      return short
    end
  end
  return r.name
end

-- The sync column is this wide at least, so the columns after it line up.
local SYNC_W = 7

--- A bookmark's sync with its remote, short: ✓ / ↑1 / ↓2 / ↑1 ↓2 / local. The
--- remote is named only when it isn't origin.
local function jj_sync(r)
  if r.kind == "remote" then
    -- Lighter when not fetched; ↓ when origin has moved on since you fetched it.
    return r.behind_origin and { { "↓", "RiftRemoved" } } or {}
  end
  if r.conflict then
    return { { "conflict", "RiftStatusX" } }
  elseif not r.present then
    return { { "deleted", "RiftDim" } }
  elseif r.upstream then
    local rem = r.upstream:match("@([^@]+)$") or "origin"
    local out = rem ~= "origin" and { { rem .. " ", "RiftDim" } } or {}
    if (r.ahead or 0) == 0 and (r.behind or 0) == 0 then
      out[#out + 1] = { "✓", "RiftAdded" }
    end
    if (r.ahead or 0) > 0 then
      out[#out + 1] = { "↑" .. r.ahead, "RiftAdded" }
    end
    if (r.behind or 0) > 0 then
      out[#out + 1] = { ((r.ahead or 0) > 0 and " " or "") .. "↓" .. r.behind, "RiftRemoved" }
    end
    return out
  elseif r.untracked_remote then
    return { { "untracked", "RiftDim" } }
  end
  return { { "local", "RiftDim" } }
end

local function width_of(chunks)
  local n = 0
  for _, c in ipairs(chunks) do
    n = n + vim.fn.strdisplaywidth(c[1])
  end
  return n
end

local function any_theirs(groups)
  for _, g in ipairs(groups) do
    for _, r in ipairs(g.list) do
      if not r.tracked and not r.local_name then
        return true
      end
    end
  end
  return false
end

--- jj: one row in columns: name, sync, change id, age, description.
function Branches:jj_row(b, r)
  local chunks = { r.head and { "▎", "RiftAccent" } or { " " } }
  local icon = r.kind == "local" and "⎇" or "⇡"
  local name_hl = r.head and "RiftStrong" or r.unfetched and "RiftUnfetched" or "RiftRev"
  vim.list_extend(chunks, { { icon .. " ", r.unfetched and "RiftUnfetched" or "RiftKey" }, { pad(mid(shown_name(r), self.name_w or 24), self.name_w or 0), name_hl }, { "  " } })
  local sync = jj_sync(r)
  vim.list_extend(chunks, sync)
  chunks[#chunks + 1] = { string.rep(" ", math.max(0, (self.sync_w or 0) - width_of(sync))) .. "  " }
  if not r.unfetched and not (r.lazy and not r.dated) then
    vim.list_extend(chunks, { { pad(r.short or "", 8), "RiftHash" }, { "  " }, { pad(r.date or "", 4), "RiftDim" }, { "  " } })
    local room = (api.nvim_win_is_valid(self.win) and api.nvim_win_get_width(self.win) or 80) - width_of(chunks) - 1
    if room >= 8 then
      chunks[#chunks + 1] = { trunc(r.subject or (r.conflict and "" or "(no description)"), room), r.subject and "RiftFile" or "RiftDim" }
    end
  end
  b:add(chunks, { kind = "ref", id = r.kind .. ":" .. r.full, ref = r })
end

function Branches:row(b, r)
  local a = self.adapter
  if a.kind == "jj" and r.kind ~= "tag" then
    return self:jj_row(b, r)
  end
  local chunks = { r.head and { "▎", "RiftAccent" } or { " " } }
  local icon = r.kind == "local" and "⎇" or r.kind == "tag" and "◆" or "⇡"
  -- A remote branch known only by name (not fetched) is drawn lighter.
  local name_hl = r.head and "RiftStrong" or r.unfetched and "RiftUnfetched" or "RiftRev"
  vim.list_extend(chunks, { { icon .. " ", r.unfetched and "RiftUnfetched" or "RiftKey" }, { r.name, name_hl }, { "  " } })
  if r.kind == "local" then
    if r.conflict then
      chunks[#chunks + 1] = { "conflict", "RiftStatusX" }
    elseif not r.present and a.kind == "jj" then
      chunks[#chunks + 1] = { "deleted · push to delete it on the remote", "RiftDim" }
    elseif r.gone then
      chunks[#chunks + 1] = { "→ " .. r.upstream .. " gone", "RiftDim" }
    elseif r.upstream then
      chunks[#chunks + 1] = { "→ " .. r.upstream, "RiftDim" }
      ab(chunks, r.ahead, r.behind)
    elseif r.untracked_remote then
      chunks[#chunks + 1] = { r.untracked_remote .. " not tracked", "RiftDim" }
    else
      chunks[#chunks + 1] = { a.kind == "jj" and "not on a remote" or "no upstream", "RiftDim" }
    end
  elseif r.kind == "remote" then
    if r.unfetched then
      -- Nothing here: its lighter name says it isn't fetched.
    elseif a.kind == "jj" then
      -- Tracked ones sit under "Tracked on <remote>" already.
      if not r.tracked then
        chunks[#chunks + 1] = { "not tracked", "RiftDim" }
      end
    elseif r.local_name then
      chunks[#chunks + 1] = { "← " .. r.local_name, "RiftDim" }
    end
    if r.trunk then
      chunks[#chunks + 1] = { (#chunks > 4 and " · " or "") .. "trunk", "RiftDim" }
    end
    if r.behind_origin then
      vim.list_extend(chunks, { { " " }, { "↓", "RiftRemoved" } })
    end
  end
  b:add(chunks, { kind = "ref", id = r.kind .. ":" .. r.full, ref = r }, { right = self:fit(chunks, right_of(r)) })
end

function Branches:section(b, key, title, count, extra, hint)
  local open = not self.collapsed[key]
  local chunks = { { " " }, { open and "▾" or "▸", "RiftChevron" }, { " " }, { title, "RiftHelpSection" } }
  if extra then
    chunks[#chunks + 1] = { " " .. extra, "RiftDim" }
  end
  if count then
    chunks[#chunks + 1] = { " " .. count, "RiftDim" }
  end
  if hint then
    chunks[#chunks + 1] = { "  " .. hint, "RiftDim" }
  end
  b:add(chunks, { kind = "section", section = key, id = "section:" .. key })
  return open
end

--- Rows of one section, a page at a time, with a "Show more" row after them.
function Branches:rows(b, key, list)
  local limit = self.limit[key] or PAGE
  for i = 1, math.min(#list, limit) do
    local r = list[i]
    if r.lazy and not r.dating then
      r.dating = true
      self.undated[#self.undated + 1] = r
    end
    if r.behind_origin == nil and not r.checking and self:origin_tip(r) then
      r.checking = true
      self.unchecked[#self.unchecked + 1] = r
    end
    self:row(b, r)
  end
  if #list > limit then
    b:add({ { "   " }, { "Show more", "RiftKey" }, { "  ⏎ · / searches them all", "RiftDim" } }, { kind = "more", section = key, id = "more:" .. key })
  end
end

function Branches:render_list(b)
  local d = self.data
  local a = self.adapter
  self.limit = self.limit or {}
  self.undated = {}
  self.unchecked = {}
  local match = matcher(self.query)
  -- What each section shows: what's loaded, narrowed to the search.
  local locals = filter(d.locals, match)
  local found = #locals
  local groups = {}
  for _, g in ipairs(a.kind == "jj" and d.theirs and d.remotes or {}) do
    -- jj: each remote's "On <remote>" rows, sorted when they loaded.
    local theirs = filter(d.theirs[g.name] or {}, match)
    found = found + #theirs
    groups[#groups + 1] = { name = g.name, list = theirs, theirs = theirs }
  end
  for _, g in ipairs(a.kind == "jj" and d.theirs and {} or d.remotes) do
    local list = filter(g.refs, match)
    local extra = d.all and d.all[g.name]
    if extra then
      list = vim.list_slice(list, 1)
      for _, r in ipairs(extra) do
        if not d.shown[r.full] and (not match or match(r)) then
          list[#list + 1] = r
        end
      end
    end
    found = found + #list
    groups[#groups + 1] = { name = g.name, list = list }
  end
  local tags = filter(d.tags, match)
  found = found + #tags
  if match then
    b:add({ { " " }, { "/", "RiftKey" }, { " " .. self.query, "RiftStrong" }, { "  ⎋ clears", "RiftDim" } })
    if found == 0 then
      b:add({ { " " }, { a.kind == "jj" and "Nothing matches · W refreshes the names on the remote" or d.all and "Nothing matches" or "Nothing you have matches · Show all remote searches every remote branch", "RiftDim" } })
    end
    b:blank()
  end
  local any = false -- a section is above, so the next one gets a blank line
  if a.kind == "jj" then
    -- Column widths for the rows: the longest name shown, up to 30% of the
    -- window (longer ones lose their middle), and the sync text.
    local width = api.nvim_win_is_valid(self.win) and api.nvim_win_get_width(self.win) or 80
    local cap = math.max(24, math.floor(width * 0.30))
    self.name_w, self.sync_w = 0, SYNC_W
    -- Tens of thousands of remote names: a name no longer in bytes than the widest
    -- so far can't be wider, so only the others are measured.
    local function measure(list)
      for _, r in ipairs(list) do
        if #r.name > self.name_w and self.name_w < cap then
          self.name_w = math.min(cap, math.max(self.name_w, vim.fn.strdisplaywidth(shown_name(r))))
        end
        if r.kind ~= "remote" then -- a remote row's sync is "↓" or nothing
          self.sync_w = math.max(self.sync_w, width_of(jj_sync(r)))
        end
      end
    end
    measure(locals)
    for _, g in ipairs(groups) do
      measure(g.theirs or vim.tbl_filter(function(r)
        return not r.tracked and not r.local_name
      end, g.list))
    end
  end
  if not match or #locals > 0 then
    any = true
    if self:section(b, "local", a.kind == "jj" and "Bookmarks" or "Local", #locals) then
      self:rows(b, "local", locals)
      if #d.locals == 0 then
        b:add({ { "   " }, { a.kind == "jj" and "no bookmarks yet · n makes one at @" or "no branches", "RiftDim" } })
      end
    end
  end
  if a.kind == "jj" then
    -- jj: a tracked remote bookmark is its local one (that row shows how they compare).
    -- The rest of origin's bookmarks, the ones with no bookmark of yours, get their own
    -- section: fetched ones first, then the names W last saw (lighter).
    for _, g in ipairs(groups) do
      local theirs = g.theirs
      if not theirs then
        theirs = vim.tbl_filter(function(r)
          return not r.tracked and not r.local_name
        end, g.list)
        table.sort(theirs, their_order)
      end
      if #theirs > 0 then
        if any then
          b:blank()
        end
        any = true
        local key = "untracked:" .. g.name
        local fetched = 0
        for _, r in ipairs(theirs) do
          if not r.unfetched then
            fetched = fetched + 1
          end
        end
        local count = thousands(#theirs) .. ((fetched > 0 and fetched < #theirs) and (" · " .. thousands(fetched) .. " fetched") or "")
        if self:section(b, key, "On " .. g.name, count, nil, "f fetches · t makes it yours · W refreshes the names") then
          self:rows(b, key, theirs)
        end
      end
    end
    if d.has_remotes and not any_theirs(groups) then
      b:blank()
      b:add({ { "   " }, { "W", "RiftKey" }, { " lists the bookmarks on the remote (names only)", "RiftDim" } }, { kind = "expand", id = "expand" })
    end
  else
    for _, g in ipairs(groups) do
      if #g.list > 0 then
        if any then
          b:blank()
        end
        any = true
        local key = "remote:" .. g.name
        if self:section(b, key, "Remote", #g.list, g.name) then
          self:rows(b, key, g.list)
        end
      end
    end
    if not d.all and d.has_remotes then
      b:blank()
      b:add({ { "   " }, { "Show all remote", "RiftKey" } }, { kind = "expand", id = "expand" })
    end
  end
  if #tags > 0 then
    b:blank()
    if self.collapsed.tags == nil then
      self.collapsed.tags = true
    end
    if self:section(b, "tags", "Tags", #tags) then
      self:rows(b, "tags", tags)
    end
  end
  if #self.undated > 0 then
    self:fill_dates(self.undated)
  end
  if #self.unchecked > 0 then
    self:check_behind(self.unchecked)
  end
end

function Branches:winbar_keys()
  if self.adapter.kind == "jj" then
    return { { "⏎", "new on it" }, { "f", "fetch it" }, { "t", "track / make yours" }, { "W", "refresh names" }, { "P", "push" }, { "F", "fetch" }, { "n", "new" }, { "/", "search" }, { "?", "keys" } }
  end
  return { { "⏎", "checkout" }, { "n", "new" }, { "D", "delete" }, { "P", "push" }, { "f", "fetch it" }, { "F", "fetch" }, { "/", "search" }, { "?", "keys" } }
end

-- Under the list: the selected branch's latest commits (on a wide window) beside
-- the output log.

local function side_line(lines, marks, chunks)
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

function Branches:commits_of(r)
  if not self:ensure_id(r) then
    return {}
  end
  local key = r.id
  self.commit_cache = self.commit_cache or {}
  if self.commit_cache[key] then
    return self.commit_cache[key]
  end
  local a = self.adapter
  local list = {}
  if a.kind == "jj" then
    local res = a:run({ "log", "--no-graph", "-n", "6", "-r", "::" .. r.id .. " ~ root()", "-T", 'change_id.short(8) ++ "\\x1f" ++ description.first_line() ++ "\\n"' })
    for _, l in ipairs(util.lines(res.stdout)) do
      local short, subject = unpack(vim.split(l, SEP, { plain = true }))
      list[#list + 1] = { short = short, subject = subject }
    end
  else
    local res = a:run({ "log", "-6", "--format=%h%x1f%s", r.id })
    for _, l in ipairs(util.lines(res.stdout)) do
      local short, subject = unpack(vim.split(l, SEP, { plain = true }))
      list[#list + 1] = { short = short, subject = subject }
    end
  end
  self.commit_cache[key] = list
  return list
end

function Branches:render_side()
  self:render_output()
  if not self:side_visible() then
    return
  end
  local it = self:item_at()
  local r = it and it.kind == "ref" and it.ref or nil
  local gen = self.gen
  util.spawn(function()
    local commits = r and self:commits_of(r) or {}
    if gen ~= self.gen or not self:valid() then
      return
    end
    local lines, marks = {}, {}
    if r then
      if r.unfetched then
        side_line(lines, marks, { { "  " }, { "not fetched yet · f fetches it", "RiftDim" } })
      elseif r.behind_origin then
        side_line(lines, marks, { { "  " }, { "↓", "RiftRemoved" }, { " " .. r.remote .. " has newer commits · f fetches them", "RiftDim" } })
      end
      for _, c in ipairs(commits) do
        side_line(lines, marks, { { "  " }, { c.short, "RiftHash" }, { " " }, { c.subject ~= "" and c.subject or "(no description)", c.subject ~= "" and "RiftFile" or "RiftDim" } })
      end
    else
      side_line(lines, marks, { { "  " }, { "pick a branch to see its latest commits", "RiftDim" } })
    end
    self:set_side(lines, marks)
    local name = r and util.sl_escape(r.name) or "commits"
    self:side_winbar("%#RiftWinbarRev# " .. name .. " %#RiftWinbarSep#│ %#RiftWinbarPath#latest commits")
  end)
end

--- The output pane under the list: every push, fetch and pull, newest first.
function Branches:render_output()
  if not self:valid() then
    return
  end
  local lines, marks, map = {}, {}, {}
  local list = output.list(self.adapter.root)
  if #list == 0 then
    side_line(lines, marks, { { "  " }, { "push, fetch and pull results land here", "RiftDim" } })
  end
  for i = #list, 1, -1 do
    local e = list[i]
    local mark = e.running and { output.spinner(), "RiftAccent" } or e.ok and { "✓", "RiftAdded" } or { "✗", "RiftRemoved" }
    local chunks = { { "  " }, { e.time, "RiftDim" }, { " " }, mark, { " " }, { e.label, "RiftFile" } }
    if e.note then
      chunks[#chunks + 1] = { " · " .. e.note, "RiftDim" }
    elseif e.running then
      chunks[#chunks + 1] = { " · running", "RiftDim" }
    end
    local took = output.elapsed(e)
    if took then
      chunks[#chunks + 1] = { " · " .. took, "RiftDim" }
    end
    side_line(lines, marks, chunks)
    map[#lines] = e
    -- The command itself, under its result.
    side_line(lines, marks, { { "         " }, { "$ " .. e.cmd, "RiftDim" } })
    map[#lines] = e
  end
  self.out_map = map
  self:set_output(lines, marks)
  local running = output.running(self.adapter.root)
  local now = ""
  if running then
    local took = output.elapsed(running)
    now = "%#RiftAccent#" .. output.spinner() .. " %#RiftWinbarPath#" .. util.sl_escape(running.label) .. (took and (" · " .. took) or "")
  end
  self:output_winbar("%#RiftWinbarRev# output %#RiftWinbarSep#│ " .. now .. "%=%#RiftKey#⏎%#RiftDim# full output  %#RiftKey#O%#RiftDim# go here ")
end

function Branches:output_keys()
  local keys = screen.Screen.side_keys(self)
  keys["<CR>"] = function()
    local e = self.out_map and self.out_map[api.nvim_win_get_cursor(self.owin)[1]]
    if e then
      output.show(e)
    end
  end
  return keys
end

-- Actions ------------------------------------------------------------------------------

function Branches:selected(kinds)
  local it = self:item_at()
  local r = it and it.kind == "ref" and it.ref
  if not r then
    util.notify("put the cursor on a branch first")
    return nil
  end
  if kinds and not vim.tbl_contains(kinds, r.kind) then
    return nil, r
  end
  return r
end

--- A row the remote has but that isn't fetched: nothing to check out or diff yet.
local function unfetched(r)
  if r and r.unfetched then
    util.notify(r.name .. " isn't fetched yet: f fetches it")
    return true
  end
end

local function fail(what, res)
  require("rift.editor").fail(what, res)
  return false
end

local function git_switch(a, args, name)
  local res = a:run(vim.list_extend({ "switch" }, args))
  if res.code == 0 then
    util.notify("switched to " .. name)
    return true
  end
  if not (res.stderr:find("would be overwritten") or res.stderr:find("Please commit your changes or stash them")) then
    return fail("couldn't switch to " .. name, res)
  end
  if not ops.confirm(("Switching to %s would overwrite your uncommitted changes. Stash them, switch, and bring them back?"):format(name)) then
    return false
  end
  local st = a:run({ "stash", "push", "--include-untracked", "-m", "rift: switching to " .. name })
  if st.code ~= 0 then
    return fail("couldn't stash your changes", st)
  end
  res = a:run(vim.list_extend({ "switch" }, args))
  if res.code ~= 0 then
    a:run({ "stash", "pop" })
    return fail("couldn't switch to " .. name, res)
  end
  local pop = a:run({ "stash", "pop" })
  if pop.code ~= 0 then
    util.warn(("switched to %s, but your changes didn't apply cleanly: resolve the conflicts; they're also kept in stash@{0}"):format(name))
    return true
  end
  util.notify("switched to " .. name .. " and brought your changes along")
  return true
end

function Branches:checkout()
  local it = self:item_at()
  if it and it.kind == "section" then
    return self:toggle_section()
  elseif it and it.kind == "expand" then
    return self:widen()
  elseif it and it.kind == "more" then
    -- The first new row lands where "Show more" was.
    local lnum = api.nvim_win_get_cursor(self.win)[1]
    self.limit[it.section] = (self.limit[it.section] or PAGE) + MORE
    self:render()
    pcall(api.nvim_win_set_cursor, self.win, { lnum, 0 })
    return self:on_cursor()
  end
  local r = self:selected()
  if not r or unfetched(r) then
    return
  end
  local a = self.adapter
  util.spawn(function()
    if a.kind == "jj" then
      if not self:ensure_id(r) then
        return util.warn(r.name .. " is conflicted: resolve it with jj bookmark set first")
      end
      -- Logged like a fetch, so the output pane shows the command and, once
      -- it's done, the new change @ is on.
      local _, entry = output.run(a, "new change on " .. r.name, { "new", r.id }, {
        quiet = true,
        finish = function(res)
          if res.code ~= 0 then
            return nil
          end
          local at = a:run({ "log", "--no-graph", "-r", "@", "-T", "change_id.shortest(8)" })
          local id = vim.trim(at.stdout or "")
          return id ~= "" and ("@ is now " .. id) or "done"
        end,
      })
      if not entry.ok then
        util.warn("couldn't start a change on " .. r.name .. ": " .. entry.note)
        return after()
      end
      util.notify(("%s, a new change on top of %s"):format(entry.note, r.name))
      return after()
    end
    if r.kind == "local" then
      if r.head then
        return util.notify("already on " .. r.name)
      end
      git_switch(a, { r.name }, r.name)
    elseif r.kind == "remote" then
      if r.local_name then
        git_switch(a, { r.local_name }, r.local_name)
      elseif a:resolve("refs/heads/" .. r.branch) then
        git_switch(a, { r.branch }, r.branch)
      else
        git_switch(a, { "--track", r.name }, r.branch)
      end
    else
      git_switch(a, { "--detach", r.name }, r.name .. " (detached)")
    end
    after()
  end)
end

function Branches:edit()
  if self.adapter.kind ~= "jj" then
    return self:checkout()
  end
  local r = self:selected()
  if not r or unfetched(r) then
    return
  end
  util.spawn(function()
    if not self:ensure_id(r) then
      return util.warn(r.name .. " is conflicted: resolve it with jj bookmark set first")
    end
    local res = self.adapter:run({ "edit", r.id }, true)
    if res.code ~= 0 then
      return fail("couldn't edit " .. r.name, res)
    end
    util.notify("editing " .. r.name .. ": @ is now " .. (r.short or ""))
    after()
  end)
end

function Branches:new_branch()
  local a = self.adapter
  if a.kind == "jj" then
    util.spawn(function()
      local res = a:run({ "log", "--no-graph", "-r", "@", "-T", 'if(empty && description == "", "empty", "")' }, true)
      local rev = vim.trim(res.stdout) == "empty" and "@-" or "@"
      vim.schedule(function()
        screen.input(("New bookmark at %s: "):format(rev), nil, function(name)
          local out = a:run({ "bookmark", "create", name, "-r", rev })
          if out.code ~= 0 then
            return fail("couldn't create " .. name, out)
          end
          util.notify(("bookmark %s is at %s · P pushes it"):format(name, rev))
          after()
        end)
      end)
    end)
    return
  end
  local it = self:item_at()
  local from = it and it.kind == "ref" and it.ref or nil
  if unfetched(from) then
    return
  end
  local base = from and from.name or "HEAD"
  local default = from and from.kind == "remote" and from.branch or nil
  screen.input(("New branch from %s: "):format(base), default, function(name)
    local args = { "-c", name }
    if from then
      args[#args + 1] = from.kind == "local" and from.name or from.full
    end
    if git_switch(a, args, name) then
      after()
    end
  end)
end

function Branches:rename()
  local _, other = self:selected({ "local" })
  local r = _
  if not r then
    if other then
      util.notify("only local " .. (self.adapter.kind == "jj" and "bookmarks" or "branches") .. " can be renamed")
    end
    return
  end
  local a = self.adapter
  screen.input(("Rename %s to: "):format(r.name), r.name, function(name)
    if name == r.name then
      return
    end
    local res = a.kind == "jj" and a:run({ "bookmark", "rename", r.name, name }) or a:run({ "branch", "-m", r.name, name })
    if res.code ~= 0 then
      return fail("couldn't rename " .. r.name, res)
    end
    util.notify(("renamed %s to %s"):format(r.name, name))
    after()
  end)
end

function Branches:delete()
  local r = self:selected()
  if not r then
    return
  end
  local a = self.adapter
  util.spawn(function()
    if a.kind == "jj" then
      if r.kind ~= "local" then
        return util.notify(("jj deletes %s through its local bookmark: delete %s, then push"):format(r.name, r.branch))
      end
      if not ops.confirm(("Delete bookmark %s? If it's on a remote, the next push deletes it there too."):format(r.name)) then
        return
      end
      local res = a:run({ "bookmark", "delete", "exact:" .. r.name })
      if res.code ~= 0 then
        return fail("couldn't delete " .. r.name, res)
      end
      util.notify("deleted " .. r.name .. " · u undoes it")
      return after()
    end
    if r.kind == "local" then
      if r.head then
        return util.warn(r.name .. " is checked out: switch to another branch first")
      end
      if not ops.confirm(("Delete branch %s? Its tip is %s, so it can be recreated from there."):format(r.name, r.short)) then
        return
      end
      local res = a:run({ "branch", "-d", r.name })
      if res.code ~= 0 and (res.stderr:find("not fully merged") or res.stderr:find("is not merged")) then
        if not ops.confirm(("%s has commits that aren't merged anywhere. Delete it anyway? Its tip is %s."):format(r.name, r.short)) then
          return
        end
        res = a:run({ "branch", "-D", r.name })
      end
      if res.code ~= 0 then
        return fail("couldn't delete " .. r.name, res)
      end
      util.notify(("deleted %s (it was at %s)"):format(r.name, r.short))
    elseif r.kind == "remote" then
      if not ops.confirm(("Delete %s on %s? This runs git push %s --delete %s."):format(r.branch, r.remote, r.remote, r.branch)) then
        return
      end
      output.run(a, ("delete %s on %s"):format(r.branch, r.remote), { "push", r.remote, "--delete", r.branch }, { kind = "push" })
    else
      if not ops.confirm(("Delete tag %s? This deletes it here only, not on any remote."):format(r.name)) then
        return
      end
      local res = a:run({ "tag", "-d", r.name })
      if res.code ~= 0 then
        return fail("couldn't delete " .. r.name, res)
      end
      util.notify("deleted tag " .. r.name)
    end
    after()
  end)
end

function Branches:track()
  local r = self:selected()
  if not r then
    return
  end
  local a = self.adapter
  -- jj: t on a bookmark only known by name fetches it first, then tracks it.
  if r.unfetched and a.kind == "jj" and r.remote then
    return util.spawn(function()
      local got = remote.fetch_branch(a, r.remote, r.branch)
      if got and got.code ~= 0 then
        return
      end
      local t = a:run({ "bookmark", "track", r.branch .. "@" .. r.remote })
      if t.code ~= 0 then
        return fail("fetched " .. r.name .. " but couldn't track it", t)
      end
      util.notify(("tracking %s · it's one of your bookmarks now"):format(r.name))
      after()
    end)
  end
  if unfetched(r) then
    return
  end
  util.spawn(function()
    local res, done
    if a.kind == "jj" then
      local target = r
      if r.kind == "local" then
        target = nil
        for _, g in ipairs(self.data.remotes) do
          for _, x in ipairs(g.refs) do
            if x.branch == r.name and (not target or not x.tracked) then
              target = x
            end
          end
        end
        if not target then
          return util.notify(r.name .. " isn't on any remote yet: P pushes it")
        end
        if r.upstream and not r.untracked_remote then
          target = { name = r.upstream, tracked = true }
        end
      end
      if target.tracked then
        res, done = a:run({ "bookmark", "untrack", target.name }), "stopped tracking " .. target.name
      else
        res, done = a:run({ "bookmark", "track", target.name }), "tracking " .. target.name
      end
    elseif r.kind == "local" then
      if r.upstream then
        res, done = a:run({ "branch", "--unset-upstream", r.name }), r.name .. " no longer tracks " .. r.upstream
      else
        -- Offer every remote branch (names only), same-named ones first.
        local items = {}
        local ok, by = pcall(git_all_remotes, a, remote.remotes(a), {})
        for _, list in pairs(ok and by or {}) do
          for _, x in ipairs(list) do
            local item = { chunks = { { "⇡ ", "RiftKey" }, { x.name, "RiftRev" } }, ref = x }
            if x.branch == r.name then
              table.insert(items, 1, item)
            else
              items[#items + 1] = item
            end
          end
        end
        if #items == 0 then
          return util.notify("no remote branches to track: P pushes " .. r.name .. " and tracks it")
        end
        vim.schedule(function()
          screen.choose(items, r.name .. " tracks", function(item)
            local out = a:run({ "branch", "--set-upstream-to=" .. item.ref.name, r.name })
            if out.code ~= 0 then
              return fail("couldn't set the upstream", out)
            end
            util.notify(r.name .. " tracks " .. item.ref.name)
            after()
          end)
        end)
        return
      end
    elseif r.kind == "remote" then
      if r.local_name then
        return util.notify(r.local_name .. " already tracks " .. r.name)
      elseif a:resolve("refs/heads/" .. r.branch) then
        res, done = a:run({ "branch", "--set-upstream-to=" .. r.name, r.branch }), r.branch .. " tracks " .. r.name
      else
        res, done = a:run({ "branch", "--track", r.branch, r.name }), ("made %s, tracking %s"):format(r.branch, r.name)
      end
    else
      return util.notify("tags don't track anything")
    end
    if res.code ~= 0 then
      return fail("couldn't change tracking", res)
    end
    util.notify(done)
    after()
  end)
end

function Branches:push()
  local it = self:item_at()
  local r = it and it.kind == "ref" and it.ref
  remote.push_menu(self.adapter, r and r.kind == "local" and r.name or nil)
end

--- Fetch just the branch under the cursor: a remote row fetches itself, a local
--- row its remote twin (the upstream, or in jj the tracked remote bookmark).
function Branches:fetch_one()
  local r = self:selected()
  if not r then
    return
  end
  local a = self.adapter
  util.spawn(function()
    if r.kind == "remote" then
      -- Fetch only: it stays on origin's side (t makes it yours).
      return remote.fetch_branch(a, r.remote, r.branch)
    elseif r.kind ~= "local" then
      return util.notify("f fetches a branch: tags come with F")
    end
    if a.kind == "jj" then
      local twin = r.upstream or r.untracked_remote
      if not twin then
        return util.notify(r.name .. " isn't on any remote yet: P pushes it")
      end
      local branch, rem = twin:match("^(.*)@([^@]+)$")
      return remote.fetch_branch(a, rem, branch)
    end
    local b = remote.git_branch(a, r.name)
    if not (b and b.upstream) then
      return util.notify(r.name .. " has no upstream: t picks one")
    end
    if not vim.tbl_contains(remote.remotes(a), b.remote) then
      return util.notify(r.name .. " tracks " .. b.upstream .. ", which isn't on a remote")
    end
    return remote.fetch_branch(a, b.remote, b.dest)
  end)
end

function Branches:diff()
  local r = self:selected()
  if not r or unfetched(r) then
    return
  end
  local left = r.kind == "local" and r.name or r.full
  if self.adapter.kind == "jj" then
    left = self:ensure_id(r)
  end
  require("rift").open({ kind = "range", left = left, merge_base = require("rift.config").options.merge_base }, { adapter = self.adapter })
end

--- c: the branch's commits that yours doesn't have, in the commit graph, so
--- c there cherry-picks one (V selects several). git: HEAD..branch.
--- jj: ::branch ~ ::@.
function Branches:pick_from()
  local r = self:selected()
  if not r or unfetched(r) then
    return
  end
  local a = self.adapter
  local revs
  if a.kind == "jj" then
    if r.kind == "local" then
      revs = ("::%q ~ ::@"):format(r.name)
    elseif r.kind == "remote" and r.branch and r.remote then
      revs = ("::%q@%q ~ ::@"):format(r.branch, r.remote)
    else
      local id = self:ensure_id(r)
      if not id then
        return
      end
      revs = ("::%s ~ ::@"):format(id)
    end
  else
    revs = "HEAD.." .. (r.kind == "local" and r.name or r.full or r.name)
  end
  for _, l in ipairs(require("rift.log").all()) do
    if l.adapter.root == a.root and l.revs then
      api.nvim_set_current_tabpage(l.tab)
      l.revs, l.all = revs, false
      l:refresh({ focus_head = true })
      return l
    end
  end
  return require("rift.log").open({ adapter = a, revs = revs })
end

function Branches:copy()
  local r = self:selected()
  if r then
    vim.fn.setreg("+", r.name)
    vim.fn.setreg('"', r.name)
    util.notify("copied " .. r.name)
  end
end

Branches.actions = {
  checkout = { util.by_kind("checkout · fold a section", "new change on it · fold a section"), function(s) s:checkout() end },
  edit = { util.by_kind("checkout", "edit it: jj edit"), function(s) s:edit() end },
  new = { util.by_kind("new branch from this one", "new bookmark at @"), function(s) s:new_branch() end },
  rename = { "rename", function(s) s:rename() end },
  delete = { "delete (asks first)", function(s) s:delete() end },
  track = { util.by_kind("track a remote branch · stop tracking", "track: make one on origin yours (fetching it first) · on yours, stop or start tracking"), function(s) s:track() end },
  push = { "push menu: push, force with lease, push as…", function(s) s:push() end },
  fetch = { util.by_kind("fetch and pull menu", "fetch menu"), function(s) remote.fetch_menu(s.adapter) end },
  fetch_one = { util.by_kind("fetch just this branch (on a local one: its remote branch)", "fetch just this bookmark (one on origin's side stays there: t makes it yours)"), function(s) s:fetch_one() end },
  diff = { "diff your work against this branch", function(s) s:diff() end },
  pick_from = { "its commits you don't have, to cherry-pick with c", function(s) s:pick_from() end },
  copy = { "copy the name", function(s) s:copy() end },
  undo = { util.by_kind("undo the last operation (branch reflog)", "undo the last jj operation (any, not just rift's)"), function(s) ops.undo(s.adapter) end },
  widen = { util.by_kind("show all remote branches (names only) · again: just yours", "ask the remote for every bookmark name again (no commits)"), function(s) s:widen() end },
  search = { "search branches (all remote ones too once shown)", function(s) s:search() end },
  clear = { "clear the search", function(s) s:clear_search() end },
  toggle = { "fold the section", function(s) s:toggle_section() end },
  output = { "go to the output log", function(s) if s.owin and api.nvim_win_is_valid(s.owin) then api.nvim_set_current_win(s.owin) end end },
  status = { "status view", function(s) screen.go("status", s.adapter) end },
  log = { "commit graph", function(s) screen.go("log", s.adapter) end },
  shelf = { util.shelf_name, function(s) screen.go("shelf", s.adapter) end },
  refresh = { "refresh", function(s) s.commit_cache = {}; s:refresh() end },
  close = { "close", function(s) s:close() end },
  help = { "this help", function(s) s:help() end },
}

Branches.help_groups = {
  { "Branches", { "checkout", "edit", "new", "rename", "delete", "track", "diff", "pick_from", "copy" } },
  { "Remotes", { "push", "fetch_one", "fetch", "output" } },
  { "View", { "search", "clear", "toggle", "widen", "undo", "status", "log", "shelf", "refresh", "close", "help" } },
}

--- Open the branches view. opts: { adapter? }
function M.open(opts)
  opts = opts or {}
  local a = opts.adapter or require("rift")._detect(opts)
  if not a then
    return
  end
  local s = screen.new(Branches, a)
  s:create_layout()
  s.unsubscribe = output.subscribe(function(root, what)
    if root == a.root and s:valid() then
      if what == "tick" then
        s:render_output()
      else
        s:on_cursor()
      end
    end
  end)
  s:render()
  s:refresh()
  return s
end

M.Branches = Branches

return M
