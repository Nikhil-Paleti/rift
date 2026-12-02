-- The reorder plan: every commit on the branch, newest first, in a buffer you
-- edit like a todo list. Move lines to reorder (dd / p, J / K, <C-j> / <C-k>),
-- change the first word, then :w applies it all at once. A preview on the
-- right shows the history the plan makes as you edit it.
--
--   pick    keep the commit
--   reword  keep it with a new message: edit the subject on its line, or
--           leave it and an editor opens for the whole message on :w
--   edit    stop there to change it (git: the rebase stops; jj: it becomes @)
--   squash  fold it into the commit below it, joining the two messages
--   fixup   fold it into the commit below it, keeping that commit's message
--   drop    remove it (deleting the line does the same)
local api = vim.api
local util = require("rift.util")
local ops = require("rift.ops")
local panel = require("rift.panel")

local M = {}

local VERBS = {
  p = "pick", pick = "pick",
  r = "reword", reword = "reword",
  e = "edit", edit = "edit",
  s = "squash", squash = "squash",
  f = "fixup", fixup = "fixup",
  d = "drop", drop = "drop",
}

local function folds(verb)
  return verb == "squash" or verb == "fixup"
end

--- Two messages joined the way git's squash joins them: older first.
local function join(older, newer)
  older, newer = vim.trim(older or ""), vim.trim(newer or "")
  if older == "" then
    return newer
  end
  if newer == "" then
    return older
  end
  return older .. "\n\n" .. newer
end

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

--- Read the buffer back: { { verb, commit, subject } } newest first, or nil
--- and why. `subject` is set on a reword whose line has a new subject.
local function parse(lines, commits, kind)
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
      local verb, hash, rest = l:match("^%s*(%a+)%s+(%w+)%s*(.-)%s*$")
      local v = verb and VERBS[verb:lower()]
      if not v then
        return nil, ("line %d: start it with pick, reword, edit, squash, fixup or drop"):format(n)
      end
      local c = by_prefix(hash)
      if not c then
        return nil, ("line %d: %s isn't one of the commits in this plan"):format(n, hash)
      end
      if seen[c.id] then
        return nil, ("line %d: %s is listed twice"):format(n, c.short)
      end
      seen[c.id] = true
      local e = { verb = v, commit = c }
      if v == "reword" and rest ~= "" and rest ~= (c.subject or "") and rest ~= "(no description)" then
        e.subject = rest
      end
      out[#out + 1] = e
    end
  end
  for _, c in ipairs(commits) do
    if not seen[c.id] then
      out[#out + 1] = { verb = "drop", commit = c, removed = true }
    end
  end
  -- A squash or fixup folds into the next kept line below it.
  local kept_below = false
  for i = #out, 1, -1 do
    local e = out[i]
    if folds(e.verb) and not kept_below then
      return nil, ("%s %s is a %s with nothing below it to fold into"):format(e.commit.short, e.commit.subject or "", e.verb)
    end
    if e.verb ~= "drop" then
      kept_below = true
    end
  end
  if kind == "jj" then
    local edits = vim.tbl_filter(function(e)
      return e.verb == "edit"
    end, out)
    if #edits > 1 then
      return nil, "jj edits one change at a time: keep a single edit line"
    end
  end
  return out
end

--- For each folding entry, the entry it folds into: the next kept one below.
local function targets(plan)
  local into = {}
  for i, e in ipairs(plan) do
    if folds(e.verb) then
      for j = i + 1, #plan do
        if plan[j].verb ~= "drop" then
          into[e] = plan[j]
          break
        end
      end
    end
  end
  return into
end

--- The history the plan makes, newest first, for the preview:
--- { { commit, subject, marks = { "reword", "+ squash f2", … } } }, and the dropped.
local function result(plan)
  local into = targets(plan)
  local rows, by, dropped = {}, {}, {}
  for i = #plan, 1, -1 do
    local e = plan[i]
    if e.verb == "drop" then
      dropped[#dropped + 1] = e
    elseif folds(e.verb) then
      local t = into[e]
      while t and folds(t.verb) do
        t = into[t]
      end
      local row = t and by[t]
      if row then
        row.marks[#row.marks + 1] = (e.verb == "squash" and "+ " or "+ fixup ") .. (e.commit.subject or e.commit.short)
      end
    else
      local row = { commit = e.commit, subject = e.subject or e.commit.subject, marks = {}, verb = e.verb }
      by[e] = row
      table.insert(rows, 1, row)
    end
  end
  return rows, dropped
end

-- git ----------------------------------------------------------------------------------

local function apply_git(a, plan, base, messages)
  local todo, files = {}, {}
  for i = #plan, 1, -1 do
    local e = plan[i]
    if not e.removed then
      local verb = e.verb == "reword" and "pick" or e.verb
      todo[#todo + 1] = verb .. " " .. e.commit.id .. " " .. (e.commit.subject or "")
      if e.verb == "reword" then
        local file = vim.fn.tempname() .. "-rift-msg"
        vim.fn.writefile(vim.split(messages[e.commit.id], "\n", { plain = true }), file)
        files[#files + 1] = file
        todo[#todo + 1] = "exec git commit --amend --only --no-verify --allow-empty --cleanup=whitespace -F " .. vim.fn.shellescape(file)
      end
    end
  end
  for _, e in ipairs(plan) do
    if e.removed then
      todo[#todo + 1] = "drop " .. e.commit.id
    end
  end
  local ok = require("rift.rewrite")._git_rebase(a, base, todo, "apply the plan", { edit = true })
  for _, f in ipairs(files) do
    vim.fn.delete(f)
  end
  return ok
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

local function apply_jj(a, plan, base, commits, messages)
  local cid = change_ids(a, plan)
  local function run(args)
    local res = a:run(args, true)
    if res.code ~= 0 then
      fail("the plan stopped at `jj " .. table.concat(args, " ") .. "`", res)
      return false
    end
    return true
  end
  -- Messages first: change ids stay put while everything else moves.
  local msg = {}
  for _, e in ipairs(plan) do
    msg[e] = messages[e.commit.id]
    if e.verb == "reword" then
      if not run({ "describe", "-r", cid[e.commit.id], "-m", messages[e.commit.id] }) then
        return false
      end
    end
  end
  -- Folds oldest first, like git: each goes into the next kept change below
  -- it, or wherever that one has gone.
  local into = targets(plan)
  local gone = {}
  local function home(e)
    while gone[e] do
      e = gone[e]
    end
    return e
  end
  for i = #plan, 1, -1 do
    local e = plan[i]
    if folds(e.verb) then
      local t = home(into[e])
      local args = { "squash", "--from", cid[e.commit.id], "--into", cid[t.commit.id] }
      if e.verb == "squash" then
        msg[t] = join(msg[t], msg[e])
        vim.list_extend(args, { "-m", msg[t] })
      else
        args[#args + 1] = "--use-destination-message"
      end
      if not run(args) then
        return false
      end
      gone[e] = t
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
    if not (folds(plan[i].verb) or plan[i].verb == "drop") then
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
  for _, e in ipairs(plan) do
    if e.verb == "edit" then
      return true, { id = cid[e.commit.id], short = e.commit.short, subject = e.commit.subject }
    end
  end
  return true
end

-- The buffer -----------------------------------------------------------------------------

local ns = api.nvim_create_namespace("rift.plan")

local function close(state)
  for _, w in ipairs({ state.preview_win, state.win }) do
    if w and api.nvim_win_is_valid(w) then
      pcall(api.nvim_win_close, w, true)
    end
  end
  for _, b in ipairs({ state.preview_buf, state.buf }) do
    if b and api.nvim_buf_is_valid(b) then
      pcall(api.nvim_buf_delete, b, { force = true })
    end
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
    api.nvim_buf_set_lines(state.buf, row - 1, row, false, { string.format("%-6s ", verb) .. rest })
    if verb == "reword" then
      -- Put the cursor on the subject, ready to change it.
      local col = #string.format("%-6s ", verb) + #(rest:match("^%w+%s*") or "")
      api.nvim_win_set_cursor(0, { row, col })
    end
  end
end

--- Redraw the preview of the history the plan makes.
local function preview(state)
  local buf = state.preview_buf
  if not (buf and api.nvim_buf_is_valid(buf)) then
    return
  end
  local b = panel.builder()
  local kind = state.log.adapter.kind
  local plan, err = parse(api.nvim_buf_get_lines(state.buf, 0, -1, false), state.commits, kind)
  if not plan then
    b:add({ { "✗ ", "RiftStatusX" }, { err, "RiftDim" } })
    return panel.write(buf, b, ns)
  end
  local rows, dropped = result(plan)
  for _, r in ipairs(rows) do
    local chunks = { { "○ ", "RiftGraphNode" }, { r.commit.short, "RiftHash" }, { " " } }
    if r.verb == "reword" then
      chunks[#chunks + 1] = { "✎ ", "RiftAccent" }
    end
    chunks[#chunks + 1] = { r.subject or "(no description)", r.verb == "reword" and "RiftStrong" or nil }
    for _, m in ipairs(r.marks) do
      chunks[#chunks + 1] = { "  " .. m, "RiftDim" }
    end
    if r.verb == "edit" then
      chunks[#chunks + 1] = { kind == "jj" and "  ← becomes @" or "  ← stops here", "RiftAccent" }
    end
    b:add(chunks)
  end
  local base = state.base_commit
  if base then
    b:add({ { "◆ ", "RiftGraphTrunk" }, { base.short, "RiftHash" }, { " " .. (base.subject or ""), "RiftDim" } })
  end
  if #dropped > 0 then
    b:blank()
    for _, e in ipairs(dropped) do
      b:add({ { "✗ ", "RiftRemoved" }, { e.commit.short .. " " .. (e.commit.subject or "") .. (kind == "jj" and " abandoned" or " dropped"), "RiftDim" } })
    end
  end
  b:blank()
  local changed = false
  for i, e in ipairs(plan) do
    if e.verb ~= "pick" or e.commit.id ~= state.commits[i].id then
      changed = true
    end
  end
  if not changed then
    b:add({ { "nothing to change yet", "RiftDim" } })
  else
    b:add({ { kind == "jj" and "jj: one go, " or "git: one rebase, ", "RiftDim" }, { "u", "RiftKey" }, { " undoes it", "RiftDim" } })
  end
  panel.write(buf, b, ns)
end

--- The messages a plan needs (rewords and squashes), then `done(messages)`.
--- Rewords without a new subject on their line open the message editor, one
--- after another; q on any of them cancels the whole apply.
local function gather(state, plan, done)
  local a = state.log.adapter
  local needs = false
  for _, e in ipairs(plan) do
    if e.verb == "reword" or e.verb == "squash" then
      needs = true
    end
  end
  util.spawn(function()
    local messages = {}
    if needs then
      for _, e in ipairs(plan) do
        if e.verb ~= "drop" then
          messages[e.commit.id] = a:message(e.commit.id) or ""
        end
      end
    end
    local ask = {}
    for _, e in ipairs(plan) do
      if e.verb == "reword" then
        if e.subject then
          local body = messages[e.commit.id]:match("^[^\n]*\n(.*)$")
          messages[e.commit.id] = e.subject .. (body and ("\n" .. body) or "")
        else
          ask[#ask + 1] = e
        end
      end
    end
    local function step(i)
      if i > #ask then
        return done(messages)
      end
      local e = ask[i]
      local cc = a.kind == "jj" and "JJ:" or "#"
      require("rift.editor").message({
        adapter = a,
        title = ("reword %s (%d of %d)"):format(e.commit.short, i, #ask),
        verb = i < #ask and "next" or "apply the plan",
        initial = vim.split(messages[e.commit.id], "\n", { plain = true }),
        comments = { "", cc .. (" The new message for %s. :w or <C-s> goes on, q cancels the plan."):format(e.commit.short) },
        draft_key = a.root .. ":plan-reword:" .. e.commit.id,
        allow_empty = a.kind == "jj",
        win = state.win,
        submit = function(text)
          messages[e.commit.id] = text
          vim.schedule(function()
            step(i + 1)
          end)
          return true
        end,
      })
    end
    if #ask == 0 then
      return done(messages)
    end
    vim.schedule(function()
      step(1)
    end)
  end)
end

local function submit(state)
  local log, a = state.log, state.log.adapter
  local plan, err = parse(api.nvim_buf_get_lines(state.buf, 0, -1, false), state.commits, a.kind)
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
  gather(state, plan, function(messages)
    util.spawn(function()
      if a.kind == "git" and ops.state(a) then
        return util.warn("a rebase is in progress: finish it with C or abort it with A first")
      end
      local ok, edit
      if a.kind == "jj" then
        a:snapshot()
        local before = ops.jj_op(a)
        ok, edit = apply_jj(a, plan, state.base, state.commits, messages)
        local after = ops.jj_op(a)
        if after ~= before then
          ops.groups[a.root] = { before = before, after = after, what = "the plan" }
        end
      else
        ok = apply_git(a, plan, state.base, messages)
      end
      if ok then
        close(state)
        if ok ~= "stopped" then
          util.notify("applied the plan · u undoes it")
        end
        if edit then
          ops.edit_now(a, edit)
        end
      end
      ops.refresh_all()
      if log:valid() then
        api.nvim_set_current_win(log.win)
      end
    end)
  end)
end

--- Open the plan for the log's branch.
function M.open(log)
  local a = log.adapter
  if a.kind == "git" and log.state then
    return util.warn("a rebase is in progress: finish it with C or abort it with A first")
  end
  local here = log:valid() and log:commit_at()
  local commits, base = scope(log)
  if not commits then
    return util.warn(base)
  end
  if M.current then
    close(M.current)
  end
  local state = { log = log, commits = commits, base = base }
  for _, c in ipairs(log:commits()) do
    if c.id == base then
      state.base_commit = c
    end
  end
  local lines = {}
  local w = 0
  for _, c in ipairs(commits) do
    w = math.max(w, #c.short)
  end
  for _, c in ipairs(commits) do
    lines[#lines + 1] = ("pick   %-" .. w .. "s  %s"):format(c.short, c.subject or "(no description)")
  end
  vim.list_extend(lines, {
    "",
    "# Newest first, like the graph. Move lines with J K (or dd p), and start each",
    "# with pick, reword, edit, squash, fixup or drop (gp gr ge gs gf gd set them).",
    "# reword: change the subject right on its line, or leave it for an editor.",
    "# squash joins both messages; fixup keeps the one below. A deleted line is dropped.",
    "# :w or <C-s> applies it all, q cancels, u undoes it after.",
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
    .. table.concat({ k("J/K", "move"), k("gp gr ge gs gf gd", "verb"), k("<C-s>", "apply"), k("q", "cancel") }, "  ")
  -- The preview, on the right.
  local pbuf = api.nvim_create_buf(false, true)
  state.preview_buf = pbuf
  vim.bo[pbuf].bufhidden = "wipe"
  state.preview_win = api.nvim_open_win(pbuf, false, { split = "right", win = state.win })
  api.nvim_win_set_width(state.preview_win, math.floor(vim.o.columns * 0.45))
  for opt, val in pairs({ number = false, relativenumber = false, signcolumn = "no", wrap = false, cursorline = false, winfixheight = true }) do
    vim.wo[state.preview_win][opt] = val
  end
  vim.wo[state.preview_win].winbar = "%#RiftWinbarRev# result %#RiftWinbarSep#│ %#RiftDim#preview, nothing changed yet"
  api.nvim_set_current_win(state.win)
  -- Keep the graph's hint bar at the very bottom, under the plan.
  require("rift.hintbar").to_bottom()
  -- Highlight the verbs and hashes.
  vim.api.nvim_buf_call(buf, function()
    vim.cmd([[syntax match RiftPlanPick /^\s*\(pick\|p\)\>/
      syntax match RiftPlanDrop /^\s*\(drop\|d\)\>/
      syntax match RiftPlanFixup /^\s*\(fixup\|f\|squash\|s\)\>/
      syntax match RiftPlanReword /^\s*\(reword\|r\|edit\|e\)\>/
      syntax match RiftHash /\%(^\s*\a\+\s\+\)\@<=\w\+/
      syntax match RiftDim /^#.*/
      highlight default link RiftPlanPick RiftAdded
      highlight default link RiftPlanDrop RiftRemoved
      highlight default link RiftPlanFixup RiftAccent
      highlight default link RiftPlanReword RiftStatusM]])
  end)
  local map = { buffer = buf, silent = true, nowait = true }
  for _, key in ipairs({ "<C-j>", "J" }) do
    vim.keymap.set("n", key, function()
      move(state, 1)
    end, map)
  end
  for _, key in ipairs({ "<C-k>", "K" }) do
    vim.keymap.set("n", key, function()
      move(state, -1)
    end, map)
  end
  for key, verb in pairs({ gp = "pick", gr = "reword", ge = "edit", gs = "squash", gf = "fixup", gd = "drop" }) do
    vim.keymap.set("n", key, function()
      set_verb(state, verb)
    end, map)
  end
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
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    buffer = buf,
    callback = function()
      preview(state)
    end,
  })
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        close(state)
      end)
    end,
  })
  -- Start on the commit the graph's cursor was on.
  for i, c in ipairs(commits) do
    if here and c.id == here.id then
      api.nvim_win_set_cursor(state.win, { i, 0 })
    end
  end
  preview(state)
  M.current = state
  return state
end

M._parse = parse
M._result = result

return M
