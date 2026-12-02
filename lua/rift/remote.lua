-- Push, fetch and pull, for git and jj. Every command runs in the background
-- through rift.output, so its result lands in the output log.
--
--   git  push to the upstream, force with lease (after a y/n), push to a new
--        remote branch, fetch all remotes or one branch, pull rebasing or
--        fast-forward only
--   jj   jj git push for a bookmark (tracking it first when it's new on the
--        remote), every tracked bookmark, or this change with a generated
--        bookmark; jj git fetch, of everything or one bookmark. jj has no
--        pull: fetch, then rebase in the log.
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
  local res = a.kind == "jj" and a:run({ "git", "remote", "list" }) or a:run({ "remote" })
  local out = {}
  for _, l in ipairs(util.lines(res.stdout)) do
    local name = l:match("^(%S+)")
    if name then
      table.insert(out, name == "origin" and 1 or #out + 1, name)
    end
  end
  return out
end

local function parse_track(t)
  t = t or ""
  return tonumber(t:match("ahead (%d+)")) or 0, tonumber(t:match("behind (%d+)")) or 0, t == "gone"
end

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

local function run(a, label, args, kind)
  local res = output.run(a, label, args, { kind = kind })
  after()
  return res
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
      { "F", "fetch all remotes", function() util.spawn(run, a, "fetch --all", { "fetch", "--all", "--prune" }, "fetch") end },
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
    sections[#sections + 1] = {
      "Fetch",
      rows = {
        { "F", "fetch all remotes", function() util.spawn(run, a, "fetch --all-remotes", { "git", "fetch", "--all-remotes" }, "fetch") end, "· then rebase in the log (r)" },
      },
    }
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
    return run(a, ("fetch %s@%s"):format(branch, rem), { "git", "fetch", "-b", "exact:" .. branch, "--remote", "exact:" .. rem }, "fetch")
  end
  -- An explicit refspec, so the remote-tracking ref moves even when the
  -- remote's fetch config is narrowed.
  local spec = ("+refs/heads/%s:refs/remotes/%s/%s"):format(branch, rem, branch)
  return run(a, ("fetch %s/%s"):format(rem, branch), { "fetch", "--no-tags", rem, spec }, "fetch")
end

--- Fetch every remote now (no menu).
function M.fetch(a)
  if a.kind == "jj" then
    return run(a, "fetch --all-remotes", { "git", "fetch", "--all-remotes" }, "fetch")
  end
  return run(a, "fetch --all", { "fetch", "--all", "--prune" }, "fetch")
end

M._git_push = git_push
M._after = after

return M
