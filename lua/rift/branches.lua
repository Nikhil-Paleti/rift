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
local drawer = require("rift.drawer")
local remote = require("rift.remote")

local M = {}

local Branches = setmetatable({}, { __index = screen.Screen })
-- The list across the top, the commits and the output log under it.
Branches.horizontal = true
-- Line numbers, so a count (7j) jumps to a row.
Branches.numbers = true
Branches.__index = Branches
Branches.kind = "branches"
Branches.title = "branches"

local PAGE = require("rift.branches.render").PAGE -- rows a section shows before its "Show more" row
local MORE = 500 -- rows each "Show more" adds

local function after()
  ops.refresh_all()
end

-- Data (rift.branches.data), search and rendering (rift.branches.render) ---------------

local data = require("rift.branches.data")
local git_all_remotes = data.git_all_remotes

for _, part in ipairs({ data.methods, require("rift.branches.render").methods }) do
  for name, fn in pairs(part) do
    Branches[name] = fn
  end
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
  util.fail(what, res)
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
  -- A finished action can change the list; the drawer redraws itself.
  local stop_output = output.subscribe(function(root, what)
    if root == a.root and s:valid() and what ~= "tick" then
      s:on_cursor()
    end
  end)
  local stop_drawer = drawer.attach({
    root = a.root,
    visible = function()
      return s:valid() and s.owin ~= nil and api.nvim_win_is_valid(s.owin)
    end,
    draw = function()
      s:render_output()
    end,
  })
  s.unsubscribe = function()
    stop_output()
    stop_drawer()
  end
  s:render()
  s:refresh()
  return s
end

M.Branches = Branches

return M
