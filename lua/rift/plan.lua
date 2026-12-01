-- The reorder plan: every commit on the branch, newest first, in a buffer you
-- edit like a todo list. Move lines to reorder (dd / p, or <C-j> / <C-k>),
-- change the first word to drop or fixup, then :w applies it all at once.
--
--   pick   keep the commit
--   drop   remove it (deleting the line does the same)
--   fixup  fold it into the commit below it (the older one), keeping that
--          commit's message
local api = vim.api
local util = require("rift.util")
local ops = require("rift.ops")

local M = {}

local VERBS = { p = "pick", pick = "pick", d = "drop", drop = "drop", f = "fixup", fixup = "fixup", s = "fixup", squash = "fixup" }

local function fail(what, res)
  util.warn(what .. ": " .. util.first_line(res.stderr ~= "" and res.stderr or res.stdout):gsub("^error: ", ""):gsub("^Error: ", ""):gsub("^fatal: ", ""))
end

--- The commits a plan covers, newest first, and the base below them.
--- Only a straight line of rewritable commits qualifies.
local function scope(log)
  local a = log.adapter
  local commits = {}
  local base
  for _, c in ipairs(log:commits()) do
    if c.base or (a.kind == "jj" and c.immutable) then
      base = base or c
    else
      commits[#commits + 1] = c
    end
  end
  if #commits < 1 then
    return nil, "no commits of yours on this branch to reorder"
  end
  for i, c in ipairs(commits) do
    if #c.parents ~= 1 then
      return nil, c.short .. " is a merge: the plan only handles a straight line of commits"
    end
    local below = commits[i + 1] or base
    if below and c.parents[1] ~= below.id then
      return nil, "the branch isn't a straight line of commits here: the plan can't reorder it"
    end
  end
  if a.kind == "git" and not commits[1].head then
    return nil, "the plan rewrites up to HEAD: open it on your current branch"
  end
  local oldest = commits[#commits]
  return commits, base and base.id or oldest.parents[1]
end

--- Read the buffer back: { { verb, commit } } newest first, or nil and why.
local function parse(lines, commits)
  local by_prefix = function(hash)
    local hit
    for _, c in ipairs(commits) do
      if c.id:sub(1, #hash) == hash or c.short == hash then
        if hit and hit ~= c then
          return nil
        end
        hit = c
      end
    end
    return hit
  end
  local out, seen = {}, {}
  for n, l in ipairs(lines) do
    if not (l:match("^%s*#") or l:match("^%s*$")) then
      local verb, hash = l:match("^%s*(%a+)%s+(%w+)")
      local v = verb and VERBS[verb:lower()]
      if not v then
        return nil, ("line %d: start it with pick, drop or fixup"):format(n)
      end
      local c = by_prefix(hash)
      if not c then
        return nil, ("line %d: %s isn't one of the commits in this plan"):format(n, hash)
      end
      if seen[c.id] then
        return nil, ("line %d: %s is listed twice"):format(n, c.short)
      end
      seen[c.id] = true
      out[#out + 1] = { verb = v, commit = c }
    end
  end
  for _, c in ipairs(commits) do
    if not seen[c.id] then
      out[#out + 1] = { verb = "drop", commit = c, removed = true }
    end
  end
  -- A fixup folds into the next kept line below it.
  local kept_below = false
  for i = #out, 1, -1 do
    local e = out[i]
    if e.verb == "fixup" and not kept_below then
      return nil, e.commit.short .. " is a fixup with nothing below it to fold into"
    end
    if e.verb ~= "drop" then
      kept_below = true
    end
  end
  return out
end

-- git ----------------------------------------------------------------------------------

local function apply_git(a, plan, base)
  local todo = {}
  for i = #plan, 1, -1 do
    local e = plan[i]
    if not e.removed then
      todo[#todo + 1] = e.verb .. " " .. e.commit.id .. " " .. (e.commit.subject or "")
    end
  end
  for _, e in ipairs(plan) do
    if e.removed then
      todo[#todo + 1] = "drop " .. e.commit.id
    end
  end
  return require("rift.rewrite")._git_rebase(a, base, todo, "apply the plan")
end

-- jj ------------------------------------------------------------------------------------

local function change_ids(a, plan)
  local revs = {}
  for _, e in ipairs(plan) do
    revs[#revs + 1] = e.commit.id
  end
  local res = a:run({ "log", "--no-graph", "-r", table.concat(revs, " | "), "-T", 'commit_id ++ " " ++ change_id ++ "\\n"' })
  local map = {}
  for _, l in ipairs(util.lines(res.stdout)) do
    local id, change = l:match("^(%x+) (%w+)$")
    if id then
      map[id] = change
    end
  end
  return map
end

local function apply_jj(a, plan, base, commits)
  local cid = change_ids(a, plan)
  local function run(args)
    local res = a:run(args, true)
    if res.code ~= 0 then
      fail("the plan stopped at `jj " .. table.concat(args, " ") .. "`", res)
      return false
    end
    return true
  end
  -- Folds first: each fixup goes into the next kept change below it.
  for i, e in ipairs(plan) do
    if e.verb == "fixup" then
      local into
      for j = i + 1, #plan do
        if plan[j].verb ~= "drop" then
          into = plan[j]
          break
        end
      end
      if not run({ "squash", "--from", cid[e.commit.id], "--into", cid[into.commit.id], "--use-destination-message" }) then
        return false
      end
    end
  end
  local drops = {}
  for _, e in ipairs(plan) do
    if e.verb == "drop" then
      drops[#drops + 1] = cid[e.commit.id]
    end
  end
  if #drops > 0 and not run(vim.list_extend({ "abandon" }, drops)) then
    return false
  end
  -- Then the order, oldest first: each change onto the one before it, but
  -- only when the kept changes aren't already in that order.
  local kept, was = {}, {}
  for i = #plan, 1, -1 do
    if plan[i].verb == "pick" then
      kept[#kept + 1] = plan[i].commit.id
    end
  end
  local picked = {}
  for _, id in ipairs(kept) do
    picked[id] = true
  end
  for i = #commits, 1, -1 do
    if picked[commits[i].id] then
      was[#was + 1] = commits[i].id
    end
  end
  if not vim.deep_equal(kept, was) then
    local onto = base
    for _, id in ipairs(kept) do
      if not run({ "rebase", "-r", cid[id], "-d", onto }) then
        return false
      end
      onto = cid[id]
    end
  end
  return true
end

-- The buffer -----------------------------------------------------------------------------

local function close(state)
  if state.win and api.nvim_win_is_valid(state.win) then
    pcall(api.nvim_win_close, state.win, true)
  end
  if state.buf and api.nvim_buf_is_valid(state.buf) then
    pcall(api.nvim_buf_delete, state.buf, { force = true })
  end
  if M.current == state then
    M.current = nil
  end
end

local function move(state, dir)
  local buf = state.buf
  local row = api.nvim_win_get_cursor(0)[1]
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local target = row + dir
  if target < 1 or target > #lines or lines[row]:match("^#") or lines[target]:match("^#") or lines[target] == "" then
    return
  end
  lines[row], lines[target] = lines[target], lines[row]
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_win_set_cursor(0, { target, 0 })
end

local function set_verb(state, verb)
  local row = api.nvim_win_get_cursor(0)[1]
  local line = api.nvim_buf_get_lines(state.buf, row - 1, row, false)[1]
  local rest = line:match("^%s*%a+%s+(.*)$")
  if rest and not line:match("^#") then
    api.nvim_buf_set_lines(state.buf, row - 1, row, false, { string.format("%-5s ", verb) .. rest })
  end
end

local function submit(state)
  local log, a = state.log, state.log.adapter
  local plan, err = parse(api.nvim_buf_get_lines(state.buf, 0, -1, false), state.commits)
  if not plan then
    return util.warn(err)
  end
  local changed = false
  for i, e in ipairs(plan) do
    if e.verb ~= "pick" or e.commit.id ~= state.commits[i].id then
      changed = true
    end
  end
  if not changed then
    close(state)
    return util.notify("the plan changes nothing")
  end
  local drops = vim.tbl_filter(function(e)
    return e.verb == "drop"
  end, plan)
  if #drops > 0 then
    local names = table.concat(vim.tbl_map(function(e)
      return e.commit.short
    end, drops), ", ")
    if not ops.confirm(("Apply the plan? It drops %s. u undoes it."):format(names)) then
      return
    end
  end
  util.spawn(function()
    if a.kind == "git" and ops.state(a) then
      return util.warn("a rebase is in progress: finish it with C or abort it with A first")
    end
    local ok
    if a.kind == "jj" then
      a:snapshot()
      local before = ops.jj_op(a)
      ok = apply_jj(a, plan, state.base, state.commits)
      local after = ops.jj_op(a)
      if after ~= before then
        ops.groups[a.root] = { before = before, after = after, what = "the plan" }
      end
    else
      ok = apply_git(a, plan, state.base)
    end
    if ok then
      close(state)
      util.notify("applied the plan · u undoes it")
    end
    ops.refresh_all()
    if log:valid() then
      api.nvim_set_current_win(log.win)
    end
  end)
end

--- Open the plan for the log's branch.
function M.open(log)
  local a = log.adapter
  if a.kind == "git" and log.state then
    return util.warn("a rebase is in progress: finish it with C or abort it with A first")
  end
  local commits, base = scope(log)
  if not commits then
    return util.warn(base)
  end
  if M.current then
    close(M.current)
  end
  local state = { log = log, commits = commits, base = base }
  local lines = {}
  local w = 0
  for _, c in ipairs(commits) do
    w = math.max(w, #c.short)
  end
  for _, c in ipairs(commits) do
    lines[#lines + 1] = ("pick  %-" .. w .. "s  %s"):format(c.short, c.subject or "(no description)")
  end
  vim.list_extend(lines, {
    "",
    "# Newest first, like the graph. Reorder the lines (dd p, or <C-j> <C-k>),",
    "# and start a line with pick, drop or fixup (gp gd gf set them).",
    "# fixup folds a commit into the one below it, keeping that one's message.",
    "# A deleted line is dropped. :w or <C-s> applies it all, q cancels, u undoes it after.",
  })
  local buf = api.nvim_create_buf(false, true)
  state.buf = buf
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  pcall(api.nvim_buf_set_name, buf, "rift://plan/" .. a.root)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modified = false
  vim.bo[buf].filetype = "riftplan"
  if log:valid() then
    api.nvim_set_current_win(log.win)
  end
  vim.cmd("botright " .. math.min(#lines + 1, 20) .. "split")
  state.win = api.nvim_get_current_win()
  api.nvim_win_set_buf(state.win, buf)
  vim.wo[state.win].winfixheight = true
  vim.wo[state.win].number = false
  local function k(key, text)
    return "%#RiftKey#" .. key .. "%#RiftDim# " .. text
  end
  vim.wo[state.win].winbar = "%#RiftWinbarRev# reorder plan %#RiftWinbarSep#│ "
    .. table.concat({ k("<C-j>/<C-k>", "move"), k("gd", "drop"), k("gf", "fixup"), k("gp", "pick"), k("<C-s>", "apply"), k("q", "cancel") }, "  ")
  -- Highlight the verbs and hashes.
  vim.api.nvim_buf_call(buf, function()
    vim.cmd([[syntax match RiftPlanPick /^\s*\(pick\|p\)\>/
      syntax match RiftPlanDrop /^\s*\(drop\|d\)\>/
      syntax match RiftPlanFixup /^\s*\(fixup\|f\|squash\|s\)\>/
      syntax match RiftHash /\%(^\s*\a\+\s\+\)\@<=\w\+/
      syntax match RiftDim /^#.*/
      highlight default link RiftPlanPick RiftAdded
      highlight default link RiftPlanDrop RiftRemoved
      highlight default link RiftPlanFixup RiftAccent]])
  end)
  local map = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "<C-j>", function()
    move(state, 1)
  end, map)
  vim.keymap.set("n", "<C-k>", function()
    move(state, -1)
  end, map)
  vim.keymap.set("n", "gp", function()
    set_verb(state, "pick")
  end, map)
  vim.keymap.set("n", "gd", function()
    set_verb(state, "drop")
  end, map)
  vim.keymap.set("n", "gf", function()
    set_verb(state, "fixup")
  end, map)
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    vim.cmd("stopinsert")
    submit(state)
  end, map)
  vim.keymap.set("n", "q", function()
    close(state)
  end, map)
  api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      submit(state)
    end,
  })
  M.current = state
  return state
end

M._parse = parse

return M
