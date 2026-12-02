-- What to compare. A spec is the user's intent; `resolve` turns it into two
-- concrete commit ids (right = nil means the working copy).
--
--   { kind = "working" }                                   working copy changes
--   { kind = "range", left = "main", right = nil,          main -> working copy
--     merge_base = true }                                  (from the merge base)
--   { kind = "commit", id = "<id>", short = "kpqx", subject = "..." }
local config = require("rift.config")
local util = require("rift.util")

local M = {}

--- Split `s` on a top-level `sep` (not inside parentheses or quotes).
local function split_top(s, sep)
  local depth, quote = 0, nil
  local i = 1
  while i <= #s do
    local c = s:sub(i, i)
    if quote then
      if c == "\\" then
        i = i + 1
      elseif c == quote then
        quote = nil
      end
    elseif c == '"' or c == "'" then
      quote = c
    elseif c == "(" then
      depth = depth + 1
    elseif c == ")" then
      depth = depth - 1
    elseif depth == 0 and s:sub(i, i + #sep - 1) == sep then
      -- "..." must not be read as ".." followed by "."
      if not (sep == ".." and s:sub(i + 2, i + 2) == ".") then
        return s:sub(1, i - 1), s:sub(i + #sep)
      end
      i = i + 2
    end
    i = i + 1
  end
end

local function nonempty(s)
  s = s and vim.trim(s) or ""
  return s ~= "" and s or nil
end

--- Parse :Rift arguments.
---   ""          working copy changes
---   "A"         A -> working copy
---   "A..B"      A -> B          (either side may be omitted: working copy)
---   "A...B"     merge-base(A, B) -> B
---   "A B"       A -> B
---@param args string|string[]
function M.parse(args)
  if type(args) == "table" then
    args = table.concat(args, " ")
  end
  args = vim.trim(args or "")
  if args == "" or args == "@" then
    -- "@" is HEAD in git and the working copy in jj: either way, the plain
    -- working-copy diff (the empty string opens the status view in :Rift).
    return { kind = "working" }
  end
  local l, r = split_top(args, "...")
  if l then
    return { kind = "range", left = nonempty(l) or "HEAD", right = nonempty(r), merge_base = true }
  end
  l, r = split_top(args, "..")
  if l then
    return { kind = "range", left = nonempty(l) or "HEAD", right = nonempty(r), merge_base = false }
  end
  local a, b = args:match("^(%S+)%s+(%S+)$")
  if a then
    return { kind = "range", left = a, right = b, merge_base = false }
  end
  return { kind = "range", left = args, merge_base = false }
end

local function wc_label(a)
  return a.kind == "jj" and "@ working copy" or "working tree"
end

--- Resolve a spec to commit ids. Runs in a coroutine.
---@return table? resolved, string? err
function M.resolve(a, spec)
  local ok, err
  local early -- jj: a range's sides resolve while the snapshot runs (each call costs)
  if a.kind == "jj" and spec.kind == "range" then
    local res = util.all({
      function()
        return { a:snapshot() }
      end,
      function()
        return { a:resolve(spec.left, { moves = true }) }
      end,
      function()
        return spec.right and { a:resolve(spec.right, { moves = true }) } or {}
      end,
    })
    ok, err = (res[1] or {})[1], (res[1] or {})[2]
    early = { res[2] or {}, res[3] or {} }
  else
    ok, err = a:snapshot()
  end
  if not ok then
    return nil, err
  end
  local r = { spec = spec, wc_label = wc_label(a) }
  if spec.kind == "working" then
    r.left = a:working_base()
    r.right = nil
    r.left_label = a.kind == "jj" and "@-" or "HEAD"
    r.right_label = r.wc_label
    r.title = { { a.kind == "jj" and "@-" or "HEAD", "RiftRev" }, { " → ", "RiftArrow" }, { r.wc_label, "RiftRev" } }
  elseif spec.kind == "range" then
    -- Both sides resolve at once. A side that is @ or above it resolves again now
    -- that the snapshot has rewritten those commits.
    local revs = { spec.left, spec.right }
    local function side(i)
      local e = early and early[i]
      if e and e[3] == "wc" then
        return { a.wc } -- it was @: the snapshot's @ now
      end
      return (e and not e[3]) and e or { a:resolve(revs[i]) }
    end
    local res = util.all({
      function()
        return side(1)
      end,
      function()
        return revs[2] and side(2) or {}
      end,
    })
    local left, lerr = (res[1] or {})[1], (res[1] or {})[2]
    if not left then
      return nil, lerr
    end
    local right
    if spec.right then
      local rerr
      right, rerr = (res[2] or {})[1], (res[2] or {})[2]
      if not right then
        return nil, rerr
      end
      if a.kind == "jj" and right == a.wc then
        right = nil -- @ is the working copy: keep that side editable
      end
    end
    r.base_toggle = true
    if spec.merge_base then
      local mb, merr = a:merge_base(left, right)
      if not mb then
        return nil, merr
      end
      r.merge_base = mb
      left = mb
    end
    r.left, r.right = left, right
    local lname = spec.left_name or spec.left
    local rname = spec.right_name or spec.right
    r.left_label = lname
    r.right_label = rname or r.wc_label
    r.title = {
      { lname, "RiftRev" },
      { " → ", "RiftArrow" },
      { rname or (a.kind == "jj" and "@" or "working tree"), "RiftRev" },
    }
    if not spec.right and a.kind == "jj" then
      r.title[#r.title + 1] = { " working copy", "RiftDim" }
    end
  elseif spec.kind == "commit" then
    r.left = a:parent(spec.id)
    r.right = (a.kind == "jj" and spec.id == a.wc) and nil or spec.id
    r.left_label = (spec.short or a:short(spec.id)) .. "^"
    r.right_label = spec.short or a:short(spec.id)
    r.title = { { spec.short or a:short(spec.id), "RiftHash" }, { " " .. (spec.subject or ""), "RiftFile" } }
    r.commit = spec
  else
    return nil, "unknown spec kind " .. tostring(spec.kind)
  end
  -- The commit that "right" stands for, used to list the commits in range.
  r.head = r.right or a:head()
  return r
end

--- A short human description, for notifications and the statusline.
function M.describe(resolved)
  local parts = {}
  for _, chunk in ipairs(resolved.title or {}) do
    parts[#parts + 1] = chunk[1]
  end
  return table.concat(parts)
end

M._split_top = split_top
M.default_merge_base = function()
  return config.options.merge_base
end

return M
