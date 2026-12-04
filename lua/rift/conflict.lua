-- Conflict resolution: a conflicted file opens in three panes, ours | the
-- result you edit (your real file) | theirs. co / ct / cb / c0 take a side for
-- the conflict under the cursor, ]x / [x move between conflicts (and on to the
-- next conflicted file), gr marks the file resolved.
--
-- Both panes are worked out from the markers in the file itself, so they agree
-- with the result everywhere but the conflicts and the diff folds the rest away.
-- That works the same for git (merge, diff3, zdiff3 markers) and jj (diff,
-- snapshot and git markers), whatever side a jj conflict has.
local api = vim.api
local util = require("rift.util")
local config = require("rift.config")

local M = {}

M.ns = api.nvim_create_namespace("rift_conflict")

-- Parsing ------------------------------------------------------------------------------

local MARKER_CHARS = { ["|"] = true, ["="] = true, ["%"] = true, ["+"] = true, ["-"] = true, ["\\"] = true, [">"] = true }

--- A marker line for a conflict opened with `n` `<`s: its char and label, or nil.
local function marker(l, n)
  local c = l:sub(1, 1)
  if not MARKER_CHARS[c] or l:sub(1, n) ~= c:rep(n) then
    return nil
  end
  local nx = l:sub(n + 1, n + 1)
  if nx ~= "" and nx ~= " " then
    return nil
  end
  return c, vim.trim(l:sub(n + 2))
end

--- A short name for a jj section label. Older jj writes "Contents of side #2";
--- newer jj names the commit: `ptmuyvqs a0ac0412 "f1" (rebased revision)`, which
--- becomes `ptmuyvqs "f1"`.
local function side_name(label)
  local n = label:match("side #(%d+)")
  if n then
    return "side #" .. n
  end
  label = label:gsub("^diff from:%s*", ""):gsub("^to:%s*", "")
  local change, desc = label:match('^(%w+) %x+ (".*") %(.*%)$')
  if not change then
    change, desc = label:match('^(%w+) %x+ (".*")$')
  end
  return change and (change .. " " .. desc) or label
end

--- The conflicts in `lines`:
--- { start, stop (1-based, the marker lines), sides = { { label, lines } }, base?, style }.
function M.parse(lines)
  local out = {}
  local i = 1
  while i <= #lines do
    local open = lines[i]:match("^(<<<<<<<+)")
    local after = open and lines[i]:sub(#open + 1, #open + 1)
    if open and (after == "" or after == " ") then
      local n = #open
      local c = { start = i, sides = {}, style = "jj", headers = {}, hl = {} }
      local open_label = vim.trim(lines[i]:sub(n + 2))
      local cur -- { kind = "side" | "diff" | "base", label, lines, base? }
      local function section(kind, label)
        cur = { kind = kind, label = label, lines = {}, base = kind == "diff" and {} or nil }
        if kind == "base" then
          c.base = cur.lines
        else
          c.sides[#c.sides + 1] = cur
        end
      end
      local j = i + 1
      while j <= #lines do
        local l = lines[j]
        local m, label = marker(l, n)
        if m == ">" then
          c.stop = j
          if c.style == "git" and c.sides[2] then
            c.sides[2].label = label
          end
          break
        elseif m then
          c.headers[#c.headers + 1] = j
          if m == "%" then
            section("diff", side_name(label))
          elseif m == "\\" then
            -- jj's second header line of a diff section ("to: ..."): the side the diff
            -- produces, so it names the section.
            if cur and cur.kind == "diff" and label ~= "" then
              cur.label = side_name(label)
            end
          elseif m == "+" then
            section("side", side_name(label))
          elseif m == "-" then
            section("base", label)
          elseif m == "|" then
            c.style = "git"
            if #c.sides == 0 then
              section("side", open_label)
            end
            section("base", label)
          elseif m == "=" then
            c.style = "git"
            if #c.sides == 0 then
              section("side", open_label)
            end
            section("side", "")
          end
        else
          if not cur then
            c.style = "git"
            section("side", open_label)
          end
          c.hl[j] = (cur.kind == "base" or (cur.kind == "diff" and l:sub(1, 1) == "-")) and "RiftConflictBase" or (cur == c.sides[1] and "RiftConflictOurs" or "RiftConflictTheirs")
          if cur.kind == "diff" then
            local ch, rest = l:sub(1, 1), l:sub(2)
            if ch == "+" then
              table.insert(cur.lines, rest)
            elseif ch == "-" then
              table.insert(cur.base, rest)
            else
              table.insert(cur.lines, ch == " " and rest or l)
              table.insert(cur.base, ch == " " and rest or l)
            end
          else
            table.insert(cur.lines, l)
          end
        end
        j = j + 1
      end
      if c.stop and #c.sides > 0 then
        for k, s in ipairs(c.sides) do
          if c.style == "jj" and s.label == "" then
            s.label = "side #" .. k
          end
        end
        out[#out + 1] = c
        i = c.stop
      end
    end
    i = i + 1
  end
  return out
end

--- What a conflict becomes for each choice.
function M.choice(c, how)
  if how == "ours" then
    return vim.list_extend({}, c.sides[1].lines)
  elseif how == "theirs" then
    return vim.list_extend({}, (c.sides[2] or c.sides[1]).lines)
  elseif how == "both" then
    local out = {}
    for _, s in ipairs(c.sides) do
      vim.list_extend(out, s.lines)
    end
    return out
  end
  return {}
end

--- `lines` with every conflict replaced by `how` (for the side panes).
function M.resolve_all(lines, cs, how)
  local out, i = {}, 1
  for _, c in ipairs(cs) do
    vim.list_extend(out, lines, i, c.start - 1)
    vim.list_extend(out, M.choice(c, how))
    i = c.stop + 1
  end
  vim.list_extend(out, lines, i, #lines)
  return out
end

--- The number of conflicts in the file at `abs` (0 when it can't be read).
function M.count_file(abs)
  local ok, lines = pcall(vim.fn.readfile, abs)
  if not ok then
    return 0
  end
  return #M.parse(lines)
end

-- The three panes ----------------------------------------------------------------------

local winbar = util.winbar

local function short_label(label, max)
  label = label or ""
  if vim.fn.strchars(label) > max then
    label = vim.fn.strcharpart(label, 0, max - 1) .. "…"
  end
  return label
end

--- Labels for the two side panes.
local function labels(a, cs, st)
  local c = cs[1]
  if a.kind == "jj" then
    local s1 = c and c.sides[1].label or "side #1"
    local s2 = c and c.sides[2] and c.sides[2].label or "side #2"
    return short_label(s1, 40), short_label(s2, 40)
  end
  local ours = c and c.sides[1].label or "HEAD"
  local theirs = c and c.sides[2] and c.sides[2].label or "theirs"
  if st and st.kind == "rebase" then
    -- In a rebase git's "ours" is where you're rebasing onto.
    return "ours · " .. short_label(ours, 24), "theirs · " .. short_label(theirs, 28)
  end
  return "ours · " .. short_label(ours, 24), "theirs · " .. short_label(theirs, 28)
end

local function find(view, path)
  for i, f in ipairs(view.files or {}) do
    if f.section == "conflicts" and f.path == path then
      return i, f
    end
  end
end

--- The conflicted file the result window shows, if the view is on one.
local function current(view)
  local c = view.conflict
  if not (c and view.mode == "status" and api.nvim_buf_is_valid(c.buf)) then
    return nil
  end
  if not (view.wins.theirs and api.nvim_win_is_valid(view.wins.theirs) and api.nvim_win_get_buf(view.wins.right) == c.buf) then
    return nil
  end
  return c
end

local HINT = {
  { "co", "ours" },
  { "ct", "theirs" },
  { "cb", "both" },
  { "c0", "neither" },
}

--- Highlights and the key hint on each conflict in the result buffer.
local function decorate(buf, cs)
  api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  local n = api.nvim_buf_line_count(buf)
  local function line(l, hl)
    if l >= 1 and l <= n then
      api.nvim_buf_set_extmark(buf, M.ns, l - 1, 0, { line_hl_group = hl, priority = 200 })
    end
  end
  for k, c in ipairs(cs) do
    line(c.start, "RiftConflictMarker")
    line(c.stop, "RiftConflictMarker")
    for _, h in ipairs(c.headers) do
      line(h, "RiftConflictMarker")
    end
    for l, hl in pairs(c.hl) do
      line(l, hl)
    end
    local virt = { { "  " } }
    for hi, h in ipairs(HINT) do
      if hi > 1 then
        virt[#virt + 1] = { "  " }
      end
      vim.list_extend(virt, { { h[1], "RiftKey" }, { " " .. h[2], "RiftDim" } })
    end
    virt[#virt + 1] = { ("   %d of %d"):format(k, #cs), "RiftDim" }
    api.nvim_buf_set_extmark(buf, M.ns, c.start - 1, 0, { virt_text = virt, virt_text_pos = "eol", priority = 200 })
  end
end

local function result_bar(c, n)
  return winbar("result", c.path, n > 0 and (n .. (n == 1 and " conflict" or " conflicts")) or "resolved · gr")
end

--- Recompute the side panes and highlights after the result changed.
function M.update(view)
  local c = current(view)
  if not c then
    return
  end
  local lines = api.nvim_buf_get_lines(c.buf, 0, -1, false)
  local cs = M.parse(lines)
  c.conflicts = cs
  view:text_buf("conflict/ours/" .. c.path, c.path, M.resolve_all(lines, cs, "ours"))
  view:text_buf("conflict/theirs/" .. c.path, c.path, M.resolve_all(lines, cs, "theirs"))
  decorate(c.buf, cs)
  vim.wo[view.wins.right].winbar = result_bar(c, #cs)
  local _, f = find(view, c.path)
  if f and f.conflicts ~= #cs then
    f.conflicts = #cs
    view:render()
  end
  pcall(api.nvim_win_call, view.wins.right, function()
    vim.cmd("diffupdate")
  end)
end

local function jump(view, _cs, lnum)
  local R = view.wins.right
  api.nvim_win_set_cursor(R, { lnum, 0 })
  api.nvim_win_call(R, function()
    pcall(vim.cmd, "normal! zvzz")
  end)
end

--- Install the conflict keys and the change watcher on your file (once).
local function attach(view, buf)
  view.conflict_attached = view.conflict_attached or {}
  if view.conflict_attached[buf] then
    return
  end
  view.conflict_attached[buf] = true
  for lhs, action in pairs(config.options.keymaps.conflict or {}) do
    if action then
      view:map_buf(buf, "n", lhs, function()
        local v = require("rift.view").get()
        local c = v and current(v)
        if c and c.buf == buf and (#(c.conflicts or {}) > 0 or action == "mark_resolved" or action == "next_conflict" or action == "prev_conflict") then
          M.actions[action][2](v)
        else
          api.nvim_feedkeys(vim.keycode(lhs), "n", false)
        end
      end, true, "rift: " .. action)
    end
  end
  local update = util.debounce(120, function()
    if view:valid() then
      M.update(view)
    end
  end)
  api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = view.augroup,
    buffer = buf,
    callback = function()
      if current(view) then
        update()
      end
    end,
  })
end

--- Open conflicted file `f` of the status view in three panes.
function M.open(view, f, opts)
  opts = opts or {}
  local a = view.adapter
  local buf = view:real_buf(f.path)
  -- The file may have changed on disk since the buffer was loaded (a rebase or
  -- jj checking out the conflicted change).
  api.nvim_buf_call(buf, function()
    pcall(vim.cmd, "silent! checktime")
  end)
  local lines = api.nvim_buf_get_lines(buf, 0, -1, false)
  local cs = M.parse(lines)
  local st = view.status_info and view.status_info.state
  local lo, lt = labels(a, cs, st)
  local obuf = view:text_buf("conflict/ours/" .. f.path, f.path, M.resolve_all(lines, cs, "ours"))
  local tbuf = view:text_buf("conflict/theirs/" .. f.path, f.path, M.resolve_all(lines, cs, "theirs"))
  view.conflict = { buf = buf, path = f.path, conflicts = cs }
  attach(view, buf)
  local same = view:set_merge(obuf, buf, tbuf, winbar(lo, f.path), result_bar(view.conflict, #cs), winbar(lt, f.path), opts)
  decorate(buf, cs)
  if not same and cs[1] then
    local R = view.wins.right
    api.nvim_win_call(R, function()
      api.nvim_win_set_cursor(R, { cs[1].start, 0 })
      pcall(vim.cmd, "normal! zvzz")
    end)
  end
end

-- Actions --------------------------------------------------------------------------------

local function at_cursor(cs, lnum)
  for k, c in ipairs(cs) do
    if lnum >= c.start and lnum <= c.stop then
      return c, k
    end
  end
end

local function take(view, how)
  local c = current(view)
  if not c then
    return
  end
  local R = view.wins.right
  local cs = M.parse(api.nvim_buf_get_lines(c.buf, 0, -1, false))
  local lnum = api.nvim_win_get_cursor(R)[1]
  local hit, k = at_cursor(cs, lnum)
  if not hit then
    return util.notify("not on a conflict · ]x jumps to the next one")
  end
  local new = M.choice(hit, how)
  api.nvim_buf_set_lines(c.buf, hit.start - 1, hit.stop, false, new)
  M.update(view)
  local left = c.conflicts
  if #left == 0 then
    api.nvim_win_set_cursor(R, { math.max(1, math.min(hit.start, api.nvim_buf_line_count(c.buf))), 0 })
    return util.notify(("no conflicts left in %s · gr marks it resolved"):format(util.basename(c.path)))
  end
  local nxt = left[k] or left[1]
  jump(view, left, nxt.start)
end

--- ]x / [x: the next or previous conflict, then on to the next conflicted file.
function M.step(view, dir)
  local c = current(view)
  if not c then
    -- Not on a conflict yet: open the first conflicted file.
    for i, f in ipairs(view.files or {}) do
      if f.section == "conflicts" then
        return require("rift.status").open_file(view, i)
      end
    end
    return util.notify("no conflicts")
  end
  local cs = M.parse(api.nvim_buf_get_lines(c.buf, 0, -1, false))
  local lnum = api.nvim_win_get_cursor(view.wins.right)[1]
  if dir > 0 then
    for _, x in ipairs(cs) do
      if x.start > lnum then
        return jump(view, cs, x.start)
      end
    end
  else
    for k = #cs, 1, -1 do
      if cs[k].stop < lnum then
        return jump(view, cs, cs[k].start)
      end
    end
  end
  -- Past the last one here: the next (or previous) conflicted file.
  local list = {}
  for i, f in ipairs(view.files or {}) do
    if f.section == "conflicts" then
      list[#list + 1] = i
    end
  end
  local here = find(view, c.path)
  for k, idx in ipairs(list) do
    if idx == here then
      local other = list[k + dir]
      if other then
        view.current = other
        return require("rift.status").open_file(view, other)
      end
    end
  end
  util.notify(#cs > 0 and (dir > 0 and "that's the last conflict" or "that's the first conflict") or "no conflicts left here · gr marks it resolved")
end

local function save(buf)
  if vim.bo[buf].modified then
    api.nvim_buf_call(buf, function()
      vim.cmd("silent write")
    end)
  end
end

--- gr: mark the file resolved. git: git add (then continue a rebase once no
--- conflicted file is left). jj: save it; jj sees the markers gone.
function M.mark_resolved(view, path)
  local a = view.adapter
  local c = current(view)
  path = path or (c and c.path)
  if not path then
    return util.notify("open a conflicted file first")
  end
  local buf = c and c.path == path and c.buf or nil
  util.spawn(function()
    local n
    if buf then
      save(buf)
      n = #M.parse(api.nvim_buf_get_lines(buf, 0, -1, false))
    else
      n = M.count_file(util.join(a.root, path))
    end
    local name = util.basename(path)
    if a.kind == "jj" then
      local res = a:run({ "resolve", "--list", "-r", "@" }, true)
      local still = false
      for _, l in ipairs(util.lines(res.stdout)) do
        if l:match("^(%S+)") == path then
          still = true
        end
      end
      if still then
        util.warn(("%s still has %d %s: jj keeps it conflicted until the markers are gone"):format(name, n, n == 1 and "conflict" or "conflicts"))
      else
        local left = #util.lines(res.stdout)
        util.notify(("resolved %s%s"):format(name, left == 0 and " · no conflicts left in @" or (" · " .. left .. " to go")))
      end
      return M.after(view, not still and path or nil)
    end
    if n > 0 and not require("rift.ops").confirm(("%s still has %d conflict %s. Mark it resolved anyway?"):format(name, n, n == 1 and "marker block" or "marker blocks")) then
      return
    end
    local res = a:run({ "add", "--", path })
    if res.code ~= 0 then
      return util.warn("couldn't mark " .. name .. " resolved: " .. util.first_line(res.stderr))
    end
    local left = #util.lines(a:run({ "diff", "--name-only", "--diff-filter=U" }).stdout)
    if left > 0 then
      util.notify(("resolved %s · %d to go"):format(name, left))
      return M.after(view, path)
    end
    local ops = require("rift.ops")
    local st = ops.state(a)
    if st and st.kind == "rebase" then
      util.notify("resolved " .. name .. " · no conflicts left, continuing the rebase")
      return ops.finish(a)
    end
    local merging = a:run({ "rev-parse", "-q", "--verify", "MERGE_HEAD" }).code == 0
    util.notify(("resolved %s · no conflicts left%s"):format(name, merging and ", c commits the merge" or ""))
    M.after(view)
  end)
end

--- The conflicted file to show once `path` is resolved: the next one, else the previous.
local function next_conflict(view, path)
  local list = {}
  for _, f in ipairs(view.files or {}) do
    if f.section == "conflicts" then
      list[#list + 1] = f.path
    end
  end
  for k, p in ipairs(list) do
    if p == path then
      return list[k + 1] or list[k - 1]
    end
  end
end

function M.after(view, path)
  pcall(vim.cmd, "checktime")
  local nxt = path and next_conflict(view, path)
  require("rift.status").load(view, nxt and { keep = true, path = nxt } or { keep = true })
end

local function on(fn)
  return function(view)
    if not current(view) then
      return util.notify("open a conflicted file first")
    end
    fn(view)
  end
end

M.actions = {
  ours = { "take ours for the conflict under the cursor", on(function(v) take(v, "ours") end) },
  theirs = { "take theirs", on(function(v) take(v, "theirs") end) },
  both = { "take both, ours first", on(function(v) take(v, "both") end) },
  none = { "take neither", on(function(v) take(v, "none") end) },
  next_conflict = { "next conflict (then the next file)", function(v) M.step(v, 1) end },
  prev_conflict = { "previous conflict", function(v) M.step(v, -1) end },
  mark_resolved = { util.by_kind("mark the file resolved (git add)", "mark the file resolved (save)"), function(v) M.mark_resolved(v) end },
}

return M
