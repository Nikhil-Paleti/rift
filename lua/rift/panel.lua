-- Renders the side panel: the file tree (compare mode) or the commit list
-- (history mode). Rendering is pure: it reads view state and writes the
-- panel buffer, recording what each line stands for in `view.line_map`.
local icons = require("rift.icons")
local util = require("rift.util")

local M = {}
local ns = vim.api.nvim_create_namespace("rift_panel")
M.ns = ns

-- Line builder ------------------------------------------------------------

local Builder = {}
Builder.__index = Builder

local function builder()
  return setmetatable({ lines = {}, marks = {}, map = {} }, Builder)
end

--- Add a line made of { text, hl } chunks. `right` chunks are right-aligned.
function Builder:add(chunks, item, opts)
  local text, col = {}, 0
  local row = #self.lines
  for _, c in ipairs(chunks) do
    local s = c[1] or ""
    if s ~= "" then
      text[#text + 1] = s
      if c[2] then
        self.marks[#self.marks + 1] = { row, col, col + #s, c[2] }
      end
      col = col + #s
    end
  end
  self.lines[#self.lines + 1] = table.concat(text)
  self.map[row + 1] = item or false
  if opts and opts.right then
    self.marks[#self.marks + 1] = { row, 0, nil, nil, opts.right }
  end
end

function Builder:blank()
  self:add({})
end

-- Tree --------------------------------------------------------------------

local function new_dir(name, path)
  return { name = name, path = path, dirs = {}, files = {} }
end

--- Build a folder tree from the file list. Returns the root node.
function M.build_tree(files, compact)
  local root = new_dir("", "")
  for i, f in ipairs(files) do
    local parts = vim.split(f.path, "/", { plain = true })
    local node = root
    for j = 1, #parts - 1 do
      local name = parts[j]
      local child = node.dirs[name]
      if not child then
        child = new_dir(name, node.path == "" and name or (node.path .. "/" .. name))
        node.dirs[name] = child
      end
      node = child
    end
    node.files[#node.files + 1] = i
  end
  local function sort_and_compact(node)
    local names = vim.tbl_keys(node.dirs)
    table.sort(names)
    node.dir_list = {}
    for _, name in ipairs(names) do
      local child = node.dirs[name]
      sort_and_compact(child)
      if compact then
        while #child.files == 0 and #child.dir_list == 1 do
          local only = child.dir_list[1]
          only.name = child.name .. "/" .. only.name
          child = only
        end
      end
      node.dir_list[#node.dir_list + 1] = child
    end
    table.sort(node.files, function(a, b)
      return util.basename(files[a].path) < util.basename(files[b].path)
    end)
  end
  sort_and_compact(root)
  return root
end

--- File indices in display order (folders first, then files, recursively).
function M.display_order(view)
  local files = view.files or {}
  if not view.tree then
    local order = {}
    for i = 1, #files do
      order[i] = i
    end
    table.sort(order, function(a, b)
      return files[a].path < files[b].path
    end)
    return order
  end
  local order = {}
  local function walk(node)
    for _, d in ipairs(node.dir_list) do
      walk(d)
    end
    for _, i in ipairs(node.files) do
      order[#order + 1] = i
    end
  end
  walk(view.tree_root)
  return order
end

-- Pieces --------------------------------------------------------------------

local STATUS_HL = {
  M = "RiftStatusM",
  A = "RiftStatusA",
  D = "RiftStatusD",
  R = "RiftStatusR",
  C = "RiftStatusC",
  ["?"] = "RiftStatusU",
  U = "RiftStatusX",
}

local function gutter(on)
  return on and { "▎", "RiftAccent" } or { " " }
end

local function counts(f)
  if f.binary then
    return { { "bin ", "RiftDim" } }
  end
  if f.status == "?" then
    return { { "new ", "RiftDim" } }
  end
  local out = {}
  if f.added and f.added > 0 then
    out[#out + 1] = { "+" .. f.added, "RiftAdded" }
  end
  if f.removed and f.removed > 0 then
    if #out > 0 then
      out[#out + 1] = { " " }
    end
    out[#out + 1] = { "−" .. f.removed, "RiftRemoved" }
  end
  if #out > 0 then
    out[#out + 1] = { " " }
  end
  return out
end

local function file_chunks(view, idx, indent, name)
  local f = view.files[idx]
  local current = view.current == idx
  local chunks = { gutter(current), { indent } }
  chunks[#chunks + 1] = { f.status, STATUS_HL[f.status] or "RiftStatusM" }
  chunks[#chunks + 1] = { " " }
  local icon, icon_hl = icons.file(f.path)
  if icon ~= "" then
    chunks[#chunks + 1] = { icon, icon_hl }
    chunks[#chunks + 1] = { " " }
  end
  if name.dir then
    chunks[#chunks + 1] = { name.dir, "RiftDim" }
  end
  chunks[#chunks + 1] = { name.base, current and "RiftCurrent" or "RiftFile" }
  if f.old_path then
    local old = util.dirname(f.old_path) == util.dirname(f.path) and util.basename(f.old_path) or f.old_path
    chunks[#chunks + 1] = { " ← " .. old, "RiftDim" }
  end
  return chunks
end

local function brand(b, _view, what)
  b:add({ { " " }, { "rift", "RiftBrandBold" }, { " · " .. what, "RiftDim" } })
end

local function dots(n, i)
  if n > 12 then
    return {}
  end
  local out = { { "  " } }
  for k = 1, n do
    out[#out + 1] = { k == i and "●" or "○", k == i and "RiftAccent" or "RiftDot" }
    if k < n then
      out[#out + 1] = { " " }
    end
  end
  return out
end

local function totals(b, view)
  if view.files and #view.files > 0 then
    local add, rem = 0, 0
    for _, f in ipairs(view.files) do
      add = add + (f.added or 0)
      rem = rem + (f.removed or 0)
    end
    local line = { { " " }, { #view.files .. (#view.files == 1 and " file" or " files"), "RiftDim" } }
    if add > 0 then
      vim.list_extend(line, { { "  " }, { "+" .. add, "RiftAdded" } })
    end
    if rem > 0 then
      vim.list_extend(line, { { " " }, { "−" .. rem, "RiftRemoved" } })
    end
    b:add(line)
  end
  b:blank()
end

local function header_compare(b, view)
  local r = view.resolved
  local a = view.adapter
  if require("rift.pr").state(view) and not (view.steps and view.steps.index) then
    require("rift.pr").header(b, view)
    return totals(b, view)
  end
  brand(b, view, a.name)
  local steps = view.steps
  if steps and steps.index then
    local c = steps.commits[steps.index]
    local line = { { " " }, { "commit ", "RiftDim" }, { tostring(steps.index), "RiftStrong" }, { " of " .. #steps.commits, "RiftDim" } }
    vim.list_extend(line, dots(#steps.commits, steps.index))
    b:add(line)
    b:add({ { " " }, { c.short or a:short(c.id), "RiftHash" }, { " " .. (c.subject or ""), "RiftFile" } })
    if c.author and c.author ~= "" then
      b:add({ { " " }, { c.author .. " · " .. (c.date or ""), "RiftDim" } })
    end
    local hint = { { " " }, { "]r", "RiftKey" }, { " newer  ", "RiftDim" }, { "[r", "RiftKey" }, { " older", "RiftDim" } }
    if steps.base_spec then
      vim.list_extend(hint, { { "  " }, { "⌫", "RiftKey" }, { " whole range", "RiftDim" } })
    end
    b:add(hint)
  elseif r then
    local title = { { " " } }
    vim.list_extend(title, r.title)
    b:add(title)
    if r.merge_base then
      b:add({ { " " }, { "from merge base ", "RiftDim" }, { a:short(r.merge_base), "RiftHash" } })
    elseif r.commit and r.commit.author then
      b:add({ { " " }, { r.commit.author .. " · " .. (r.commit.date or ""), "RiftDim" } })
    end
  end
  totals(b, view)
end

--- A file row's right side: open review threads in a PR, then +/- counts.
local function row_right(view, f)
  local right = counts(f)
  local badge = view.spec and view.spec.pr and require("rift.pr").badge(view, f)
  if badge then
    table.insert(right, 1, badge)
  end
  return right
end

local function render_files(b, view)
  local files = view.files or {}
  if view.error then
    b:add({ { " " }, { view.error, "DiagnosticError" } })
    return
  end
  if view.loading then
    b:add({ { " " }, { "Loading…", "RiftDim" } })
    return
  end
  if #files == 0 then
    b:add({ { " " }, { "No changes", "RiftDim" } })
    return
  end
  if not view.tree then
    for _, idx in ipairs(view.order) do
      local f = files[idx]
      local dir = util.dirname(f.path)
      local chunks = file_chunks(view, idx, " ", { dir = dir ~= "" and (dir .. "/") or nil, base = util.basename(f.path) })
      b:add(chunks, { kind = "file", idx = idx }, { right = row_right(view, f) })
    end
    return
  end
  local function walk(node, depth)
    for _, d in ipairs(node.dir_list) do
      local open = not view.collapsed[d.path]
      local indent = string.rep("  ", depth)
      b:add({
        { " " },
        { indent },
        { icons.folder(open), "RiftChevron" },
        { " " },
        { d.name, "RiftDir" },
      }, { kind = "dir", path = d.path, depth = depth })
      if open then
        walk(d, depth + 1)
      end
    end
    for _, idx in ipairs(node.files) do
      local indent = string.rep("  ", depth) .. "  "
      b:add(
        file_chunks(view, idx, indent, { base = util.basename(view.files[idx].path) }),
        { kind = "file", idx = idx, depth = depth },
        { right = row_right(view, view.files[idx]) }
      )
    end
  end
  walk(view.tree_root, 0)
end

local function render_history(b, view)
  local h = view.history
  brand(b, view, "history")
  local icon, icon_hl = icons.file(h.path)
  local line = { { " " } }
  if icon ~= "" then
    vim.list_extend(line, { { icon, icon_hl }, { " " } })
  end
  line[#line + 1] = { h.path, "RiftPath" }
  b:add(line)
  if h.entries then
    local n = #h.entries
    local info = h.info or {}
    local scope = info.base and (" since " .. info.trunk) or ""
    local follow = view.adapter.kind == "git" and " · follows renames" or ""
    b:add({ { " " }, { n .. (n == 1 and " commit" or " commits") .. scope .. follow, "RiftDim" } })
    if info.base then
      b:add({ { " " }, { "W", "RiftKey" }, { " all history", "RiftDim" } })
    elseif info.all and view.history_all then
      b:add({ { " " }, { "W", "RiftKey" }, { " this branch only", "RiftDim" } })
    end
  end
  b:blank()
  if view.error then
    b:add({ { " " }, { view.error, "DiagnosticError" } })
    return
  end
  if not h.entries then
    b:add({ { " " }, { "Loading…", "RiftDim" } })
    return
  end
  if #h.entries == 0 then
    local info = h.info or {}
    b:add({ { " " }, { info.base and ("No commits since " .. info.trunk .. " touch this file") or "No commits touch this file", "RiftDim" } })
    return
  end
  for i, e in ipairs(h.entries) do
    local current = view.current == i
    local sym = e.worktree and "@" or (current and "●" or "○")
    local chunks = {
      gutter(current),
      { sym, current and "RiftAccent" or "RiftDot" },
      { " " },
    }
    if e.short and e.short ~= "" then
      vim.list_extend(chunks, { { e.short, "RiftHash" }, { " " } })
    end
    if e.status == "R" or e.status == "A" then
      vim.list_extend(chunks, { { e.status, STATUS_HL[e.status] }, { " " } })
    end
    chunks[#chunks + 1] = { e.worktree and "Working copy" or e.subject or "", current and "RiftCurrent" or "RiftFile" }
    local date = e.date and e.date ~= "" and util.short_ago(e.date)
    b:add(chunks, { kind = "entry", idx = i }, { right = date and { { date .. " ", "RiftDim" } } or nil })
  end
end

-- Public ------------------------------------------------------------------------

M.builder = builder

--- Write a builder's lines and highlights into `buf`.
function M.write(buf, b, namespace)
  namespace = namespace or ns
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, b.lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, namespace, 0, -1)
  for _, m in ipairs(b.marks) do
    local row, s, e, hl, right = m[1], m[2], m[3], m[4], m[5]
    if right then
      if #right > 0 then
        vim.api.nvim_buf_set_extmark(buf, namespace, row, 0, { virt_text = right, virt_text_pos = "right_align", hl_mode = "combine" })
      end
    else
      vim.api.nvim_buf_set_extmark(buf, namespace, row, s, { end_col = e, hl_group = hl })
    end
  end
end

M.STATUS_HL = STATUS_HL
M.counts = counts

--- The hint bar's keys (statusline format) for window `win` of `view`.
function M.hints(view, win)
  if view.mode == "status" then
    return require("rift.status").hints(view, win)
  end
  local function k(key, text)
    return "%#RiftKey#" .. key .. "%#RiftDim# " .. text
  end
  if view.mode == "history" then
    return " " .. table.concat({ k("?", "keys"), k("O", "whole commit"), k("[r", "older"), k("]r", "newer") }, "  ")
  end
  if require("rift.pr").state(view) then
    return require("rift.pr").winbar(view)
  end
  return " " .. table.concat({ k("?", "keys"), k("p", "pick"), k("m", "base"), k("]r", "commits") }, "  ")
end

function M.render(view)
  local buf = view.panel_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local b = builder()
  if view.mode == "status" then
    require("rift.status").render_panel(b, view)
  elseif view.mode == "history" then
    render_history(b, view)
  else
    header_compare(b, view)
    render_files(b, view)
  end
  M.write(buf, b)
  view.line_map = b.map
  -- Keys live in the hint bar at the bottom, not over the panel.
  local win = view.wins and view.wins.panel
  if win and vim.api.nvim_win_is_valid(win) then
    vim.wo[win].winbar = ""
  end
  view:update_hints()
end

--- Line number (1-based) showing file/entry `idx`, if visible.
function M.line_of(view, idx)
  for lnum, item in pairs(view.line_map or {}) do
    if item and (item.kind == "file" or item.kind == "entry") and item.idx == idx then
      return lnum
    end
  end
end

return M
