-- Rewriting the branch from the commit graph: reword, squash into the parent,
-- drop, rebase onto another ref, set a bookmark / branch, split (jj), and the
-- reorder plan that applies many of these in one step.
--
-- git runs each of these as one `git rebase --interactive` with a todo rift
-- writes itself, so the branch reflog gets a single entry and `u` undoes it.
-- jj uses its own commands; a plan's several operations undo together.
local util = require("rift.util")
local ops = require("rift.ops")

local M = {}

local function fail(what, res)
  util.warn(what .. ": " .. util.first_line(res.stderr ~= "" and res.stderr or res.stdout):gsub("^error: ", ""):gsub("^Error: ", ""):gsub("^fatal: ", ""))
end

local function busy(a)
  local st = ops.state(a)
  if st and a.kind == "git" then
    util.warn("a rebase is in progress: finish it with C or abort it with A first")
    return true
  end
  return false
end

local function tmpfile(lines)
  local path = vim.fn.tempname() .. "-rift"
  vim.fn.writefile(lines, path)
  return path
end

-- git ---------------------------------------------------------------------------

--- Commits from `base` (exclusive; nil = the root) to HEAD, oldest first,
--- with their parents. nil when there's a merge in the way.
local function git_line(a, base)
  local res = a:run({ "rev-list", "--reverse", "--topo-order", "--parents", base and (base .. "..HEAD") or "HEAD" })
  if res.code ~= 0 then
    return nil, util.first_line(res.stderr)
  end
  local list = {}
  for _, l in ipairs(util.lines(res.stdout)) do
    local ids = vim.split(l, " ", { trimempty = true })
    if #ids > 2 then
      return nil, "there's a merge on the branch: rift only rewrites a straight line of commits"
    end
    list[#list + 1] = { id = ids[1], parent = ids[2] }
  end
  return list
end

local function git_subject(a, id)
  local res = a:run({ "log", "-1", "--format=%h %s", id })
  return vim.trim(res.stdout)
end

--- Run an interactive rebase from `base` with our own todo (oldest first).
--- With opts.edit, stopping at an `edit` line is fine: it returns "stopped".
local function git_rebase(a, base, todo, what, opts)
  local file = tmpfile(todo)
  local args = { "rebase", "--interactive", "--autostash" }
  vim.list_extend(args, opts and opts.args or {})
  args[#args + 1] = base or "--root"
  local res = a:run(args, {
    env = { GIT_SEQUENCE_EDITOR = "cp " .. vim.fn.shellescape(file), GIT_EDITOR = "true" },
  })
  vim.fn.delete(file)
  local st = ops.state(a)
  if st and st.editing and opts and opts.edit then
    local t = st.target or {}
    util.notify(("%s stopped at %s %s to edit: change files, then C amends and carries on, A aborts"):format(what, t.short or "", t.subject or ""))
    return "stopped"
  end
  if st then
    if st.conflicts and st.conflicts > 0 then
      util.warn(("%s stopped on %d conflicted %s: resolve and stage, then C; A aborts"):format(what, st.conflicts, st.conflicts == 1 and "file" or "files"))
    else
      fail(what .. " stopped", res)
    end
    return false
  end
  if res.code ~= 0 then
    fail("couldn't " .. what, res)
    return false
  end
  return true
end

--- The base and line of commits a git rewrite of `oldest` needs.
local function git_scope(a, oldest)
  local parent = a:parent(oldest)
  local list, err = git_line(a, parent)
  if not list then
    return util.warn(err)
  end
  if #list == 0 or list[1].id ~= oldest then
    return util.warn("that commit isn't on your branch")
  end
  return parent, list
end

local function todo_of(a, list, verbs, after)
  local todo = {}
  for _, c in ipairs(list) do
    local verb = verbs[c.id] or "pick"
    todo[#todo + 1] = verb .. " " .. c.id
    if after and after[c.id] then
      todo[#todo + 1] = after[c.id]
    end
  end
  return todo
end

-- Reword ------------------------------------------------------------------------

--- Open the message editor for commit `c` and reword it on save.
function M.reword(a, c, win)
  util.spawn(function()
    if busy(a) then
      return
    end
    if a.kind == "jj" and c.immutable then
      return util.warn(c.short .. " is immutable (it's on trunk)")
    end
    local msg = a:message(c.id) or ""
    local editor = require("rift.editor")
    editor.message({
      adapter = a,
      title = (a.kind == "jj" and "describe " or "reword ") .. c.short,
      verb = a.kind == "jj" and "save" or "reword",
      initial = vim.split(msg, "\n", { plain = true }),
      comments = {
        "",
        (a.kind == "jj" and "JJ:" or "#") .. (" Change the message of %s. :w or <C-s> saves, q cancels."):format(c.short),
        (a.kind == "jj" and "JJ:" or "#") .. (a.kind == "jj" and " Its descendants are rebased automatically." or " Commits above it are rebased; nothing else changes."),
      },
      draft_key = a.root .. ":reword:" .. c.id,
      allow_empty = a.kind == "jj",
      win = win,
      submit = function(text)
        if a.kind == "jj" then
          local res = a:run({ "describe", "-r", c.id, "-m", text }, true)
          if res.code ~= 0 then
            fail("couldn't describe " .. c.short, res)
            return false
          end
          return true, "described " .. c.short
        end
        if c.head then
          local res = a:run({ "commit", "--amend", "--only", "--cleanup=whitespace", "-F", "-" }, { stdin = text .. "\n", env = { GIT_EDITOR = "true" } })
          if res.code ~= 0 then
            fail("couldn't reword " .. c.short, res)
            return false
          end
          return true, "reworded " .. c.short
        end
        local base, list = git_scope(a, c.id)
        if not list then
          return false
        end
        local file = tmpfile(vim.split(text, "\n", { plain = true }))
        local exec = "exec git commit --amend --only --no-verify --allow-empty --cleanup=whitespace -F " .. vim.fn.shellescape(file)
        local ok = git_rebase(a, base, todo_of(a, list, {}, { [c.id] = exec }), "reword")
        vim.fn.delete(file)
        return ok, ok and ("reworded " .. c.short) or nil
      end,
    })
  end)
end

-- Squash into the parent ------------------------------------------------------------

function M.squash(a, c)
  util.spawn(function()
    if busy(a) then
      return
    end
    if a.kind == "jj" then
      if c.immutable then
        return util.warn(c.short .. " is immutable (it's on trunk)")
      end
      local p = c.parents and c.parents[1]
      local pinfo = p and a:run({ "log", "--no-graph", "-r", p, "-T", 'if(immutable, "1", "") ++ change_id.shortest(8)' })
      if pinfo and vim.trim(pinfo.stdout):sub(1, 1) == "1" then
        return util.warn("the parent of " .. c.short .. " is immutable (it's on trunk)")
      end
      local res = a:run({ "squash", "-r", c.id, "--use-destination-message" }, true)
      if res.code ~= 0 then
        return fail("couldn't squash " .. c.short, res)
      end
      util.notify(("squashed %s into its parent"):format(c.short))
      return ops.refresh_all()
    end
    if c.base then
      return util.warn(c.short .. " is the merge base: squash the commits above it")
    end
    local parent = c.parents and c.parents[1]
    if not parent then
      return util.warn(c.short .. " is the first commit: there's nothing to squash it into")
    end
    local mb = a:branch_base()
    if mb and parent == mb then
      return util.warn(("the parent of %s is on trunk: rift won't rewrite it"):format(c.short))
    end
    local base, list = git_scope(a, parent)
    if not list then
      return
    end
    if git_rebase(a, base, todo_of(a, list, { [c.id] = "fixup" }), "squash") then
      util.notify(("squashed %s into %s, keeping %s's message · u undoes it"):format(c.short, a:short(parent), a:short(parent)))
    end
    ops.refresh_all()
  end)
end

-- Drop / abandon ------------------------------------------------------------------

function M.drop(a, c)
  util.spawn(function()
    if busy(a) then
      return
    end
    if a.kind == "jj" then
      if c.immutable then
        return util.warn(c.short .. " is immutable (it's on trunk)")
      end
      if not ops.confirm(("Abandon %s %s? Its changes go; u undoes it."):format(c.short, c.subject or "")) then
        return
      end
      local res = a:run({ "abandon", c.id }, true)
      if res.code ~= 0 then
        return fail("couldn't abandon " .. c.short, res)
      end
      util.notify("abandoned " .. c.short)
      return ops.refresh_all()
    end
    if c.base then
      return util.warn(c.short .. " is the merge base, on trunk: rift won't drop it")
    end
    if not ops.confirm(("Drop %s %s from the branch? u undoes it."):format(c.short, c.subject or "")) then
      return
    end
    if c.head and not (c.parents and c.parents[1]) then
      return util.warn("that's the only commit")
    end
    local base, list = git_scope(a, c.id)
    if not list then
      return
    end
    if git_rebase(a, base, todo_of(a, list, { [c.id] = "drop" }), "drop") then
      util.notify(("dropped %s · u undoes it"):format(c.short))
    end
    ops.refresh_all()
  end)
end

-- Rebase onto ----------------------------------------------------------------------

local function pick_ref(a, title, on_choice)
  util.spawn(function()
    local refs = a:refs()
    local trunk = a:trunk()
    -- Trunk first, then local branches, remote ones, tags; otherwise as listed.
    local rank = { ["local"] = 1, bookmark = 1, remote = 2, tag = 3 }
    for i, r in ipairs(refs) do
      r._order = (r.name == trunk and 0 or (rank[r.kind] or 2)) * 1e6 + i
    end
    table.sort(refs, function(x, y)
      return x._order < y._order
    end)
    local items = {}
    for _, r in ipairs(refs) do
      items[#items + 1] = {
        chunks = {
          { r.name, r.kind == "remote" and "RiftTagRemote" or r.kind == "tag" and "RiftTagTag" or "RiftTag" },
          { r.name == trunk and "  trunk  " or "  ", "RiftDim" },
          { r.subject or "", "RiftFile" },
        },
        ref = r,
        preview_cmd = a:show_cmd(r.id),
      }
    end
    require("rift.picker").select(items, { title = title }, function(item)
      on_choice(item.ref)
    end)
  end)
end

function M.rebase(a, c)
  if a.kind == "git" and ops.state(a) then
    return util.warn("a rebase is in progress: finish it with C or abort it with A first")
  end
  local what = a.kind == "jj" and (c.short .. " and what's above it") or (c.base and "this branch" or (c.short .. " and the commits above it"))
  pick_ref(a, "Rift: rebase " .. what .. " onto", function(ref)
    util.spawn(function()
      local res
      if a.kind == "jj" then
        if c.immutable then
          return util.warn(c.short .. " is immutable (it's on trunk)")
        end
        res = a:run({ "rebase", "-s", c.id, "-d", ref.name }, true)
      else
        local upstream = c.base and c.id or (c.parents and c.parents[1])
        if not upstream then
          return util.warn("can't rebase the first commit")
        end
        res = a:run({ "rebase", "--autostash", "--onto", ref.name, upstream }, { env = { GIT_EDITOR = "true" } })
        local st = ops.state(a)
        if st and st.conflicts > 0 then
          util.warn(("the rebase stopped on %d conflicted %s: resolve and stage, then C; A aborts"):format(st.conflicts, st.conflicts == 1 and "file" or "files"))
          return ops.refresh_all()
        end
      end
      if res.code ~= 0 then
        fail("couldn't rebase onto " .. ref.name, res)
      else
        util.notify(("rebased %s onto %s · u undoes it"):format(what, ref.name))
      end
      ops.refresh_all()
    end)
  end)
end

-- Cherry-pick ----------------------------------------------------------------------

local function jj_op(a)
  return util.lines(a:run({ "op", "log", "-n", "1", "--no-graph", "-T", 'id ++ "\\n"' }).stdout)[1]
end

--- Copy commit `cs` (one commit, or a list newest first as the graph draws
--- them) onto where you are, oldest first. git: one rebase todo of `pick`
--- lines onto HEAD, so conflicts stop like any rift rebase (resolve and stage,
--- C finishes, A aborts) and u undoes all of it from the branch reflog.
--- jj: `jj duplicate <rev> -B @` for each, so the copies stack up under your
--- working copy, on top of your stack, the way git's land on HEAD; u undoes
--- them together.
function M.cherry_pick(a, cs)
  if cs.id then
    cs = { cs }
  end
  local list = {}
  for i = #cs, 1, -1 do
    list[#list + 1] = cs[i]
  end
  local what = #list == 1 and list[1].short or (#list .. " commits")
  util.spawn(function()
    if busy(a) then
      return
    end
    if a.kind == "jj" then
      local revs = {}
      for _, c in ipairs(list) do
        if c.wc then
          return util.warn(c.short .. " is @, your working copy: pick a commit from another branch")
        end
        revs[#revs + 1] = c.id
      end
      local mine = a:run({ "log", "--no-graph", "-r", ("(%s) & ::@"):format(table.concat(revs, " | ")), "-T", 'change_id.shortest(8) ++ "\\n"' })
      local below = util.lines(mine.stdout)[1]
      if below then
        return util.warn(below .. " is already below @: W or / shows changes from other branches")
      end
      local before = jj_op(a)
      for _, c in ipairs(list) do
        local res = a:run({ "duplicate", c.id, "--insert-before", "@" }, true)
        if res.code ~= 0 then
          fail("couldn't cherry-pick " .. c.short, res)
          break
        end
      end
      local after = jj_op(a)
      if #list > 1 and after ~= before then
        ops.groups[a.root] = { before = before, after = after, what = "the cherry-pick of " .. what }
      end
      local conflicted = a:run({ "log", "--no-graph", "-r", ("(@ | ancestors(@-, %d)) & conflicts()"):format(#list), "-T", '"x"' })
      if vim.trim(conflicted.stdout) ~= "" then
        util.warn(("picked %s under @ with conflicts: X on the conflicted change resolves them, u undoes the pick"):format(what))
      elseif after ~= before then
        util.notify(("picked %s under @ · u undoes it"):format(what))
      end
      return ops.refresh_all()
    end
    local todo = {}
    for _, c in ipairs(list) do
      if c.merge then
        return util.warn(c.short .. " is a merge: rift only cherry-picks plain commits")
      end
      if a:run({ "merge-base", "--is-ancestor", c.id, "HEAD" }).code == 0 then
        return util.warn(c.short .. " is already on your branch: W or / shows commits from other branches")
      end
      todo[#todo + 1] = "pick " .. c.id
    end
    local before = vim.trim(a:run({ "rev-parse", "HEAD" }).stdout)
    if git_rebase(a, "HEAD", todo, "cherry-pick", { args = { "--empty=drop" } }) then
      local n = tonumber(vim.trim(a:run({ "rev-list", "--count", before .. "..HEAD" }).stdout)) or 0
      if n == 0 then
        util.notify(("%s %s already applied here: nothing to pick"):format(what, #list == 1 and "is" or "are"))
      elseif n < #list then
        util.notify(("picked %d of %s onto %s (the rest were already applied) · u undoes it"):format(n, what, a:current_name() or "HEAD"))
      else
        util.notify(("picked %s onto %s · u undoes it"):format(what, a:current_name() or "HEAD"))
      end
    end
    ops.refresh_all()
  end)
end

-- Bookmark / branch ----------------------------------------------------------------

--- b in the graph. The prompt starts with the commit's own bookmark; when it has none,
--- with the nearest one below it (off trunk), so Enter moves that bookmark up onto it.
function M.bookmark(a, c)
  local default = c.bookmarks and vim.split(c.bookmarks, " ", { trimempty = true })[1] or nil
  if not default and not c.immutable and a.nearest_bookmark then
    return util.spawn(function()
      M.set_bookmark(a, c, a:nearest_bookmark(c.id))
    end)
  end
  M.set_bookmark(a, c, default)
end

--- Ask for a bookmark / branch name (starting with `default`) and set it at `c`.
function M.set_bookmark(a, c, default)
  local prompt = a.kind == "jj" and ("Set bookmark at " .. c.short .. ": ") or ("New branch at " .. c.short .. ": ")
  vim.ui.input({ prompt = prompt, default = default }, function(name)
    name = name and vim.trim(name) or ""
    if name == "" then
      return
    end
    util.spawn(function()
      local res
      if a.kind == "jj" then
        res = a:run({ "bookmark", "set", name, "-r", c.id, "--allow-backwards" }, true)
      else
        local exists = a:run({ "show-ref", "--verify", "--quiet", "refs/heads/" .. name }).code == 0
        if exists then
          if a:current_name() == name then
            return util.warn(name .. " is checked out: rift won't move it under you")
          end
          if not ops.confirm(("Move branch %s to %s?"):format(name, c.short)) then
            return
          end
          res = a:run({ "branch", "--force", name, c.id })
        else
          res = a:run({ "branch", name, c.id })
        end
      end
      if res.code ~= 0 then
        return fail("couldn't set " .. name, res)
      end
      util.notify(("%s is at %s"):format(name, c.short))
      ops.refresh_all()
    end)
  end)
end

-- Split (jj) --------------------------------------------------------------------------

--- jj: make the commit @ and open the status view, where S splits a selection.
function M.split(a, c)
  if a.kind ~= "jj" then
    return util.notify("git: e edits the commit; reset it in the status view and commit the pieces")
  end
  if c.immutable then
    return util.warn(c.short .. " is immutable (it's on trunk)")
  end
  util.spawn(function()
    if not c.wc and not ops.edit_now(a, c) then
      return
    end
    require("rift").status({ adapter = a })
    util.notify("select lines in the diff and press S to split them into a new change before " .. c.short)
  end)
end

--- p in the graph: copy another commit (a hash, a bookmark, any jj revset) in right
--- after `target`, from anyone or any branch; what was above `target` moves on top of
--- the copy. A full hash you don't have yet is fetched from a remote first. git:
--- cherry-picks onto HEAD only.
function M.pick_into(a, target)
  if a.kind == "jj" and target.immutable then
    -- Inserting after a trunk commit would rebase every branch built on it.
    return util.warn(target.short .. " is immutable (it's on trunk): p on one of your changes, or n starts a new change on it")
  end
  local full = "^" .. string.rep("%x", 40) .. "$"
  local prompt = a.kind == "jj" and ("Pick in after %s (hash, bookmark or revset): "):format(target.short)
    or "Cherry-pick onto HEAD (hash or branch): "
  vim.ui.input({ prompt = prompt }, function(text)
    text = vim.trim(text or "")
    if text == "" then
      return
    end
    util.spawn(function()
      if busy(a) then
        return
      end
      local remote = require("rift.remote")
      local tag
      local function cleanup()
        if tag then
          remote.drop_tag(a, tag)
        end
      end
      if a.kind ~= "jj" then
        if vim.trim(a:run({ "rev-parse", "HEAD" }).stdout) ~= target.id then
          return util.notify("git cherry-picks onto HEAD: p on the HEAD commit (or check out " .. target.short .. " first)")
        end
        local id = vim.trim(a:run({ "rev-parse", "--verify", "--quiet", text .. "^{commit}" }).stdout)
        if id == "" and text:match(full) then
          local err
          tag, err = remote.fetch_commit(a, text)
          if not tag then
            return util.warn(err)
          end
          id = text
        end
        if id == "" then
          return util.warn(text .. " isn't a commit here (a full hash gets fetched)")
        end
        -- A branch brings its commits that HEAD (and trunk) don't have, oldest first.
        local is_branch = a:run({ "show-ref", "--verify", "--quiet", "refs/heads/" .. text }).code == 0
          or a:run({ "show-ref", "--verify", "--quiet", "refs/remotes/" .. text }).code == 0
        if is_branch then
          local args = { "rev-list", "--no-merges", text, "^HEAD" }
          for _, t in ipairs({ "origin/HEAD", "origin/main", "origin/master" }) do
            if a:run({ "rev-parse", "--verify", "--quiet", t }).code == 0 then
              args[#args + 1] = "^" .. t
              break
            end
          end
          local cs = {}
          for _, c in ipairs(util.lines(a:run(args).stdout)) do
            cs[#cs + 1] = { id = c, short = c:sub(1, 8) }
          end
          if #cs == 0 then
            return util.notify(text .. " has no commits HEAD doesn't have")
          end
          return M.cherry_pick(a, cs)
        end
        -- cherry_pick refuses merges; say so instead of a failed rebase.
        local parents = vim.split(vim.trim(a:run({ "rev-list", "--parents", "-n", "1", id }).stdout), " ")
        M.cherry_pick(a, { id = id, short = id:sub(1, 8), merge = #parents > 2 })
        return cleanup()
      end
      -- A bookmark (feature, or feature@origin) brings its whole branch: every commit on
      -- it that isn't on trunk or already below the target, in order. Anything else (a
      -- hash, a revset) is taken as it is.
      local rev = text
      local name, rem = text:match("^(.+)@([^@]+)$")
      local bm = rem and ('remote_bookmarks(exact:"%s", exact:"%s")'):format(name, rem) or ('bookmarks(exact:"%s")'):format(text)
      local is_bm = a:run({ "log", "--no-graph", "-r", bm, "-T", '"x"' })
      if is_bm.code == 0 and vim.trim(is_bm.stdout) ~= "" then
        -- trunk() is main@origin; a repo without a remote also has just a local main.
        -- Commits already after the target stay put: picking them again would copy them.
        rev = ('::%s ~ ::(trunk() | bookmarks(exact:"main") | bookmarks(exact:"master") | bookmarks(exact:"trunk") | %s) ~ %s::'):format(bm, target.id, target.id)
      end
      local function ids()
        local res = a:run({ "log", "--no-graph", "-r", rev, "-T", 'commit_id ++ "\n"' })
        return res.code == 0 and util.lines(res.stdout) or nil
      end
      local list = ids()
      if not list and text:match(full) then
        local err
        tag, err = remote.fetch_commit(a, text)
        if not tag then
          return util.warn(err)
        end
        list = ids()
      end
      if list and #list == 0 and rev ~= text then
        return util.notify(text .. " has no commits that aren't on trunk or already in " .. target.short .. "'s branch")
      end
      if not list or #list == 0 then
        cleanup()
        return util.warn(text .. " isn't a commit here (a full 40-character hash gets fetched from the remote)")
      end
      -- Conflicts the pick makes, anywhere from the target up (the copies and every change
      -- rebased onto them), not ones that were there before.
      local function conflicted()
        local out = a:run({ "log", "--no-graph", "-r", ("%s:: & conflicts()"):format(target.id), "-T", 'change_id ++ "\\n"' })
        local set = {}
        for _, id in ipairs(util.lines(out.stdout)) do
          set[id] = true
        end
        return set
      end
      local had = conflicted()
      local res = a:run({ "duplicate", rev, "--insert-after", target.id }, true)
      cleanup()
      if res.code ~= 0 then
        fail("couldn't pick " .. text, res)
        return ops.refresh_all()
      end
      local what = #list == 1 and list[1]:sub(1, 8) or (#list .. " commits")
      local new_conflicts = 0
      for id in pairs(conflicted()) do
        new_conflicts = new_conflicts + (had[id] and 0 or 1)
      end
      if new_conflicts > 0 then
        util.warn(("picked %s in after %s, with conflicts: X on it resolves them, u undoes the pick"):format(what, target.short))
      else
        util.notify(("picked %s in after %s · u undoes it"):format(what, target.short))
      end
      ops.refresh_all()
    end)
  end)
end

-- Plans -------------------------------------------------------------------------------

M._git_line = git_line
M._git_rebase = git_rebase

return M
