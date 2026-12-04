-- The status view (:Rift with no arguments): what you've changed, in
-- sections, with staging (git) or squash / split / move (jj) of whole files,
-- hunks or selected lines, and the commit editor.
--
-- It is a rift view in "status" mode: the panel lists the sections and the
-- diff windows show the file under the cursor. For git, an unstaged file is
-- index → working tree and a staged file is HEAD → index; for jj, a file in @
-- is @- → @.
local api = vim.api
local config = require("rift.config")
local util = require("rift.util")
local panel = require("rift.panel")
local ops = require("rift.ops")

local M = {}

-- Loading --------------------------------------------------------------------

local XY = { M = "M", A = "A", D = "D", R = "R", C = "C", T = "M", U = "U" }

local function numstat(a, args)
  local res = a:run(vim.list_extend({ "diff", "-z", "--numstat", "-M", "--no-ext-diff" }, args))
  return res.code == 0 and require("rift.vcs.git")._parse_numstat(res.stdout) or {}
end

--- git status --porcelain=v2, split into sections.
local function load_git(a)
  local res = util.all({
    function()
      return a:run({ "status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all" })
    end,
    function()
      return numstat(a, { "--cached" })
    end,
    function()
      return numstat(a, {})
    end,
    function()
      return a:run({ "log", "-1", "--format=%h%x1f%s" })
    end,
    function()
      return a:run({ "stash", "list", "--format=%gd%x1f%s" })
    end,
    function()
      return ops.state(a) or false
    end,
  })
  local st = res[1]
  if st.code ~= 0 then
    return nil, util.first_line(st.stderr)
  end
  local staged_n, unstaged_n = res[2] or {}, res[3] or {}
  local info = { branch = {}, sections = {} }
  local conflicts, staged, unstaged, untracked = {}, {}, {}, {}
  local parts = vim.split(st.stdout, "\0", { plain = true })
  local i = 1
  while i <= #parts do
    local rec = parts[i]
    local kind = rec:sub(1, 1)
    if kind == "#" then
      local k, v = rec:match("^# branch%.(%S+) (.*)$")
      if k == "head" then
        info.branch.name = v
      elseif k == "upstream" then
        info.branch.upstream = v
      elseif k == "ab" then
        local ahead, behind = v:match("^%+(%d+) %-(%d+)$")
        info.branch.ahead, info.branch.behind = tonumber(ahead), tonumber(behind)
      elseif k == "oid" then
        info.branch.oid = v ~= "(initial)" and v or nil
      end
    elseif kind == "1" or kind == "2" then
      local fields = vim.split(rec, " ", { plain = true })
      local x, y = fields[2]:sub(1, 1), fields[2]:sub(2, 2)
      local nfixed = kind == "1" and 8 or 9
      local path = table.concat(vim.list_slice(fields, nfixed + 1), " ")
      local old
      if kind == "2" then
        i = i + 1
        old = parts[i]
      end
      if x ~= "." then
        local s = staged_n[path] or {}
        staged[#staged + 1] = {
          section = "staged",
          status = XY[x] or "M",
          path = path,
          old_path = kind == "2" and old or nil,
          added = s.added,
          removed = s.removed,
          binary = s.binary,
        }
      end
      if y ~= "." then
        local s = unstaged_n[path] or {}
        unstaged[#unstaged + 1] = {
          section = "unstaged",
          status = XY[y] or "M",
          path = path,
          added = s.added,
          removed = s.removed,
          binary = s.binary,
        }
      end
    elseif kind == "u" then
      local fields = vim.split(rec, " ", { plain = true })
      conflicts[#conflicts + 1] = { section = "conflicts", status = "U", path = table.concat(vim.list_slice(fields, 11), " ") }
    elseif kind == "?" then
      untracked[#untracked + 1] = { section = "untracked", status = "?", path = rec:sub(3) }
    end
    i = i + 1
  end
  local head = res[4] and res[4].code == 0 and vim.split(vim.trim(res[4].stdout), "\31", { plain = true }) or {}
  info.head = { short = head[1], subject = head[2], id = info.branch.oid }
  info.stashes = {}
  if res[5] and res[5].code == 0 then
    for _, l in ipairs(util.lines(res[5].stdout)) do
      local ref, subject = unpack(vim.split(l, "\31", { plain = true }))
      info.stashes[#info.stashes + 1] = { ref = ref, subject = subject }
    end
  end
  info.state = res[6] or nil
  info.sections = {
    { name = "conflicts", title = "Conflicts", files = conflicts, hide_empty = true },
    { name = "staged", title = "Staged", files = staged },
    { name = "unstaged", title = "Unstaged", files = unstaged },
    { name = "untracked", title = "Untracked", files = untracked, hide_empty = true },
  }
  return info
end

-- One jj call loads the whole status: it snapshots the working copy and prints @ and
-- @- with their changed files and line counts. Every jj command pays to load the repo's
-- view (slow with tens of thousands of remote bookmarks), so fewer calls is what makes
-- the status fast in a big repo.
local JJ_T = table.concat({
  "commit_id",
  "change_id.shortest(8)",
  'if(description, description.first_line(), "")',
  'local_bookmarks.map(|b| b.name()).join(" ")',
  'parents.map(|c| c.commit_id()).join(" ")',
  'if(empty, "1", "")',
  'if(immutable, "1", "")',
  'if(conflict, "1", "")',
  'if(current_working_copy, "1", "")',
  -- The diff against the parents (only used when there's exactly one parent).
  'if(parents.len() == 1, self.diff().summary(), "")',
  'if(parents.len() == 1, self.diff().git(0), "")',
}, ' ++ "\\x1f" ++ ') .. ' ++ "\\x1e"'

local function parse_commits(out)
  local list = {}
  for rec in out:gmatch("([^\30]+)") do
    rec = rec:gsub("^\n+", "")
    local f = vim.split(rec, "\31", { plain = true })
    if f[1] and f[1] ~= "" then
      list[#list + 1] = {
        id = f[1],
        short = f[2],
        subject = f[3] ~= "" and f[3] or nil,
        bookmarks = f[4] ~= "" and f[4] or nil,
        parents = vim.split(f[5] or "", " ", { trimempty = true }),
        empty = f[6] == "1",
        immutable = f[7] == "1",
        conflict = f[8] == "1",
        wc = f[9] == "1",
        summary = f[10] or "",
        git = f[11] or "",
      }
    end
  end
  return list
end

--- Changed files (with line counts) of `c` against its first parent. One-parent commits
--- carry them from the status call; merges (rare) ask jj for the first-parent diff.
local function files_of(a, c, parent_id)
  local Jj = require("rift.vcs.jj")
  local files, stats
  if #c.parents == 1 and c.parents[1] == parent_id then
    files, stats = Jj._parse_summary(c.summary), Jj._parse_stats(c.git)
  else
    local wait_stats
    files, _, wait_stats = a:changed_files_stats(parent_id, c.id)
    files, stats = files or {}, wait_stats()
  end
  for _, f in ipairs(files) do
    local s = stats[f.path]
    if s then
      f.added, f.removed, f.binary = s.added, s.removed, s.binary
    end
  end
  return files
end

local function load_jj(a)
  -- Snapshots the working copy (no --ignore-working-copy), like a:snapshot().
  local res = a:run({ "log", "--no-graph", "-r", "@ | @-", "-T", JJ_T }, true)
  if res.code ~= 0 then
    return nil, util.first_line(res.stderr)
  end
  local wc, by_id = nil, {}
  for _, c in ipairs(parse_commits(res.stdout)) do
    by_id[c.id] = c
    if c.wc then
      wc = c
    end
  end
  if not wc then
    return nil, "couldn't read @"
  end
  a.wc = wc.id
  local parent = wc.parents[1] and by_id[wc.parents[1]]
  local base = parent and parent.id or a:working_base()
  local jobs = {
    function()
      return files_of(a, wc, base)
    end,
    function()
      if not (parent and parent.parents[1]) then
        return {}
      end
      return files_of(a, parent, parent.parents[1])
    end,
    function()
      -- Only a conflicted @ can have files to resolve: skip the call otherwise.
      if not wc.conflict then
        return {}
      end
      local r = a:run({ "resolve", "--list", "-r", a.wc })
      local out = {}
      if r.code == 0 then
        for _, l in ipairs(util.lines(r.stdout)) do
          local p = l:match("^(%S+)%s")
          if p then
            out[#out + 1] = { section = "conflicts", status = "U", path = p }
          end
        end
      end
      return out
    end,
    function()
      return ops.state(a) or false
    end,
  }
  local res2 = util.all(jobs)
  local function tag(list, section)
    for _, f in ipairs(list) do
      f.section = section
    end
    return list
  end
  -- The diff text isn't needed after this.
  wc.summary, wc.git = nil, nil
  if parent then
    parent.summary, parent.git = nil, nil
  end
  local info = {
    wc = wc,
    parent = parent,
    state = res2[4] or nil,
    sections = {
      { name = "conflicts", title = "Conflicts", files = res2[3] or {}, hide_empty = true },
      { name = "wc", title = "Working copy @", files = tag(res2[1] or {}, "wc") },
      {
        name = "parent",
        title = "Parent @- " .. (parent and parent.short or ""),
        files = tag(res2[2] or {}, "parent"),
        collapsed = true,
        hide_empty = true,
      },
    },
  }
  return info
end

--- Marks (t in the panel): files s / S / m / x act on, by section and path.
local function mark_key(f)
  return f.section .. "\0" .. f.path
end

--- (Re)load the status. opts: { keep?: boolean } keeps the selected file.
function M.load(view, opts)
  opts = opts or {}
  view.gen = view.gen + 1
  view.stale = false
  local gen = view.gen
  local keep = view.mode == "status" and view.files[view.current or 0]
  if opts.path then
    keep = { path = opts.path }
  end
  view.mode = "status"
  view.history, view.steps, view.spec, view.resolved = nil, nil, nil, nil
  view.error = nil
  view.section_collapsed = view.section_collapsed or {}
  if not opts.keep then
    view.loading = true
    view:render()
  end
  util.spawn(function()
    local a = view.adapter
    local info, err
    if a.kind == "jj" then
      -- load_jj snapshots in the same call it reads the status with.
      info, err = load_jj(a)
    else
      local ok
      ok, err = a:snapshot()
      if ok then
        info, err = load_git(a)
      end
    end
    if gen ~= view.gen or not view:valid() then
      return
    end
    view.loading = false
    if not info then
      view.error, view.files, view.order = err, {}, {}
      -- No files, so no conflicts: drop keys a conflicted load put on the panel.
      view:install_panel_keys(false)
      view:render()
      return view:show_empty()
    end
    view.status_info = info
    view:install_panel_keys(M.has_conflicts(view))
    local files = {}
    for _, sec in ipairs(info.sections) do
      if view.section_collapsed[sec.name] == nil and sec.collapsed then
        view.section_collapsed[sec.name] = true
      end
      for _, f in ipairs(sec.files) do
        files[#files + 1] = f
      end
    end
    for _, f in ipairs(files) do
      if f.section == "conflicts" then
        f.conflicts = require("rift.conflict").count_file(util.join(a.root, f.path))
      end
    end
    view.files = files
    if view.marks then
      local live = {}
      for _, f in ipairs(files) do
        live[mark_key(f)] = view.marks[mark_key(f)]
      end
      view.marks = live
    end
    M.compute_order(view)
    local target
    if keep then
      for i, f in ipairs(files) do
        if f.path == keep.path and f.section == keep.section then
          target = i
        end
      end
      if not target then
        for i, f in ipairs(files) do
          if f.path == keep.path then
            target = target or i
          end
        end
      end
    end
    target = target or view.order[1]
    view.current = target
    view:render()
    if target then
      M.open_file(view, target, { preserve = opts.keep and keep and keep.path == files[target].path and keep.section == files[target].section })
    else
      view:show_empty()
    end
  end)
end

function M.compute_order(view)
  local order = {}
  for _, sec in ipairs(view.status_info.sections) do
    if not view.section_collapsed[sec.name] then
      for i, f in ipairs(view.files) do
        if f.section == sec.name then
          order[#order + 1] = i
        end
      end
    end
  end
  view.order = order
end

-- Panel -------------------------------------------------------------------------

--- The marked files, in panel order.
function M.marked(view)
  local out = {}
  for _, f in ipairs(view.files or {}) do
    if view.marks and view.marks[mark_key(f)] then
      out[#out + 1] = f
    end
  end
  return out
end

local function file_row(view, idx)
  local f = view.files[idx]
  local current = view.current == idx
  local marked = view.marks and view.marks[mark_key(f)]
  local chunks = { current and { "▎", "RiftAccent" } or { " " }, marked and { "●", "RiftAccent" } or { " " } }
  chunks[#chunks + 1] = { f.status, panel.STATUS_HL[f.status] or "RiftStatusM" }
  chunks[#chunks + 1] = { " " }
  local icon, icon_hl = require("rift.icons").file(f.path)
  if icon ~= "" then
    vim.list_extend(chunks, { { icon, icon_hl }, { " " } })
  end
  -- The name first, its folder dimmed after it, so a long path never crowds
  -- out the name.
  chunks[#chunks + 1] = { util.basename(f.path), current and "RiftCurrent" or "RiftFile" }
  local dir = util.dirname(f.path)
  if dir ~= "" then
    chunks[#chunks + 1] = { "  " .. dir, "RiftDim" }
  end
  if f.old_path then
    chunks[#chunks + 1] = { " ← " .. f.old_path, "RiftDim" }
  end
  return chunks
end

function M.render_panel(b, view)
  local a = view.adapter
  local info = view.status_info
  if view.error then
    b:add({ { " " }, { view.error, "DiagnosticError" } })
    return
  end
  if not info then
    b:add({ { " " }, { "Loading…", "RiftDim" } })
    return
  end
  if a.kind == "git" then
    local br = info.branch
    local line = { { " " }, { "⎇ ", "RiftKey" }, { br.name or "HEAD", "RiftRev" } }
    if br.upstream then
      vim.list_extend(line, { { " → ", "RiftArrow" }, { br.upstream, "RiftRev" } })
      if br.ahead then
        vim.list_extend(line, { { " " }, { "↑" .. br.ahead, br.ahead > 0 and "RiftAdded" or "RiftDim" }, { " " }, { "↓" .. br.behind, br.behind > 0 and "RiftRemoved" or "RiftDim" } })
      end
    end
    b:add(line)
    if info.head.short then
      b:add({ { " " }, { "HEAD ", "RiftDim" }, { info.head.short, "RiftHash" }, { " " .. (info.head.subject or ""), "RiftFile" } })
    end
  else
    local wc, p = info.wc, info.parent
    b:add({ { " " }, { "@  ", "RiftAccent" }, { wc.short, "RiftHash" }, { " " }, wc.subject and { wc.subject, "RiftFile" } or { "(no description)", "RiftDim" } })
    if p then
      local line = { { " " }, { "@- ", "RiftDim" }, { p.short, "RiftHash" }, { " " }, p.subject and { p.subject, "RiftFile" } or { "(no description)", "RiftDim" } }
      if p.bookmarks then
        vim.list_extend(line, { { "  " }, { p.bookmarks, "RiftTag" } })
      end
      b:add(line)
      if p.conflict and not wc.conflict then
        b:add({ { " " }, { "✕ ", "RiftStatusX" }, { "@- has conflicts", "RiftStrong" }, { " · s squashes a fix in", "RiftDim" } })
      end
    end
    if wc.conflict then
      b:add({ { " " }, { "✕ ", "RiftStatusX" }, { "@ has conflicts", "RiftStrong" }, { " · ]x to the first", "RiftDim" } })
    end
  end
  local st = info.state
  if st then
    local t = st.target or {}
    if st.conflicts and st.conflicts > 0 then
      b:add({ { " " }, { "✕ ", "RiftStatusX" }, { "rebase stopped on " .. (t.short or ""), "RiftStrong" } })
    elseif st.editing then
      b:add({ { " " }, { "✎ ", "RiftAccent" }, { "editing ", "RiftStrong" }, { t.short or "", "RiftHash" }, { " " .. (t.subject or ""), "RiftFile" } })
    else
      b:add({ { " " }, { "⟳ ", "RiftAccent" }, { "rebase in progress", "RiftStrong" } })
    end
    b:add({ { " " }, { "C", "RiftKey" }, { a.kind == "jj" and " done  " or " finish  ", "RiftDim" }, { "A", "RiftKey" }, { " abort", "RiftDim" } })
  end
  b:blank()
  local total = 0
  for _, sec in ipairs(info.sections) do
    local n = #sec.files
    total = total + n
    if n > 0 or not sec.hide_empty then
      local open = not view.section_collapsed[sec.name]
      -- The section's lines added and removed, in the files' right column.
      local sum = { added = 0, removed = 0 }
      for _, f in ipairs(sec.files) do
        sum.added = sum.added + (f.added or 0)
        sum.removed = sum.removed + (f.removed or 0)
      end
      b:add({
        { " " },
        { open and "▾" or "▸", "RiftChevron" },
        { " " },
        { sec.title, sec.name == "conflicts" and "RiftStatusX" or "RiftHelpSection" },
        { " " .. n, "RiftDim" },
      }, { kind = "section", name = sec.name }, { right = panel.counts(sum) })
      if open then
        for idx, f in ipairs(view.files) do
          if f.section == sec.name then
            local right = panel.counts(f)
            if f.section == "conflicts" then
              local n = f.conflicts or 0
              right = { { n > 0 and (n .. (n == 1 and " conflict " or " conflicts ")) or "resolved · gr ", n > 0 and "RiftStatusX" or "RiftDim" } }
            end
            b:add(file_row(view, idx), { kind = "file", idx = idx }, { right = right })
          end
        end
      end
    end
  end
  if a.kind == "git" and #info.stashes > 0 then
    b:blank()
    b:add({ { " " }, { "▸", "RiftChevron" }, { " " }, { "Stashes", "RiftHelpSection" }, { " " .. #info.stashes, "RiftDim" }, { "  4 lists them", "RiftDim" } }, { kind = "section", name = "stashes" })
  end
  if total == 0 then
    b:blank()
    b:add({ { " " }, { a.kind == "jj" and "@ has no changes" or "Nothing to commit, working tree clean", "RiftDim" } })
  end
end

--- The hint bar's keys (statusline format) for window `win`: the panel's, or the line
--- and hunk keys in a diff window, or the conflict keys on a conflicted file.
function M.hints(view, win)
  local function k(key, text)
    return "%#RiftKey#" .. key .. "%#RiftDim# " .. text
  end
  local function bar(list)
    return " " .. table.concat(list, "   ")
  end
  local jj = view.adapter.kind == "jj"
  local in_diff = win and (win == view.wins.left or win == view.wins.right or win == view.wins.theirs)
  if in_diff then
    local f = view.files[view.current or 0]
    if f and f.section == "conflicts" then
      return bar({ k("?", "keys"), k("co", "ours"), k("ct", "theirs"), k("cb", "both"), k("c0", "neither"), k("]x", "next conflict"), k("gr", "mark resolved") })
    end
    if jj then
      return bar({ k("?", "keys"), k("v s", "squash lines"), k("v S", "split lines"), k("v m", "move lines"), k("v x", "discard lines"), k("<leader>s", "squash hunk"), k("]c [c", "hunks"), k("<leader>e", "panel") })
    end
    return bar({ k("?", "keys"), k("v s", "stage lines"), k("v u", "unstage lines"), k("v x", "discard lines"), k("<leader>s", "stage hunk"), k("]c [c", "hunks"), k("<leader>e", "panel") })
  end
  local n = #M.marked(view)
  if n > 0 then
    local marked = "%#RiftAccent#● %#RiftStrong#" .. n .. " marked%#RiftDim#"
    if jj then
      return bar({ k("?", "keys"), marked, k("s", "squash them"), k("S", "split them"), k("m", "move them"), k("x", "discard them"), k("t", "mark more"), k("T", "clear") })
    end
    return bar({ k("?", "keys"), marked, k("s", "stage them"), k("u", "unstage them"), k("x", "discard them"), k("t", "mark more"), k("T", "clear") })
  end
  if jj then
    return bar({ k("?", "keys"), k("s", "squash"), k("S", "split"), k("m", "move"), k("t", "mark"), k("c", "commit"), k("d", "describe"), k("n", "new"), k("P", "push"), k("F", "fetch") })
  end
  return bar({ k("?", "keys"), k("s", "stage"), k("u", "unstage"), k("t", "mark"), k("x", "discard"), k("c", "commit"), k("a", "amend"), k("P", "push"), k("F", "fetch / pull") })
end

-- Diff windows -----------------------------------------------------------------------

local winbar = util.winbar

local function lines_of(content)
  if not content or content == "" then
    return {}
  end
  local lines = vim.split(content, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  return lines
end

--- One read-only buffer per path holding the index version, updated in place.
local function index_buf(view, path, content)
  view.index_bufs = view.index_bufs or {}
  local buf = view.index_bufs[path]
  if not (buf and api.nvim_buf_is_valid(buf)) then
    buf = api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    pcall(api.nvim_buf_set_name, buf, "rift://index/" .. path)
    local ft = vim.filetype.match({ filename = path, buf = buf })
    if ft then
      pcall(function()
        vim.bo[buf].filetype = ft
      end)
    end
    view.index_bufs[path] = buf
    view.scratch_bufs[#view.scratch_bufs + 1] = buf
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines_of(content))
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  return buf
end

function M.open_file(view, idx, opts)
  opts = opts or {}
  local f = view.files[idx]
  if not f then
    return
  end
  view.current = idx
  view:render()
  if f.section == "conflicts" then
    view.open_token = {}
    return require("rift.conflict").open(view, f, opts)
  end
  local token = {}
  view.open_token = token
  util.spawn(function()
    local a = view.adapter
    local info = view.status_info
    local lbuf, rbuf, lbar, rbar
    if a.kind == "git" then
      local head = info.head.id
      if f.section == "unstaged" or f.section == "conflicts" then
        local idx_content = a:show(":", f.path)
        lbuf = f.section == "conflicts" and view:rev_buf(head, f.path) or index_buf(view, f.path, idx_content)
        rbuf = f.status == "D" and view:rev_buf(nil, f.path) or view:real_buf(f.path)
        lbar = winbar(f.section == "conflicts" and "HEAD" or "index", f.path)
        rbar = winbar("working tree", f.path, f.status == "D" and "deleted" or f.section == "conflicts" and "conflict" or "editable")
      elseif f.section == "staged" then
        local lpath = f.old_path or f.path
        lbuf = (f.status == "A" or not head) and view:rev_buf(nil, f.path) or view:rev_buf(head, lpath)
        rbuf = f.status == "D" and view:rev_buf(nil, f.path) or index_buf(view, f.path, a:show(":", f.path))
        lbar = winbar("HEAD", lpath, f.status == "A" and "new file" or nil)
        rbar = winbar("index", f.path, f.status == "D" and "deleted" or "staged · u unstage")
      else -- untracked
        lbuf = view:rev_buf(nil, f.path)
        rbuf = view:real_buf(f.path)
        lbar = winbar("index", f.path, "new file")
        rbar = winbar("working tree", f.path, "untracked · s stage")
      end
    else
      local p = info.parent
      if f.section == "parent" then
        local gp = p and p.parents[1]
        lbuf = (f.status == "A" or not gp) and view:rev_buf(nil, f.path) or view:rev_buf(gp, f.old_path or f.path)
        rbuf = f.status == "D" and view:rev_buf(nil, f.path) or view:rev_buf(p.id, f.path)
        lbar = winbar("@-- " .. (gp and a:short(gp) or ""), f.old_path or f.path)
        rbar = winbar("@- " .. p.short, f.path, "read-only")
      else
        local pid = p and p.id
        lbuf = (f.status == "A" or not pid) and view:rev_buf(nil, f.path) or view:rev_buf(pid, f.old_path or f.path)
        rbuf = f.status == "D" and view:rev_buf(nil, f.path) or view:real_buf(f.path)
        lbar = winbar("@- " .. (p and p.short or ""), f.old_path or f.path, f.status == "A" and "new file" or nil)
        rbar = winbar("@ working copy", f.path, f.status == "D" and "deleted" or f.section == "conflicts" and "conflict" or "editable")
      end
    end
    if view.open_token ~= token or not view:valid() then
      return
    end
    M.map_diff(view, lbuf, false)
    M.map_diff(view, rbuf, api.nvim_buf_get_name(rbuf):sub(1, 7) ~= "rift://")
    view:set_diff(lbuf, rbuf, lbar, rbar, opts)
  end)
end

-- Diff-window keys: a selection (visual) or the hunk under the cursor --------------------

function M.map_diff(view, buf, real)
  local maps = config.options.keymaps.status_diff or {}
  for mode_lhs, action in pairs(maps) do
    -- jj has no staging: its "unstage" is undo, which ignores the lines, so u stays Vim's.
    if action and not (action == "unstage" and view.adapter.kind == "jj") then
      local mode, lhs = mode_lhs:match("^(%a)%s+(.+)$")
      if mode then
        view:map_buf(buf, mode, lhs, function()
          if require("rift.view").get() == view and view.mode == "status" then
            view.marks_used = nil
            local l1, l2
            if mode == "x" then
              l1, l2 = vim.fn.line("v"), vim.fn.line(".")
              api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
            else
              l1 = vim.fn.line(".")
              l2 = l1
            end
            M.actions[action][2](view, { l1 = math.min(l1, l2), l2 = math.max(l1, l2), win = api.nvim_get_current_win() })
          else
            api.nvim_feedkeys(vim.keycode(lhs), "n", false)
          end
        end, real)
      end
    end
  end
end

-- The git and jj operations live in rift.status.git and rift.status.jj, and the
-- helpers they share with the actions below in rift.status.common.
local common = require("rift.status.common")
local status_git = require("rift.status.git")
local status_jj = require("rift.status.jj")
local after, files_in, selected_file = common.after, common.files_in, common.selected_file
local git_stage, git_unstage, git_discard = status_git.git_stage, status_git.git_unstage, status_git.git_discard
local git_stage_all, git_unstage_all = status_git.git_stage_all, status_git.git_unstage_all
local jj_fail, jj_squash, jj_split = status_jj.jj_fail, status_jj.jj_squash, status_jj.jj_split
local jj_move, jj_discard = status_jj.jj_move, status_jj.jj_discard

-- Actions ------------------------------------------------------------------------------

local function by_vcs(git_fn, jj_fn, jj_msg)
  return function(view, sel)
    if view.adapter.kind == "jj" then
      if jj_fn then
        return jj_fn(view, sel)
      end
      return util.notify(jj_msg)
    end
    if git_fn then
      return git_fn(view, sel)
    end
    return util.notify(jj_msg)
  end
end

local JJ_NO_INDEX = "jj has no staging area: s squashes into @-, S splits into a new change"

M.actions = {
  stage = { util.by_kind("stage", "squash into @-"), by_vcs(git_stage, jj_squash) },
  unstage = { util.by_kind("unstage", "undo the last jj operation (any, not just rift's)"), by_vcs(git_unstage, function(view) ops.undo(view.adapter) end) },
  discard = { "discard changes", by_vcs(git_discard, jj_discard) },
  stage_all = { util.by_kind("stage everything", "split into a new change"), by_vcs(git_stage_all, jj_split) },
  unstage_all = { util.by_kind("unstage everything", nil), by_vcs(git_unstage_all, nil, JJ_NO_INDEX) },
  split = { util.by_kind(nil, "split into a new change"), by_vcs(nil, jj_split, "git stages instead: s stages the selection, c commits it") },
  move = { util.by_kind(nil, "move into another change"), by_vcs(nil, jj_move, "m moves changes between jj changes") },
  commit = { "commit", function(view) require("rift.editor").open(view, "commit") end },
  amend = { util.by_kind("amend the last commit", nil), by_vcs(function(view) require("rift.editor").open(view, "amend") end, nil, "jj: d describes @, s squashes into @-") },
  describe = {
    util.by_kind("reword HEAD", "describe @"),
    function(view)
      require("rift.editor").open(view, view.adapter.kind == "jj" and "describe" or "reword")
    end,
  },
  new = {
    util.by_kind(nil, "new change on top of @"),
    by_vcs(nil, function(view)
      util.spawn(function()
        local res = view.adapter:run({ "new" }, true)
        if res.code ~= 0 then
          return jj_fail("couldn't start a new change", res)
        end
        after(view)
      end)
    end, "git: c commits what's staged"),
  },
  mark = {
    "mark the file (or a section's files) for s / S / m / x; again unmarks",
    function(view, sel)
      view.marks = view.marks or {}
      local list = sel and sel.files
      if not list then
        local f, section = selected_file(view)
        list = section and files_in(view, section) or f and { f } or {}
      end
      -- All marked already: unmark them. Otherwise mark them all.
      local all = #list > 0
      for _, f in ipairs(list) do
        all = all and view.marks[mark_key(f)] == true
      end
      for _, f in ipairs(list) do
        view.marks[mark_key(f)] = (not all) or nil
      end
      view:render()
      -- On to the next row, to mark a run of files with t t t.
      if not sel and #list == 1 and api.nvim_get_current_win() == view.wins.panel then
        local row = api.nvim_win_get_cursor(view.wins.panel)[1]
        pcall(api.nvim_win_set_cursor, view.wins.panel, { math.min(row + 1, api.nvim_buf_line_count(view.panel_buf)), 0 })
      end
    end,
  },
  unmark_all = {
    "clear the marks",
    function(view)
      view.marks = {}
      view:render()
    end,
  },
  finish = { "finish the edit", function(view) ops.finish(view.adapter) end },
  abort = { "abort the edit", function(view) ops.abort(view.adapter) end },
  log = { "commit graph", function(view) require("rift.screen").go("log", view.adapter) end },
  branches = { "branches and remotes", function(view) require("rift.screen").go("branches", view.adapter) end },
  shelf = { util.shelf_name, function(view) require("rift.screen").go("shelf", view.adapter) end },
  push = { util.by_kind("push menu (with fetch and pull)", "push menu (with fetch)"), function(view) require("rift.remote").push_menu(view.adapter) end },
  fetch = { util.by_kind("fetch and pull menu", "fetch menu"), function(view) require("rift.remote").fetch_menu(view.adapter) end },
  stash = { util.by_kind("stash your changes", nil), function(view) require("rift.shelf").stash(view.adapter) end },
  status = { "status", function(view) M.load(view) end },
}

-- Conflicts: the result-pane keys, plus gr / ]x from the panel.
for name, def in pairs(require("rift.conflict").actions) do
  M.actions[name] = def
end
M.actions.mark_resolved = {
  util.by_kind("mark the conflicted file resolved (git add)", "mark the conflicted file resolved (save and check it)"),
  function(view)
    local f = selected_file(view)
    if not (f and f.section == "conflicts") then
      return util.notify("gr marks a conflicted file resolved")
    end
    require("rift.conflict").mark_resolved(view, f.path)
  end,
}

M.HELP_GROUPS = {
  { "Changes", { "stage", "unstage", "stage_all", "unstage_all", "move", "discard", "mark", "unmark_all" } },
  { "Commits", { "commit", "amend", "describe", "new", "finish", "abort", "stash" } },
  { "Conflicts", { "ours", "theirs", "both", "none", "next_conflict", "prev_conflict", "mark_resolved" } },
  { "Remotes", { "push", "fetch" } },
  { "View", { "select", "collapse", "next_file", "prev_file", "history", "log", "branches", "shelf", "pick", "refresh", "close", "help" } },
}

local function describe(name)
  local a = M.actions[name]
  return a and a[1] or require("rift.actions").describe(name)
end

--- Whether the status view lists a conflicted file (its conflict keys work then).
function M.has_conflicts(view)
  for _, sec in ipairs(view.status_info and view.status_info.sections or {}) do
    if sec.name == "conflicts" and #sec.files > 0 then
      return true
    end
  end
  return false
end

--- The help's groups for what this repo is in now: the conflict keys only with a
--- conflicted file, C / A only while editing a commit or in a rebase.
function M.help_groups(view)
  local conflicts = M.has_conflicts(view)
  local state = view.status_info and view.status_info.state
  local groups = {}
  for _, g in ipairs(M.HELP_GROUPS) do
    if g[1] ~= "Conflicts" or conflicts then
      local names = vim.tbl_filter(function(name)
        return state or (name ~= "finish" and name ~= "abort")
      end, g[2])
      groups[#groups + 1] = { g[1], names }
    end
  end
  return groups
end

--- ? in the panel lists the panel's keys; ? in a diff window lists what works there.
function M.help(view)
  local jj = view.adapter.kind == "jj"
  if api.nvim_get_current_win() == view.wins.panel then
    return require("rift.help").open(nil, {
      title = "status",
      groups = M.help_groups(view),
      scopes = { "status", "panel" },
      adapter = view.adapter,
      describe = describe,
      extra = {
        { "V", jj and "select a run of files, then s / S / m / x (or t to mark them)" or "select a run of files, then s / u / x (or t to mark them)" },
        { "<C-w>l", "into the diff, for line and hunk keys (? there lists them)" },
      },
    })
  end
  local f = view.files[view.current or 0]
  local groups = { { "View", { "next_file", "prev_file", "focus_panel", "toggle_panel", "pick", "help" } } }
  if f and f.section == "conflicts" then
    table.insert(groups, 1, { "Conflicts", { "ours", "theirs", "both", "none", "next_conflict", "prev_conflict", "mark_resolved" } })
  end
  local lines = jj
      and {
        { "v s", "squash the selected lines into @-" },
        { "v S", "split the selected lines into a new change" },
        { "v m", "move the selected lines into another change" },
        { "v x", "discard the selected lines" },
        { "<leader>s", "squash the hunk under the cursor" },
        { "<leader>x", "discard the hunk under the cursor" },
        { "]c [c", "next / previous hunk (Vim)" },
      }
    or {
      { "v s", "stage the selected lines" },
      { "v u", "unstage the selected lines" },
      { "v x", "discard the selected lines" },
      { "<leader>s", "stage the hunk under the cursor" },
      { "<leader>u", "unstage the hunk under the cursor" },
      { "<leader>x", "discard the hunk under the cursor" },
      { "]c [c", "next / previous hunk (Vim)" },
    }
  require("rift.help").open(nil, {
    title = "status diff",
    groups = groups,
    scopes = { "diff", "conflict" },
    adapter = view.adapter,
    describe = describe,
    first = { "Lines and hunks", lines },
    extra = {},
  })
end

--- Run a status action by name in the current view. sel: { files } picked with V in
--- the panel, or nil.
function M.run(name, sel)
  local view = require("rift.view").get()
  local a = M.actions[name]
  if not a then
    return util.warn("unknown status action " .. tostring(name))
  end
  if not (view and view.mode == "status") then
    return
  end
  -- A cancelled action leaves the flag set; only the action that runs now may use them up.
  view.marks_used = nil
  -- With files marked, the file actions take them (plus any picked with V).
  local marked = M.PANEL_VISUAL[name] and name ~= "mark" and M.marked(view) or {}
  if #marked > 0 and (sel == nil or sel.files) then
    local seen, files = {}, {}
    for _, f in ipairs(vim.list_extend(vim.list_extend({}, marked), sel and sel.files or {})) do
      if not seen[f] then
        seen[f], files[#files + 1] = true, f
      end
    end
    if name == "stage_all" then
      name = view.adapter.kind == "jj" and "split" or "stage"
    elseif name == "unstage" and view.adapter.kind == "jj" then
      return M.actions.unstage[2](view)
    end
    sel = { files = files }
    view.marks_used = true
    a = M.actions[name]
  end
  a[2](view, sel)
end

--- Status actions that take files picked with V in the panel.
M.PANEL_VISUAL = { stage = true, unstage = true, discard = true, stage_all = true, split = true, move = true, mark = true }

--- A status key pressed in visual mode in the panel: run it on the files the selection
--- covers. git: s stages, u unstages, x discards (S stages them too). jj: s squashes,
--- S splits, m moves and x discards them.
function M.run_visual(view, name)
  local l1, l2 = vim.fn.line("v"), vim.fn.line(".")
  if l1 > l2 then
    l1, l2 = l2, l1
  end
  api.nvim_feedkeys(api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  local files = {}
  for lnum = l1, l2 do
    local item = view.line_map and view.line_map[lnum]
    if item and item.kind == "file" and view.files[item.idx] then
      files[#files + 1] = view.files[item.idx]
    end
  end
  if #files == 0 then
    return util.notify("select files in the panel (V, then j / k)")
  end
  local jj = view.adapter.kind == "jj"
  if name == "mark" then
    return M.run("mark", { files = files })
  elseif name == "stage_all" then
    name = jj and "split" or "stage"
  elseif jj and name == "unstage" then
    return util.notify("u undoes in jj; on selected files: s squashes, S splits, m moves, x discards")
  end
  M.run(name, { files = files })
end

--- Toggle a section open or closed.
function M.toggle_section(view, name)
  if name == "stashes" then
    return require("rift.screen").go("shelf", view.adapter)
  end
  view.section_collapsed[name] = not view.section_collapsed[name]
  M.compute_order(view)
  view:render()
end

--- Open the status view. opts: { adapter? }
function M.open(opts)
  local rift = require("rift")
  local a = (opts and opts.adapter) or rift._detect(opts)
  if not a then
    return
  end
  local View = require("rift.view")
  local view = View.new(a)
  view.status = true
  view:create_layout()
  M.load(view)
  return view
end

return M
