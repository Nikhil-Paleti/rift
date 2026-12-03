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
local hunks = require("rift.hunks")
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

local function tabs(b, on, a)
  require("rift.screen").tabs(b, on, a)
end
M.tabs = tabs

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
  local dir = util.dirname(f.path)
  if dir ~= "" then
    chunks[#chunks + 1] = { dir .. "/", "RiftDim" }
  end
  chunks[#chunks + 1] = { util.basename(f.path), current and "RiftCurrent" or "RiftFile" }
  if f.old_path then
    chunks[#chunks + 1] = { " ← " .. f.old_path, "RiftDim" }
  end
  return chunks
end

function M.render_panel(b, view)
  local a = view.adapter
  local info = view.status_info
  tabs(b, "status", a)
  b:blank()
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
      b:add({
        { " " },
        { open and "▾" or "▸", "RiftChevron" },
        { " " },
        { sec.title, sec.name == "conflicts" and "RiftStatusX" or "RiftHelpSection" },
        { " " .. n, "RiftDim" },
      }, { kind = "section", name = sec.name })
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

--- The selection's side and the two line lists of the current diff.
local function diff_sides(view, sel)
  local lbuf = api.nvim_win_get_buf(view.wins.left)
  local rbuf = api.nvim_win_get_buf(view.wins.right)
  return api.nvim_buf_get_lines(lbuf, 0, -1, false), api.nvim_buf_get_lines(rbuf, 0, -1, false), sel.win == view.wins.left and "left" or "right", rbuf
end

local function content(lines)
  return hunks._text(lines)
end

-- git operations ------------------------------------------------------------------------

local function git_fail(what, res)
  util.warn(what .. ": " .. util.first_line(res.stderr ~= "" and res.stderr or res.stdout):gsub("^error: ", ""):gsub("^fatal: ", ""))
end

local function git_write_index(a, path, lines)
  local ls = a:run({ "ls-files", "-s", "--", path })
  local mode = ls.stdout:match("^(%d+)") or "100644"
  local hash = a:run({ "hash-object", "-w", "--stdin", "--path=" .. path }, { stdin = content(lines) })
  if hash.code ~= 0 then
    return false, hash
  end
  local res = a:run({ "update-index", "--add", "--cacheinfo", mode .. "," .. vim.trim(hash.stdout) .. "," .. path })
  return res.code == 0, res
end

local function selected_file(view)
  local item = view:item_at_cursor()
  if api.nvim_get_current_win() == view.wins.panel and item then
    if item.kind == "file" then
      return view.files[item.idx], nil
    elseif item.kind == "section" then
      return nil, item.name
    end
  end
  return view.files[view.current or 0], nil
end

local function files_in(view, section)
  return vim.tbl_filter(function(f)
    return f.section == section
  end, view.files)
end

local function paths(list)
  return vim.tbl_map(function(f)
    return f.path
  end, list)
end

--- Files picked with V in the panel (sel.files) that `keep` accepts, or nil when the
--- selection isn't a file pick.
local function picked(sel, keep)
  if not (sel and sel.files) then
    return nil
  end
  local list = vim.tbl_filter(keep, sel.files)
  local skipped = #sel.files - #list
  if skipped > 0 and #list > 0 then
    util.notify(("skipped %d selected %s this doesn't apply to"):format(skipped, skipped == 1 and "file" or "files"))
  end
  return list
end

local function in_section(...)
  local want = {}
  for _, name in ipairs({ ... }) do
    want[name] = true
  end
  return function(f)
    return want[f.section] == true
  end
end

local function after(view)
  if view.marks_used then
    view.marks, view.marks_used = {}, nil
  end
  pcall(vim.cmd, "checktime")
  M.load(view, { keep = true })
  -- A graph in another tab reloads when you switch to it (TabEnter), so only
  -- the one in this tab is worth reloading now.
  local here = vim.api.nvim_get_current_tabpage()
  for _, l in ipairs(require("rift.log").all()) do
    if l.tab == here then
      l:refresh()
    end
  end
end

--- s: stage the file / section under the cursor, or the selection in the diff.
local function git_stage(view, sel)
  local a = view.adapter
  util.spawn(function()
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and (f.section == "unstaged" or f.section == "untracked")) then
        return util.notify("select lines in an unstaged file to stage them")
      end
      if f.section == "untracked" then
        local res = a:run({ "add", "--", f.path })
        if res.code ~= 0 then
          return git_fail("couldn't stage " .. f.path, res)
        end
        return after(view)
      end
      local left, right, side = diff_sides(view, sel)
      local new, n = hunks.move(left, right, side == "left" and "from" or "to", sel.l1, sel.l2)
      if not new then
        return util.notify("no change there to stage")
      end
      local ok, res = git_write_index(a, f.path, new)
      if not ok then
        return git_fail("couldn't stage", res)
      end
      util.notify(("staged %d %s of %s"):format(n, n == 1 and "hunk" or "hunks", util.basename(f.path)))
      return after(view)
    end
    local list = picked(sel, in_section("unstaged", "untracked"))
    local f, section = selected_file(view)
    if list then
      f, section = nil, nil
    end
    if f and f.section == "conflicts" and not section then
      return require("rift.conflict").mark_resolved(view, f.path)
    end
    if section then
      list = section == "staged" and {} or files_in(view, section)
    elseif f then
      list = f.section ~= "staged" and { f } or {}
    end
    if not list or #list == 0 then
      return util.notify("nothing to stage there")
    end
    local res = a:run(vim.list_extend({ "add", "--all", "--" }, paths(list)))
    if res.code ~= 0 then
      return git_fail("couldn't stage", res)
    end
    after(view)
  end)
end

local function git_unstage(view, sel)
  local a = view.adapter
  util.spawn(function()
    local head = view.status_info.head.id
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and f.section == "staged") then
        return util.notify("select lines in a staged file to unstage them")
      end
      local left, right, side = diff_sides(view, sel)
      -- Staged diff: left HEAD, right index. Move the index back toward HEAD.
      local new, n = hunks.move(right, left, side == "right" and "from" or "to", sel.l1, sel.l2)
      if not new then
        return util.notify("no change there to unstage")
      end
      local ok, res = git_write_index(a, f.path, new)
      if not ok then
        return git_fail("couldn't unstage", res)
      end
      util.notify(("unstaged %d %s of %s"):format(n, n == 1 and "hunk" or "hunks", util.basename(f.path)))
      return after(view)
    end
    local f, section = selected_file(view)
    local list = picked(sel, in_section("staged"))
    if list then
      -- picked with V
    elseif section == "staged" then
      list = files_in(view, "staged")
    elseif f and f.section == "staged" then
      list = { f }
    end
    if not list or #list == 0 then
      return util.notify("nothing staged there")
    end
    local targets = {}
    for _, x in ipairs(list) do
      targets[#targets + 1] = x.path
      if x.old_path then
        targets[#targets + 1] = x.old_path
      end
    end
    local args = head and vim.list_extend({ "restore", "--staged", "--" }, targets) or vim.list_extend({ "rm", "--cached", "-q", "-r", "--" }, targets)
    local res = a:run(args)
    if res.code ~= 0 then
      return git_fail("couldn't unstage", res)
    end
    after(view)
  end)
end

local function write_real(view, buf, lines)
  if not require("rift.view").writable(buf) then
    util.warn(vim.fn.fnamemodify(api.nvim_buf_get_name(buf), ":t") .. " is read-only here (open in another Neovim?): nothing changed")
    return false
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_buf_call(buf, function()
    vim.cmd("silent noautocmd write")
  end)
end

local function delete_untracked(view, f)
  local abs = util.join(view.adapter.root, f.path)
  local buf = vim.fn.bufnr(abs)
  if buf > 0 then
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
  vim.fn.delete(abs)
end

local function git_discard(view, sel)
  local a = view.adapter
  util.spawn(function()
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and f.section == "unstaged" and f.status ~= "D") then
        return util.notify("select lines in an unstaged file to discard them")
      end
      local left, right, side, rbuf = diff_sides(view, sel)
      local new, n = hunks.move(right, left, side == "right" and "from" or "to", sel.l1, sel.l2)
      if not new then
        return util.notify("no change there to discard")
      end
      if not ops.confirm(("Discard %d %s in %s? This can't be undone."):format(n, n == 1 and "hunk" or "hunks", f.path)) then
        return
      end
      write_real(view, rbuf, new)
      return after(view)
    end
    local f, section = selected_file(view)
    local list = picked(sel, in_section("staged", "unstaged", "untracked"))
    if list then
      -- picked with V
    elseif section then
      list = files_in(view, section)
    elseif f then
      list = { f }
    end
    if not list or #list == 0 then
      return util.notify("nothing to discard there")
    end
    -- Say what happens to each kind: untracked files (and staged new ones) are deleted.
    local deleted, reverted, staged = {}, {}, false
    for _, x in ipairs(list) do
      if x.section == "untracked" or (x.section == "staged" and x.status == "A") then
        deleted[#deleted + 1] = x.path
      else
        reverted[#reverted + 1] = x.path
        staged = staged or x.section == "staged"
      end
    end
    local function names(l)
      return #l == 1 and l[1] or (#l .. " files")
    end
    local parts = {}
    if #reverted > 0 then
      parts[#parts + 1] = ("discard the changes to %s%s"):format(names(reverted), staged and ", staged and unstaged" or "")
    end
    if #deleted > 0 then
      parts[#parts + 1] = ("delete %s (%s)"):format(names(deleted), #deleted == 1 and "untracked or new" or "untracked or new files")
    end
    local msg = table.concat(parts, " and ")
    if not ops.confirm(msg:sub(1, 1):upper() .. msg:sub(2) .. "? This can't be undone.") then
      return
    end
    for _, x in ipairs(list) do
      local res
      if x.section == "untracked" then
        delete_untracked(view, x)
      elseif x.section == "staged" then
        if x.status == "A" then
          res = a:run({ "rm", "--cached", "-q", "--", x.path })
          delete_untracked(view, x)
        else
          res = a:run({ "restore", "--staged", "--worktree", "--source=HEAD", "--", x.path })
        end
      else
        res = a:run({ "restore", "--", x.path })
      end
      if res and res.code ~= 0 then
        git_fail("couldn't discard " .. x.path, res)
      end
    end
    after(view)
  end)
end

local function git_stage_all(view)
  util.spawn(function()
    local res = view.adapter:run({ "add", "--all" })
    if res.code ~= 0 then
      return git_fail("couldn't stage", res)
    end
    after(view)
  end)
end

local function git_unstage_all(view)
  util.spawn(function()
    local res = view.status_info.head.id and view.adapter:run({ "reset", "-q" }) or view.adapter:run({ "rm", "-r", "-q", "--cached", "." })
    if res.code ~= 0 then
      return git_fail("couldn't unstage", res)
    end
    after(view)
  end)
end

-- jj operations -----------------------------------------------------------------------

local function jj_fileset(path)
  return 'root-file:"' .. path:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function jj_fail(what, res)
  util.warn(what .. ": " .. util.first_line(res.stderr ~= "" and res.stderr or res.stdout):gsub("^Error: ", ""))
end

--- Save the real buffer if it has unsaved edits (jj reads the file on disk).
local function save_buf(view)
  local rbuf = api.nvim_win_get_buf(view.wins.right)
  if vim.bo[rbuf].modified and vim.bo[rbuf].buftype == "" then
    api.nvim_buf_call(rbuf, function()
      vim.cmd("silent write")
    end)
  end
end

--- Move the selected hunks of @'s file into `into` (a revset): write the
--- parent plus the hunks to disk, squash that file, then put your full
--- version back. jj rebases everything in between.
--- opts.above: `into` is built on @, so @ ends with the rest of your version (the
--- hunks taken out): putting the full version back would leave them in @ too.
--- opts.keep: keep @ even if this empties it (its description and bookmarks stay).
local function jj_move_hunks(view, f, sel, into, label, opts)
  opts = opts or {}
  local a = view.adapter
  save_buf(view)
  local left, right, side, rbuf = diff_sides(view, sel)
  if not require("rift.view").writable(rbuf) then
    util.warn(f.path .. " is read-only here (open in another Neovim?): nothing changed")
    return false
  end
  local partial, n = hunks.move(left, right, side == "left" and "from" or "to", sel.l1, sel.l2)
  if not partial then
    util.notify("no change there")
    return false
  end
  local abs = util.join(a.root, f.path)
  local full = right
  if opts.above then
    full = hunks.move(right, left, side == "right" and "from" or "to", sel.l1, sel.l2) or right
  end
  vim.fn.writefile(partial, abs)
  local args = { "squash", "--into", into, "--use-destination-message" }
  -- Editing a commit (e in the graph): keep it even if this empties it, so it stays in
  -- the chain and C still goes back.
  if opts.keep or ops.editing(a) then
    args[#args + 1] = "--keep-emptied"
  end
  vim.list_extend(args, { "--", jj_fileset(f.path) })
  local res = a:run(args, true)
  vim.fn.writefile(res.code == 0 and full or right, abs)
  if res.code ~= 0 then
    -- Record the restored file now, so an undo after this undoes the right thing.
    a:snapshot()
    jj_fail("couldn't " .. label, res)
    return false
  end
  -- No snapshot here: the status reload that follows snapshots in its own jj call,
  -- and each call is slow in a big repo.
  return n
end

local function jj_whole(view, into, label, files, opts)
  opts = opts or {}
  local a = view.adapter
  local f, section = selected_file(view)
  local list = files and picked({ files = files }, in_section("wc"))
  if list then
    -- picked with V
  elseif section == "wc" then
    list = files_in(view, "wc")
  elseif f and f.section == "wc" then
    list = { f }
  end
  if not list or #list == 0 then
    util.notify("nothing in @ there to " .. label)
    return false
  end
  save_buf(view)
  local args = { "squash", "--into", into, "--use-destination-message" }
  -- Editing a commit (e in the graph): keep it even if this empties it.
  if opts.keep or ops.editing(a) then
    args[#args + 1] = "--keep-emptied"
  end
  args[#args + 1] = "--"
  for _, x in ipairs(list) do
    args[#args + 1] = jj_fileset(x.path)
    if x.old_path then
      args[#args + 1] = jj_fileset(x.old_path)
    end
  end
  local res = a:run(args, true)
  if res.code ~= 0 then
    jj_fail("couldn't " .. label, res)
    return false
  end
  return #list
end

local function jj_squash(view, sel)
  util.spawn(function()
    local p = view.status_info.parent
    if p and p.immutable then
      return util.warn("@- is immutable (it's on trunk): S splits into a new change instead")
    end
    local n
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and f.section == "wc" and f.status ~= "D") then
        return util.notify("select lines in a file of @ to squash them")
      end
      n = jj_move_hunks(view, f, sel, "@-", "squash")
      if n then
        util.notify(("squashed %d %s into @- %s"):format(n, n == 1 and "hunk" or "hunks", p and p.short or ""))
      end
    else
      n = jj_whole(view, "@-", "squash", sel and sel.files)
      if n then
        util.notify(("squashed %d %s into @- %s"):format(n, n == 1 and "file" or "files", p and p.short or ""))
      end
    end
    after(view)
  end)
end

--- S: split the selection (or file) out into a new change before @.
local function jj_split(view, sel)
  local a = view.adapter
  local f = view.files[view.current or 0]
  local files = sel and sel.files
  if files then
    sel = nil
  end
  if sel and not (f and f.section == "wc" and f.status ~= "D") then
    return util.notify("select lines in a file of @ to split them out")
  end
  vim.ui.input({ prompt = "Describe the new change: " }, function(msg)
    if msg == nil then
      return
    end
    util.spawn(function()
      save_buf(view)
      local res = a:run({ "new", "--insert-before", "@", "--no-edit", "-m", msg }, true)
      if res.code ~= 0 then
        return jj_fail("couldn't create the new change", res)
      end
      local n
      if sel then
        n = jj_move_hunks(view, f, sel, "@-", "split")
      else
        n = jj_whole(view, "@-", "split", files)
      end
      if not n then
        a:run({ "undo" }, true)
      else
        util.notify(("split %d %s into a new change"):format(n, sel and (n == 1 and "hunk" or "hunks") or (n == 1 and "file" or "files")))
      end
      after(view)
    end)
  end)
end

--- m: move the selection (or file) into another change on the branch.
local function jj_move(view, sel)
  local a = view.adapter
  local f = view.files[view.current or 0]
  local files = sel and sel.files
  if files then
    sel = nil
  end
  if sel and not (f and f.section == "wc" and f.status ~= "D") then
    return util.notify("select lines in a file of @ to move them")
  end
  util.spawn(function()
    -- Changes above @ (built on it, like the later PRs in a stack) and below it.
    local above = a.above and a:above() or {}
    local below = vim.tbl_filter(function(c)
      return c.id ~= a.wc
    end, (a:log()))
    if #above + #below == 0 then
      return util.notify("no other changes on this branch")
    end
    local items = {}
    local function add(c, where)
      items[#items + 1] = {
        chunks = {
          { where == "above" and "↑ " or "↓ ", "RiftKey" },
          { c.short .. "  ", "RiftHash" },
          { c.subject ~= "(no description)" and c.subject or "(no description)", "RiftFile" },
          { "  " .. where, "RiftDim" },
        },
        commit = c,
        above = where == "above",
        preview_cmd = a:show_cmd(c.id),
      }
    end
    for i = #above, 1, -1 do
      add(above[i], "above")
    end
    for _, c in ipairs(below) do
      add(c, "below")
    end
    local paths = {}
    if files then
      for _, x in ipairs(files) do
        if x.section == "wc" then
          paths[#paths + 1] = x.path
        end
      end
    else
      local cur, section = selected_file(view)
      if section == "wc" then
        paths = vim.tbl_map(function(x)
          return x.path
        end, files_in(view, "wc"))
      elseif cur then
        paths = { cur.path }
      end
    end
    require("rift.picker").select(items, { title = "Rift: move into" }, function(item)
      util.spawn(function()
        -- Moving up: the changes in between lose these edits. If they touch the same
        -- files they'll conflict, so say so first.
        if item.above and #paths > 0 then
          local t = item.commit.change or item.commit.id
          local args = { "log", "--no-graph", "-r", ("(@..%s) ~ %s"):format(t, t), "-T", 'change_id.shortest(8) ++ "\n"', "--" }
          for _, p in ipairs(paths) do
            args[#args + 1] = jj_fileset(p)
          end
          local between = util.lines(a:run(args).stdout)
          if #between > 0 and not ops.confirm(("%s in between also %s these files, so moving up can leave %s conflicted (u undoes it). Move anyway?"):format(
            #between == 1 and between[1] or (#between .. " changes"),
            #between == 1 and "touches" or "touch",
            #between == 1 and "it" or "them"
          )) then
            return
          end
        end
        -- @ stays even when this empties it: moving work out shouldn't drop @'s
        -- description or move its bookmark.
        local opts = { above = item.above, keep = true }
        local n
        if sel then
          n = jj_move_hunks(view, f, sel, item.commit.change or item.commit.id, "move", opts)
        else
          n = jj_whole(view, item.commit.change or item.commit.id, "move", files, opts)
        end
        if n then
          util.notify(("moved into %s %s"):format(item.commit.short, item.commit.subject or ""))
        end
        after(view)
      end)
    end)
  end)
end

local function jj_discard(view, sel)
  local a = view.adapter
  util.spawn(function()
    if sel and not sel.files then
      local f = view.files[view.current or 0]
      if not (f and f.section == "wc" and f.status ~= "D") then
        return util.notify("select lines in a file of @ to discard them")
      end
      local left, right, side, rbuf = diff_sides(view, sel)
      local new, n = hunks.move(right, left, side == "right" and "from" or "to", sel.l1, sel.l2)
      if not new then
        return util.notify("no change there to discard")
      end
      if not ops.confirm(("Discard %d %s in %s? u undoes it."):format(n, n == 1 and "hunk" or "hunks", f.path)) then
        return
      end
      write_real(view, rbuf, new)
      return after(view)
    end
    local f, section = selected_file(view)
    local list = picked(sel, in_section("wc"))
    if list then
      -- picked with V
    elseif section == "wc" then
      list = files_in(view, "wc")
    elseif f and f.section == "wc" then
      list = { f }
    end
    if not list or #list == 0 then
      return util.notify("nothing in @ there to discard")
    end
    if not ops.confirm(("Discard the changes to %s in @? u undoes it."):format(#list == 1 and list[1].path or (#list .. " files"))) then
      return
    end
    local args = { "restore", "--" }
    for _, x in ipairs(list) do
      args[#args + 1] = jj_fileset(x.path)
    end
    local res = a:run(args, true)
    if res.code ~= 0 then
      jj_fail("couldn't discard", res)
    end
    after(view)
  end)
end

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
