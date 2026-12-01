-- The branches view (3): local and remote branches (bookmarks in jj) with how
-- far each is ahead of or behind its remote, and the output of every push,
-- fetch and pull on the right.
local api = vim.api
local util = require("rift.util")
local ops = require("rift.ops")
local screen = require("rift.screen")
local output = require("rift.output")
local remote = require("rift.remote")

local M = {}

local Branches = setmetatable({}, { __index = screen.Screen })
Branches.__index = Branches
Branches.kind = "branches"
Branches.title = "branches"

local SEP, REC = "\31", "\30"
local REMOTE_CAP = 100

local function after()
  ops.refresh_all()
end

-- Data ---------------------------------------------------------------------------------

local function parse_track(t)
  t = t or ""
  return tonumber(t:match("ahead (%d+)")) or 0, tonumber(t:match("behind (%d+)")) or 0, t == "gone"
end

local function load_git(self)
  local a = self.adapter
  local remotes = remote.remotes(a)
  local fmt = table.concat({
    "%(refname)",
    "%(refname:short)",
    "%(objectname)",
    "%(objectname:short)",
    "%(HEAD)",
    "%(upstream:short)",
    "%(upstream:track,nobracket)",
    "%(committerdate:relative)",
    "%(subject)",
  }, "%1f") .. "%1e"
  local res = a:run({ "for-each-ref", "--sort=-committerdate", "--format=" .. fmt, "refs/heads", "refs/remotes", "refs/tags" })
  if res.code ~= 0 then
    error(util.first_line(res.stderr))
  end
  local locals, tags, by_remote = {}, {}, {}
  for _, r in ipairs(remotes) do
    by_remote[r] = {}
  end
  for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
    local full, name, id, short, head, up, track, date, subject = unpack(vim.split(rec, SEP, { plain = true }))
    if full and full ~= "" and not full:match("^refs/remotes/[^/]+/HEAD$") then
      local row = { full = full, name = name, id = id, short = short, date = util.short_ago(date), subject = subject }
      if full:match("^refs/heads/") then
        row.kind, row.head = "local", head == "*"
        if up and up ~= "" then
          row.upstream = up
          row.ahead, row.behind, row.gone = parse_track(track)
        end
        locals[#locals + 1] = row
      elseif full:match("^refs/tags/") then
        row.kind = "tag"
        tags[#tags + 1] = row
      else
        row.kind = "remote"
        for _, r in ipairs(remotes) do
          if vim.startswith(full, "refs/remotes/" .. r .. "/") then
            row.remote, row.branch = r, full:sub(#("refs/remotes/" .. r .. "/") + 1)
            table.insert(by_remote[r], row)
            break
          end
        end
      end
    end
  end
  -- The checked-out branch first.
  table.sort(locals, function(x, y)
    if x.head ~= y.head then
      return x.head
    end
    return false
  end)
  local tracked = {}
  for _, l in ipairs(locals) do
    if l.upstream then
      tracked[l.upstream] = l.name
    end
  end
  local groups = {}
  for _, r in ipairs(remotes) do
    for _, row in ipairs(by_remote[r]) do
      row.local_name = tracked[row.name]
    end
    groups[#groups + 1] = { name = r, refs = by_remote[r] }
  end
  self.data = { locals = locals, remotes = groups, tags = tags }
end

local function load_jj(self)
  local a = self.adapter
  local t = table.concat({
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
  }, ' ++ "\\x1f" ++ ') .. ' ++ "\\x1e"'
  local res = a:run({ "bookmark", "list", "--all-remotes", "-T", t })
  if res.code ~= 0 then
    error(util.first_line(res.stderr))
  end
  local here = {}
  for _, n in ipairs(remote.jj_here(a)) do
    here[n] = true
  end
  local locals, by_remote, order = {}, {}, {}
  local by_name = {}
  for rec in res.stdout:gmatch("([^" .. REC .. "]+)") do
    rec = rec:gsub("^\n+", "")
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
  table.sort(order, function(x, y)
    return (x == "origin" and 0 or 1) < (y == "origin" and 0 or 1) or ((x == "origin") == (y == "origin") and x < y)
  end)
  for _, rem in ipairs(order) do
    for _, r in ipairs(by_remote[rem]) do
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
    end
  end
  table.sort(locals, function(x, y)
    if x.head ~= y.head then
      return x.head
    end
    return x.name < y.name
  end)
  local groups = {}
  for _, rem in ipairs(order) do
    groups[#groups + 1] = { name = rem, refs = by_remote[rem] }
  end
  self.data = { locals = locals, remotes = groups, tags = {} }
end

function Branches:load()
  self.commit_cache = {}
  if self.adapter.kind == "jj" then
    load_jj(self)
  else
    load_git(self)
  end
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
  local out = {}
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

function Branches:row(b, r)
  local a = self.adapter
  local chunks = { r.head and { "▎", "RiftAccent" } or { " " } }
  local icon = r.kind == "local" and "⎇" or r.kind == "tag" and "◆" or "⇡"
  vim.list_extend(chunks, { { icon .. " ", "RiftKey" }, { r.name, r.head and "RiftStrong" or "RiftRev" }, { "  " } })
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
    if a.kind == "jj" then
      chunks[#chunks + 1] = { r.tracked and "tracked" or "not tracked", "RiftDim" }
    elseif r.local_name then
      chunks[#chunks + 1] = { "← " .. r.local_name, "RiftDim" }
    end
  end
  b:add(chunks, { kind = "ref", id = r.kind .. ":" .. r.full, ref = r }, { right = self:fit(chunks, right_of(r)) })
end

function Branches:section(b, key, title, count, extra)
  local open = not self.collapsed[key]
  local chunks = { { " " }, { open and "▾" or "▸", "RiftChevron" }, { " " }, { title, "RiftHelpSection" } }
  if extra then
    chunks[#chunks + 1] = { " " .. extra, "RiftDim" }
  end
  chunks[#chunks + 1] = { " " .. count, "RiftDim" }
  b:add(chunks, { kind = "section", section = key, id = "section:" .. key })
  return open
end

function Branches:render_list(b)
  local d = self.data
  local a = self.adapter
  if self:section(b, "local", a.kind == "jj" and "Bookmarks" or "Local", #d.locals) then
    for _, r in ipairs(d.locals) do
      self:row(b, r)
    end
    if #d.locals == 0 then
      b:add({ { "   " }, { a.kind == "jj" and "no bookmarks yet · n makes one at @" or "no branches", "RiftDim" } })
    end
  end
  for _, g in ipairs(d.remotes) do
    b:blank()
    local key = "remote:" .. g.name
    if self:section(b, key, "Remote", #g.refs, g.name) then
      local shown = 0
      for _, r in ipairs(g.refs) do
        if not self.all and shown >= REMOTE_CAP then
          b:add({ { "   " }, { ("… %d older · W shows all"):format(#g.refs - shown), "RiftDim" } })
          break
        end
        self:row(b, r)
        shown = shown + 1
      end
    end
  end
  if #d.tags > 0 then
    b:blank()
    if self.collapsed.tags == nil then
      self.collapsed.tags = true
    end
    if self:section(b, "tags", "Tags", #d.tags) then
      for _, r in ipairs(d.tags) do
        self:row(b, r)
      end
    end
  end
end

function Branches:winbar_keys()
  if self.adapter.kind == "jj" then
    return { { "⏎", "new on it" }, { "n", "new" }, { "t", "track" }, { "P", "push" }, { "F", "fetch" }, { "?", "keys" } }
  end
  return { { "⏎", "checkout" }, { "n", "new" }, { "D", "delete" }, { "P", "push" }, { "F", "fetch" }, { "?", "keys" } }
end

-- The right pane: the selected branch's latest commits, then the output log.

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
  if not r.id then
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
  local it = self:item_at()
  local r = it and it.kind == "ref" and it.ref or nil
  local gen = self.gen
  util.spawn(function()
    local commits = r and self:commits_of(r) or {}
    if gen ~= self.gen or not self:valid() then
      return
    end
    local lines, marks, map = {}, {}, {}
    if r then
      side_line(lines, marks, { { " " }, { r.name, "RiftStrong" } })
      for _, c in ipairs(commits) do
        side_line(lines, marks, { { "   " }, { c.short, "RiftHash" }, { " " }, { c.subject ~= "" and c.subject or "(no description)", c.subject ~= "" and "RiftFile" or "RiftDim" } })
      end
      lines[#lines + 1] = ""
    end
    side_line(lines, marks, { { " " }, { "Output", "RiftHelpSection" } })
    local list = output.list(self.adapter.root)
    if #list == 0 then
      side_line(lines, marks, { { "   " }, { "push, fetch and pull results land here", "RiftDim" } })
    end
    for i = #list, 1, -1 do
      local e = list[i]
      local mark = e.running and { output.spinner(), "RiftAccent" } or e.ok and { "✓", "RiftAdded" } or { "✗", "RiftRemoved" }
      local chunks = { { " " }, { e.time, "RiftDim" }, { " " }, mark, { " " }, { e.label, "RiftFile" } }
      if e.note then
        chunks[#chunks + 1] = { " · " .. e.note, "RiftDim" }
      elseif e.running then
        chunks[#chunks + 1] = { " · running", "RiftDim" }
      end
      side_line(lines, marks, chunks)
      map[#lines] = e
    end
    self.side_map = map
    self:set_side(lines, marks)
    local running = output.running(self.adapter.root)
    self:side_winbar("%#RiftWinbarRev# output %#RiftWinbarSep#│ %#RiftWinbarPath#" .. (running and (output.spinner() .. " " .. util.sl_escape(running.label)) or "") .. "%=%#RiftKey#⏎%#RiftDim# full output ")
  end)
end

function Branches:side_keys()
  local keys = screen.Screen.side_keys(self)
  keys["<CR>"] = function()
    local e = self.side_map and self.side_map[api.nvim_win_get_cursor(self.swin)[1]]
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
  end
  local r = self:selected()
  if not r then
    return
  end
  local a = self.adapter
  util.spawn(function()
    if a.kind == "jj" then
      if not r.id then
        return util.warn(r.name .. " is conflicted: resolve it with jj bookmark set first")
      end
      local res = a:run({ "new", r.id }, true)
      if res.code ~= 0 then
        return fail("couldn't start a change on " .. r.name, res)
      end
      util.notify("started a new change on top of " .. r.name)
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
  if not (r and r.id) then
    return
  end
  util.spawn(function()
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
        local items = {}
        for _, g in ipairs(self.data.remotes) do
          for _, x in ipairs(g.refs) do
            local item = { chunks = { { "⇡ ", "RiftKey" }, { x.name, "RiftRev" } }, ref = x }
            table.insert(items, x.branch == r.name and 1 or #items + 1, item)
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

function Branches:diff()
  local r = self:selected()
  if not r then
    return
  end
  local left = r.kind == "local" and r.name or r.full
  if self.adapter.kind == "jj" then
    left = r.id
  end
  require("rift").open({ kind = "range", left = left, merge_base = require("rift.config").options.merge_base }, { adapter = self.adapter })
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
  checkout = { "checkout (git) · new change on it (jj) · fold a section", function(s) s:checkout() end },
  edit = { "edit it: jj edit (git: checkout)", function(s) s:edit() end },
  new = { "new branch from this one (git) · new bookmark at @ (jj)", function(s) s:new_branch() end },
  rename = { "rename", function(s) s:rename() end },
  delete = { "delete (asks first)", function(s) s:delete() end },
  track = { "track a remote branch · stop tracking", function(s) s:track() end },
  push = { "push menu: push, force with lease, push as…", function(s) s:push() end },
  fetch = { "fetch and pull menu", function(s) remote.fetch_menu(s.adapter) end },
  diff = { "diff your work against this branch", function(s) s:diff() end },
  copy = { "copy the name", function(s) s:copy() end },
  undo = { "undo the last operation (jj) · branch reflog (git)", function(s) ops.undo(s.adapter) end },
  widen = { "show every remote branch", function(s) s.all = not s.all; s:render() end },
  toggle = { "fold the section", function(s) s:toggle_section() end },
  output = { "go to the output log", function(s) if api.nvim_win_is_valid(s.swin) then api.nvim_set_current_win(s.swin) end end },
  status = { "status view", function(s) screen.go("status", s.adapter) end },
  log = { "commit graph", function(s) screen.go("log", s.adapter) end },
  shelf = { "stash (git) · op log (jj)", function(s) screen.go("shelf", s.adapter) end },
  refresh = { "refresh", function(s) s.commit_cache = {}; s:refresh() end },
  close = { "close", function(s) s:close() end },
  help = { "this help", function(s) s:help() end },
}

Branches.help_groups = {
  { "Branches", { "checkout", "edit", "new", "rename", "delete", "track", "diff", "copy" } },
  { "Remotes", { "push", "fetch", "output" } },
  { "View", { "toggle", "widen", "undo", "status", "log", "shelf", "refresh", "close", "help" } },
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
  s.unsubscribe = output.subscribe(function(root)
    if root == a.root and s:valid() then
      s:on_cursor()
    end
  end)
  s:render()
  s:refresh()
  return s
end

M.Branches = Branches

return M
