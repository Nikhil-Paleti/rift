-- Hunk math for staging, unstaging, squashing and discarding a selection.
--
-- Everything works on two line lists, `from` and `to`. `apply` returns `from`
-- with the selected hunks of the from→to diff applied, so the same function
-- stages (index → worktree), unstages (index → HEAD), discards (worktree →
-- index) and squashes into a parent (parent → working copy).
--
-- A selection is a line range on one side ("from" or "to"). A hunk it touches
-- is applied whole, except a pure addition or deletion, where only the
-- selected lines move. That matches what you see side by side: inside a block
-- of new lines you pick lines; a changed block goes as one.
local M = {}

local function text(lines)
  if #lines == 0 then
    return ""
  end
  return table.concat(lines, "\n") .. "\n"
end

--- Hunks of the from→to diff: { fs, fc, ts, tc } (vim.diff indices).
function M.diff(from, to)
  local ok, res = pcall(vim.diff, text(from), text(to), { result_type = "indices", algorithm = "histogram" })
  return ok and res or {}
end

--- Lines a hunk covers on `side`, as a closed range; pure hunks on the other
--- side cover the gap where their lines go.
local function span(h, side)
  local s, c = h[1], h[2]
  if side == "to" then
    s, c = h[3], h[4]
  end
  if c == 0 then
    return s, s + 1, true
  end
  return s, s + c - 1, false
end

--- Which hunks a selection touches. Returns a list of { hunk, pick } where
--- pick is true (whole hunk) or a set of line numbers on the selected side.
function M.select(hunks, side, l1, l2)
  if l1 > l2 then
    l1, l2 = l2, l1
  end
  local out = {}
  for _, h in ipairs(hunks) do
    local s, e, gap = span(h, side)
    if s <= l2 and e >= l1 then
      local pick = true
      local this_count = side == "to" and h[4] or h[2]
      local other_count = side == "to" and h[2] or h[4]
      -- A pure block on the selected side: take just the selected lines.
      if not gap and other_count == 0 and (l1 > s or l2 < e) then
        pick = {}
        for l = math.max(s, l1), math.min(e, l2) do
          pick[l] = true
        end
      end
      if this_count > 0 or other_count > 0 then
        out[#out + 1] = { hunk = h, pick = pick, side = side }
      end
    end
  end
  return out
end

--- `from` with the chosen hunks applied (moved toward `to`).
---@param chosen table[] from M.select
function M.apply(from, to, chosen)
  local by_hunk = {}
  for _, c in ipairs(chosen) do
    by_hunk[c.hunk] = c
  end
  local hunks = M.diff(from, to)
  -- `chosen` came from an earlier diff of the same texts; match by position.
  local function find(h)
    for k, c in pairs(by_hunk) do
      if k[1] == h[1] and k[2] == h[2] and k[3] == h[3] and k[4] == h[4] then
        return c
      end
    end
  end
  local out, fi = {}, 1
  for _, h in ipairs(hunks) do
    local fs, fc, ts, tc = h[1], h[2], h[3], h[4]
    local first = fc > 0 and fs or fs + 1
    while fi < first do
      out[#out + 1] = from[fi]
      fi = fi + 1
    end
    local c = find(h)
    if not c then
      for i = fs, fs + fc - 1 do
        out[#out + 1] = from[i]
      end
    elseif c.pick == true then
      for i = ts, ts + tc - 1 do
        out[#out + 1] = to[i]
      end
    elseif fc == 0 then
      -- Part of an added block (selected on the "to" side).
      for i = ts, ts + tc - 1 do
        if c.pick[i] then
          out[#out + 1] = to[i]
        end
      end
    else
      -- Part of a removed block (selected on the "from" side): drop only those.
      for i = fs, fs + fc - 1 do
        if not c.pick[i] then
          out[#out + 1] = from[i]
        end
      end
    end
    if fc > 0 then
      fi = fs + fc
    end
  end
  while fi <= #from do
    out[#out + 1] = from[fi]
    fi = fi + 1
  end
  return out
end

--- One call: apply the hunks of from→to that the selection [l1, l2] on
--- `side` touches. Returns the new lines and how many hunks moved.
function M.move(from, to, side, l1, l2)
  local chosen = M.select(M.diff(from, to), side, l1, l2)
  if #chosen == 0 then
    return nil, 0
  end
  return M.apply(from, to, chosen), #chosen
end

M._text = text

return M
