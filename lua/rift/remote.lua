-- Push, fetch and pull, for git and jj. Every command runs in the background
-- through rift.output, so its result lands in the output log.
--
--   git  push to the upstream, force with lease (after a y/n), push to a new
--        remote branch, fetch, pull rebasing or fast-forward only
--   jj   jj git push for a bookmark (tracking it first when it's new on the
--        remote), every tracked bookmark, or this change with a generated
--        bookmark; jj git fetch. jj has no pull: fetch, then rebase in the log.
--
-- F fetches trunk and the branches you track, not the whole remote: a
-- monorepo's remote can have tens of thousands of branches, and fetching all
-- of them takes minutes. "Fetch everything" is a row under it, f in the
-- branches view fetches any other single branch, and "refresh names" lists
-- the remote's branches without their commits (rift.names).
local util = require("rift.util")
local output = require("rift.output")
local ops = require("rift.ops")

local M = {}

local SEP = "\31"

local function after()
  ops.refresh_all()
end

--- Remote names, origin first.
function M.remotes(a)
  local res
  if a.kind == "jj" then
    -- jj reads the remotes from git's config anyway; git answers without loading
    -- jj's repo, which costs in a big one.
    local dir = require("rift.names").git_dir(a)
    res = dir and util.system({ "git", "--git-dir", dir, "remote" }) or a:run({ "git", "remote", "list" })
  else
    res = a:run({ "remote" })
  end
  local out = {}
  for _, l in ipairs(util.lines(res.stdout)) do
    local name = l:match("^(%S+)")
    if name then
      table.insert(out, name == "origin" and 1 or #out + 1, name)
    end
  end
  return out
end

--- git's %(upstream:track,nobracket) ("ahead 2, behind 1", "gone") -> ahead, behind, gone.
local function parse_track(t)
  t = t or ""
  return tonumber(t:match("ahead (%d+)")) or 0, tonumber(t:match("behind (%d+)")) or 0, t == "gone"
end
M.parse_track = parse_track

--- A git branch with its upstream. name nil: the checked-out branch (nil when detached).
function M.git_branch(a, name)
  if not name then
    local res = a:run({ "symbolic-ref", "--quiet", "--short", "HEAD" })
    if res.code ~= 0 then
      return nil
    end
    name = vim.trim(res.stdout)
  end
  local fmt = table.concat({ "%(upstream:short)", "%(upstream:remotename)", "%(upstream:remoteref)", "%(upstream:track,nobracket)" }, "%1f")
  local res = a:run({ "for-each-ref", "--format=" .. fmt, "refs/heads/" .. name })
  local up, remote, rref, track = unpack(vim.split(vim.trim(res.stdout), SEP, { plain = true }))
  local b = { name = name }
  if up and up ~= "" then
    b.upstream, b.remote, b.dest = up, remote, (rref or ""):gsub("^refs/heads/", "")
    b.ahead, b.behind, b.gone = parse_track(track)
  end
  return b
end

local function run(a, label, args, kind, env)
  local res = output.run(a, label, args, { kind = kind, env = env })
  after()
  return res
end

--- Git settings for a fetch of a few named branches, passed in the
--- environment so they reach the git that jj runs too:
---   remote.<rem>.tagOpt=--no-tags  jj's fetch otherwise follows tags, and a
---     monorepo's remote lists every tag it has on every fetch (150k tags made
---     one bookmark's fetch take 8 to 29 s instead of 0.1 s)
---   maintenance.auto / gc.auto off  so a fetch never waits on a gc of the repo
--- Settings already in GIT_CONFIG_COUNT stay.
function M.fetch_env(rem)
  local n = tonumber(vim.env.GIT_CONFIG_COUNT or "") or 0
  local env = {}
  for _, kv in ipairs({ { "remote." .. rem .. ".tagOpt", "--no-tags" }, { "maintenance.auto", "false" }, { "gc.auto", "0" } }) do
    env["GIT_CONFIG_KEY_" .. n], env["GIT_CONFIG_VALUE_" .. n] = kv[1], kv[2]
    n = n + 1
  end
  env.GIT_CONFIG_COUNT = tostring(n)
  return env
end

-- git ----------------------------------------------------------------------------------

local function git_push(a, b, how)
  local remotes = M.remotes(a)
  if #remotes == 0 then
    return util.warn("no remote to push to: add one with git remote add")
  end
  local remote = b.remote or remotes[1]
  if how == "plain" then
    if b.upstream then
      return run(a, ("push %s %s"):format(remote, b.name), { "push", remote, b.name .. ":" .. b.dest }, "push")
    end
    return run(a, ("push %s %s"):format(remote, b.name), { "push", "--set-upstream", remote, b.name }, "push")
  elseif how == "force" then
    local dest = b.dest or b.name
    if not ops.confirm(("Force-push %s to %s/%s? It replaces the remote branch, but only if nobody pushed to it since your last fetch."):format(b.name, remote, dest)) then
      return
    end
    return run(a, ("push --force-with-lease %s %s"):format(remote, b.name), { "push", "--force-with-lease", remote, b.name .. ":" .. dest }, "push")
  end
end

local function git_menu(a, name, with_push)
  util.spawn(function()
    local b = M.git_branch(a, name)
    local current = M.git_branch(a)
    local sections = {}
    if with_push then
      if not b then
        util.notify("HEAD is detached: check out a branch to push it")
      else
        local rows = {}
        local remotes = M.remotes(a)
        local remote = b.remote or remotes[1] or "origin"
        if b.upstream then
          local note = b.gone and "· gone from the remote" or b.ahead > 0 and ("· " .. b.ahead .. (b.ahead == 1 and " commit" or " commits")) or "· up to date"
          rows[#rows + 1] = { "p", "push to " .. b.upstream, function() util.spawn(git_push, a, b, "plain") end, note }
          rows[#rows + 1] = { "f", "force with lease", function() util.spawn(git_push, a, b, "force") end, b.behind > 0 and ("· remote has " .. b.behind .. " you don't") or nil }
        else
          rows[#rows + 1] = { "p", ("push to %s/%s and track it"):format(remote, b.name), function() util.spawn(git_push, a, b, "plain") end, "· no upstream yet" }
        end
        rows[#rows + 1] = {
          "u",
          "push to a new remote branch…",
          function()
            require("rift.screen").input(("Push %s to %s as: "):format(b.name, remote), b.name, function(dest)
              run(a, ("push %s %s:%s"):format(remote, b.name, dest), { "push", "--set-upstream", remote, b.name .. ":" .. dest }, "push")
            end)
          end,
        }
        if #remotes > 1 then
          rows[#rows + 1] = {
            "o",
            "push to another remote…",
            function()
              local items = {}
              for _, r in ipairs(remotes) do
                items[#items + 1] = { chunks = { { r, "RiftRev" } }, remote = r }
              end
              require("rift.screen").choose(items, "Push " .. b.name .. " to", function(item)
                run(a, ("push %s %s"):format(item.remote, b.name), { "push", "--set-upstream", item.remote, b.name }, "push")
              end)
            end,
          }
        end
        sections[#sections + 1] = { "Push " .. b.name, rows = rows }
      end
    end
    local rows = {
      { "F", "fetch trunk and the branches you track", function() util.spawn(M.fetch, a) end },
      { "a", "fetch everything from every remote", function() util.spawn(M.fetch_all, a) end, "· slow on a big remote" },
      { "n", "refresh remote branch names", function() util.spawn(M.refresh_names, a) end, "· no commits; drops deleted ones" },
    }
    if current then
      local note = not current.upstream and "· " .. current.name .. " has no upstream" or nil
      rows[#rows + 1] = { "r", "pull, rebasing " .. current.name, function() util.spawn(M.pull, a, "rebase") end, note }
      rows[#rows + 1] = { "m", "pull, fast-forward only", function() util.spawn(M.pull, a, "ff") end, note }
    end
    sections[#sections + 1] = { "Fetch and pull", rows = rows }
    vim.schedule(function()
      require("rift.screen").menu(sections)
    end)
  end)
end

--- Pull the checked-out branch (git). how: "rebase" | "ff".
function M.pull(a, how)
  local b = M.git_branch(a)
  if not b then
    return util.warn("HEAD is detached: nothing to pull into")
  end
  if not b.upstream then
    return util.warn(b.name .. " has no upstream: set one with t in the branches view")
  end
  if how == "rebase" then
    return run(a, "pull --rebase " .. b.upstream, { "pull", "--rebase", "--autostash" }, "pull")
  end
  return run(a, "pull --ff-only " .. b.upstream, { "pull", "--ff-only" }, "pull")
end

-- jj ------------------------------------------------------------------------------------

--- Local bookmarks at or nearest below @.
function M.jj_here(a)
  local res = a:run({ "log", "--no-graph", "-r", "heads(::@ & bookmarks())", "-T", 'local_bookmarks.map(|b| b.name()).join(" ") ++ "\\n"' })
  local out = {}
  for name in res.stdout:gmatch("%S+") do
    out[#out + 1] = (name:gsub("%*$", ""))
  end
  return out
end

--- How bookmark `name` stands on `remote`: { tracked, present, ahead, behind }.
function M.jj_tracking(a, name, remote)
  local t = table.concat({
    'if(remote, remote, "")',
    "tracked",
    'if(tracked, if(tracking_present, tracking_behind_count.lower() ++ "/" ++ tracking_ahead_count.lower(), ""), "")',
  }, ' ++ "\\x1f" ++ ') .. ' ++ "\\n"'
  local res = a:run({ "bookmark", "list", "--all-remotes", "-T", t, "exact:" .. name })
  for _, l in ipairs(util.lines(res.stdout)) do
    local r, tracked, counts = unpack(vim.split(l, SEP, { plain = true }))
    if r == remote then
      local ahead, behind = (counts or ""):match("^(%d+)/(%d+)$")
      return { tracked = tracked == "true", present = true, ahead = tonumber(ahead), behind = tonumber(behind) }
    end
  end
  return { tracked = false, present = false }
end

function M.jj_push(a, name, remote)
  local tr = M.jj_tracking(a, name, remote)
  if not tr.tracked then
    local res = output.run(a, ("track %s@%s"):format(name, remote), { "bookmark", "track", name .. "@" .. remote }, { quiet = true })
    if res.code ~= 0 then
      return after()
    end
  end
  return run(a, ("push %s to %s"):format(name, remote), { "git", "push", "--bookmark", "exact:" .. name, "--remote", remote }, "push")
end

local function jj_change_rev(a)
  local res = a:run({ "log", "--no-graph", "-r", "@", "-T", 'if(empty && description == "", "empty", "")' }, true)
  return vim.trim(res.stdout) == "empty" and "@-" or "@"
end

local function jj_menu(a, name, with_push)
  util.spawn(function()
    local remotes = M.remotes(a)
    local sections = {}
    if with_push then
      if #remotes == 0 then
        util.notify("no remote to push to: add one with jj git remote add")
      else
        local remote = remotes[1]
        name = name or M.jj_here(a)[1]
        local rows = {}
        if name then
          local tr = M.jj_tracking(a, name, remote)
          local note = not tr.tracked and "· new on " .. remote or tr.ahead and tr.ahead > 0 and ("· ↑" .. tr.ahead) or "· up to date"
          rows[#rows + 1] = { "p", ("push %s to %s"):format(name, remote), function() util.spawn(M.jj_push, a, name, remote) end, note }
          if #remotes > 1 then
            rows[#rows + 1] = {
              "o",
              "push it to another remote…",
              function()
                local items = {}
                for _, r in ipairs(remotes) do
                  items[#items + 1] = { chunks = { { r, "RiftRev" } }, remote = r }
                end
                require("rift.screen").choose(items, "Push " .. name .. " to", function(item)
                  M.jj_push(a, name, item.remote)
                end)
              end,
            }
          end
        end
        rows[#rows + 1] = { "t", "push every tracked bookmark that moved", function() util.spawn(run, a, "push --tracked", { "git", "push", "--tracked", "--remote", remote }, "push") end }
        rows[#rows + 1] = {
          "c",
          "push this change with a new bookmark",
          function()
            util.spawn(function()
              local rev = jj_change_rev(a)
              run(a, "push --change " .. rev, { "git", "push", "--change", rev, "--remote", remote }, "push")
            end)
          end,
          "· jj names it push-…",
        }
        sections[#sections + 1] = { name and ("Push " .. name) or "Push", rows = rows }
      end
    end
    local fetch_rows = {
      { "F", "fetch trunk and the bookmarks you track", function() util.spawn(M.fetch, a) end, "· then rebase in the log (r)" },
    }
    -- Just this bookmark (the one the push menu names). Always listed; when the remote
    -- doesn't have it, the row says so instead of disappearing.
    local here = name or M.jj_here(a)[1]
    if here and #remotes > 0 then
      local rem
      for _, r in ipairs(remotes) do
        if not rem and M.jj_tracking(a, here, r).present then
          rem = r
        end
      end
      if rem then
        fetch_rows[#fetch_rows + 1] = { "b", ("fetch only %s"):format(here), function() util.spawn(M.fetch_branch, a, rem, here) end, "· from " .. rem }
      else
        fetch_rows[#fetch_rows + 1] = { "b", ("fetch only %s"):format(here), function()
          util.notify(("%s isn't on %s yet, so there's nothing to fetch: P pushes it"):format(here, remotes[1]))
        end, "· not on " .. remotes[1] .. " yet" }
      end
    elseif #remotes > 0 then
      fetch_rows[#fetch_rows + 1] = { "b", "fetch only this bookmark", function()
        util.notify("no bookmark at or below @: n on the bookmarks screen makes one")
      end, "· no bookmark here" }
    end
    -- (Names only, without fetching: W on the bookmarks screen.)
    vim.list_extend(fetch_rows, {
      { "a", "fetch everything from every remote", function() util.spawn(M.fetch_all, a) end, "· slow on a big remote" },
    })
    sections[#sections + 1] = { "Fetch", rows = fetch_rows }
    vim.schedule(function()
      require("rift.screen").menu(sections)
    end)
  end)
end

-- Public -----------------------------------------------------------------------------------

--- The push menu (with fetch and pull under it) for branch / bookmark `name`
--- (nil: the current one).
function M.push_menu(a, name)
  return (a.kind == "jj" and jj_menu or git_menu)(a, name, true)
end

--- The fetch and pull menu.
function M.fetch_menu(a)
  return (a.kind == "jj" and jj_menu or git_menu)(a, nil, false)
end

--- Fetch one branch (bookmark in jj) from `rem`, and nothing else: on a
--- remote with tens of thousands of branches this is one ref, not all of them.
function M.fetch_branch(a, rem, branch)
  if a.kind == "jj" then
    return run(a, ("fetch %s@%s"):format(branch, rem), { "git", "fetch", "-b", "exact:" .. branch, "--remote", "exact:" .. rem }, "fetch", M.fetch_env(rem))
  end
  -- An explicit refspec, so the remote-tracking ref moves even when the
  -- remote's fetch config is narrowed.
  local spec = ("+refs/heads/%s:refs/remotes/%s/%s"):format(branch, rem, branch)
  return run(a, ("fetch %s/%s"):format(rem, branch), { "fetch", "--no-tags", rem, spec }, "fetch", M.fetch_env(rem))
end

-- What F fetches --------------------------------------------------------------------------

local TRUNKS = { "main", "master", "trunk" } -- what jj's trunk() looks for

--- Remote -> branch names, in the order they were added, each once.
local function plan_add(plan, rem, branch, extra)
  local p = plan.by[rem]
  if not p then
    p = { names = {}, seen = {} }
    plan.by[rem] = p
    plan.order[#plan.order + 1] = rem
  end
  if not p.seen[branch] then
    p.seen[branch] = true
    p.names[#p.names + 1] = vim.tbl_extend("force", { branch = branch }, extra or {})
  end
end

--- git: each branch's upstream, and origin's trunk (what origin/HEAD points
--- at, else main and master). Each entry knows where it lands locally.
local function git_plan(a)
  local remotes = M.remotes(a)
  local known = {}
  for _, r in ipairs(remotes) do
    known[r] = true
  end
  local plan = { by = {}, order = {}, remotes = remotes }
  local fmt = table.concat({ "%(upstream:remotename)", "%(upstream:remoteref)", "%(upstream)" }, "%1f")
  local res = a:run({ "for-each-ref", "--format=" .. fmt, "refs/heads" })
  for _, l in ipairs(util.lines(res.stdout)) do
    local rem, rref, up = unpack(vim.split(l, SEP, { plain = true }))
    local branch = (rref or ""):match("^refs/heads/(.+)$")
    if known[rem] and branch and up and up ~= "" then
      plan_add(plan, rem, branch, { dst = up })
    end
  end
  local origin = known.origin and "origin" or remotes[1]
  if origin then
    local head = a:run({ "symbolic-ref", "--quiet", "refs/remotes/" .. origin .. "/HEAD" })
    local branch = head.code == 0 and vim.trim(head.stdout):match("^refs/remotes/" .. vim.pesc(origin) .. "/(.+)$")
    local trunks = branch and { branch } or {}
    if not branch then
      for _, n in ipairs({ "main", "master" }) do
        if a:resolve(("refs/remotes/%s/%s"):format(origin, n)) then
          trunks[#trunks + 1] = n
        end
      end
      if #trunks == 0 then
        trunks = { "main", "master" } -- never fetched yet: the one that's missing is dropped
      end
    end
    for _, n in ipairs(trunks) do
      plan_add(plan, origin, n, { dst = ("refs/remotes/%s/%s"):format(origin, n) })
    end
  end
  return plan
end

--- jj: every tracked remote bookmark, and trunk()'s (else main, master or
--- trunk where the remote has one).
local function jj_plan(a)
  local remotes = M.remotes(a)
  local known = {}
  for _, r in ipairs(remotes) do
    known[r] = true
  end
  local plan = { by = {}, order = {}, remotes = remotes }
  local function each(res, fn)
    for rec in (res.stdout or ""):gmatch("([^\30]+)") do
      local name, rem = unpack(vim.split((rec:gsub("^\n+", "")), SEP, { plain = true }))
      if name and name ~= "" and known[rem] then
        fn(name, rem)
      end
    end
  end
  local tracked = a:run({ "bookmark", "list", "--tracked", "-T", 'if(remote, name ++ "\\x1f" ++ remote ++ "\\x1e", "")' })
  each(tracked, function(name, rem)
    plan_add(plan, rem, name)
  end)
  -- trunk()'s commit can carry other bookmarks too (a branch cut from it and
  -- not moved yet): take main, master or trunk there, else all of them.
  local is_trunk = {}
  for _, n in ipairs(TRUNKS) do
    is_trunk[n] = true
  end
  local on_trunk, named = {}, {}
  local trunk = a:run({ "log", "--no-graph", "-r", "trunk()", "-T", 'remote_bookmarks.map(|b| b.name() ++ "\\x1f" ++ b.remote() ++ "\\x1e").join("")' })
  each(trunk, function(name, rem)
    on_trunk[#on_trunk + 1] = { name, rem }
    if is_trunk[name] then
      named[#named + 1] = { name, rem }
    end
  end)
  for _, b in ipairs(#named > 0 and named or on_trunk) do
    plan_add(plan, b[2], b[1])
  end
  local any = #on_trunk > 0
  if not any and remotes[1] then
    local names = {}
    for _, n in ipairs(TRUNKS) do
      names[#names + 1] = "exact:" .. n
    end
    local origin = known.origin and "origin" or remotes[1]
    local res = a:run(vim.list_extend({ "bookmark", "list", "--remote", "exact:" .. origin, "-T", 'if(remote, name ++ "\\x1f" ++ remote ++ "\\x1e", "")' }, names))
    each(res, function(name, rem)
      plan_add(plan, rem, name)
    end)
  end
  return plan
end

local function count(n, what)
  return n .. " " .. what .. (n == 1 and "" or (what:sub(-1) == "h" and "es" or "s"))
end

--- git fetch of explicit refspecs. git stops at the first one the remote
--- doesn't have, so a branch deleted there is dropped (and its remote-tracking
--- ref deleted, as --prune would) and the rest are fetched again.
local function git_fetch_names(a, rem, names)
  local function args()
    local out = { "fetch", "--no-tags", rem }
    for _, n in ipairs(names) do
      out[#out + 1] = ("+refs/heads/%s:%s"):format(n.branch, n.dst)
    end
    return out
  end
  local label = ("fetch %s: %s"):format(rem, count(#names, "branch"))
  output.run(a, label, args(), {
    kind = "fetch",
    env = M.fetch_env(rem),
    retry = function(res, notes)
      local missing = (res.stderr or ""):match("couldn't find remote ref refs/heads/(%S+)")
      if not missing then
        return nil
      end
      for i, n in ipairs(names) do
        if n.branch == missing then
          table.remove(names, i)
          if a:resolve(n.dst) then
            a:run({ "update-ref", "-d", n.dst })
            notes[#notes + 1] = (" - [deleted]  (none) -> %s"):format((n.dst:gsub("^refs/remotes/", "")))
          end
          return #names > 0 and args() or false
        end
      end
    end,
  })
end

--- Fetch trunk and the branches (bookmarks) you track: a few refs, however
--- many branches the remote has.
function M.fetch(a)
  local plan = a.kind == "jj" and jj_plan(a) or git_plan(a)
  if #plan.remotes == 0 then
    return util.warn("no remote to fetch from")
  end
  if #plan.order == 0 then
    return util.notify("nothing tracked to fetch: F then a fetches everything")
  end
  for _, rem in ipairs(plan.order) do
    local names = plan.by[rem].names
    if a.kind == "jj" then
      local args = { "git", "fetch", "--remote", "exact:" .. rem }
      for _, n in ipairs(names) do
        vim.list_extend(args, { "-b", "exact:" .. n.branch })
      end
      output.run(a, ("fetch %s: %s"):format(rem, count(#names, "bookmark")), args, { kind = "fetch", env = M.fetch_env(rem) })
    else
      git_fetch_names(a, rem, names)
    end
  end
  after()
end

--- Fetch every branch and tag from every remote: slow on a big remote.
function M.fetch_all(a)
  local res
  if a.kind == "jj" then
    res = run(a, "fetch --all-remotes", { "git", "fetch", "--all-remotes" }, "fetch")
  else
    res = run(a, "fetch --all", { "fetch", "--all", "--prune" }, "fetch")
  end
  if res.code == 0 then
    require("rift.names").clear(a) -- every name is fetched now
  end
  return res
end

--- List every remote's branch names (no commits) and drop the deleted ones.
function M.refresh_names(a)
  return require("rift.names").refresh(a, M.remotes(a))
end

--- Fetch one commit by its full hash (GitHub serves any commit it has) from the first
--- remote that has it, into a temporary tag so jj can see it. Returns the tag (drop it
--- with drop_tag), or nil and why not.
function M.fetch_commit(a, hash)
  if not vim.uv.fs_stat(a.root .. "/.git") then
    return nil, "fetching a single commit needs a colocated jj repo (jj git init --colocate)"
  end
  local tag = "rift-pick-" .. hash:sub(1, 12)
  local last
  for _, rem in ipairs(M.remotes(a)) do
    util.notify(("fetching %s from %s…"):format(hash:sub(1, 8), rem))
    local res = util.system({ "git", "fetch", "--quiet", "--no-tags", rem, ("%s:refs/tags/%s"):format(hash, tag) }, { cwd = a.root })
    if res.code == 0 then
      if a.kind == "jj" then
        a:run({ "git", "import" }, true)
      end
      return tag
    end
    last = util.first_line(res.stderr)
  end
  return nil, last and ("couldn't fetch " .. hash:sub(1, 8) .. ": " .. last) or "no remote to fetch from"
end

function M.drop_tag(a, tag)
  util.system({ "git", "tag", "-d", tag }, { cwd = a.root })
  if a.kind == "jj" then
    a:run({ "git", "import" }, true)
  end
end

M._git_push = git_push
M._after = after

return M
